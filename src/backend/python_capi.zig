//! Py_LIMITED_API (0x030A0000 / Python 3.10+ abi3) C extension generator for
//! `zidl -b python --generate-interfaces`.
//!
//! Emits `<stem>_py.c` directly `#include`-ing the C backend's generated
//! header (`<stem>.h` and imported headers), giving zero struct-layout or
//! bool-width drift, GIL-free C-level handle retirement, and `atexit`/
//! finalization-safe callback trampolines.

const std = @import("std");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const interface = @import("interface.zig");
const cdr_skip = @import("cdr_skip.zig");
const c_backend = @import("c.zig");
const canonical = @import("canonical_key.zig");

pub fn defaultCModuleName(alloc: std.mem.Allocator, opts: interface.Options) ![]u8 {
    if (opts.python_c_module.len > 0) {
        // Extract the final module component if dotted (e.g. "zzdds._zzdds_py" -> "_zzdds_py").
        const dot = std.mem.lastIndexOfScalar(u8, opts.python_c_module, '.');
        const leaf = if (dot) |idx| opts.python_c_module[idx + 1 ..] else opts.python_c_module;
        return alloc.dupe(u8, leaf);
    }
    return std.fmt.allocPrint(alloc, "_{s}_py", .{opts.input_stem});
}

pub fn generateCSource(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    try opts.validateHandleRetirement();
    var gen = CGen{
        .alloc = alloc,
        .spec = spec,
        .opts = opts,
        .out = out,
    };
    defer gen.deinit();
    try gen.emit();
}

const CGen = struct {
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    structs: std.ArrayListUnmanaged(*const ir.Struct) = .empty,
    unions: std.ArrayListUnmanaged(*const ir.Union) = .empty,
    seen_unions: std.StringHashMapUnmanaged(void) = .empty,
    seq_typedefs: std.ArrayListUnmanaged(*const ir.Typedef) = .empty,
    interfaces: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    callbacks: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    families: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Interface)) = .empty,
    methods: std.ArrayListUnmanaged(MethodEntry) = .empty,
    seen_structs: std.StringHashMapUnmanaged(void) = .empty,
    seen_seqs: std.StringHashMapUnmanaged(void) = .empty,
    /// A `long double` held where the generated code converts it in place
    /// (an operation's anonymous sequence), not through a collected type.
    direct_long_double: bool = false,
    seen_callbacks: std.StringHashMapUnmanaged(void) = .empty,
    loop_id: usize = 0,

    const MethodEntry = struct {
        py_name: []u8,
        c_fn: []u8,
    };

    fn nextLoopId(self: *CGen) usize {
        const id = self.loop_id;
        self.loop_id += 1;
        return id;
    }

    fn deinit(self: *CGen) void {
        self.structs.deinit(self.alloc);
        self.unions.deinit(self.alloc);
        self.seen_unions.deinit(self.alloc);
        self.seq_typedefs.deinit(self.alloc);
        self.interfaces.deinit(self.alloc);
        self.callbacks.deinit(self.alloc);
        interface.deinitFamilies(self.alloc, &self.families);
        for (self.methods.items) |m| {
            self.alloc.free(m.py_name);
            self.alloc.free(m.c_fn);
        }
        self.methods.deinit(self.alloc);
        self.seen_structs.deinit(self.alloc);
        self.seen_seqs.deinit(self.alloc);
        self.seen_callbacks.deinit(self.alloc);
    }

    /// Converts Python `_attr` into `@external` C member `c_path`, a pointer
    /// to its value: NULL for `None`, else a fresh value converted as a
    /// member of its type would be. `_attr` is released on failure.
    fn emitPyToExternal(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_path: []const u8) !void {
        const start = self.out.items.len;
        try self.write("        if (_attr != Py_None) {\n");
        try self.print("            {s} = _zidl_py_alloc(sizeof *{s});\n", .{ c_path, c_path });
        try self.print("            if (!{s}) {{ PyErr_NoMemory(); return -1; }}\n", .{c_path});
        try self.print("            memset({s}, 0, sizeof *{s});\n", .{ c_path, c_path });
        const target = try std.fmt.allocPrint(self.alloc, "(*{s})", .{c_path});
        defer self.alloc.free(target);
        try self.emitPyToField(tr, dims, "_attr", target, "            ");
        try self.write("        }\n");
        try self.releaseAttrOnFailure(start);
    }

    /// Sets `_val` to the Python value `@external` C member `c_path` points
    /// at, `None` when it is NULL.
    fn emitExternalToPy(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_path: []const u8, pad: []const u8) !void {
        try self.print("{s}if ({s} == NULL) {{\n", .{ pad, c_path });
        try self.print("{s}    Py_INCREF(Py_None); _val = Py_None;\n", .{pad});
        try self.print("{s}}} else {{\n", .{pad});
        const value = try std.fmt.allocPrint(self.alloc, "(*{s})", .{c_path});
        defer self.alloc.free(value);
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
        defer self.alloc.free(inner);
        try self.emitFieldToPy(tr, dims, value, "_val", inner);
        try self.print("{s}}}\n", .{pad});
    }

    /// Frees what `@external` C member `c_path` points at, and the pointee.
    fn emitCleanupExternal(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_path: []const u8, pad: []const u8) !void {
        try self.print("{s}if ({s}) {{\n", .{ pad, c_path });
        const value = try std.fmt.allocPrint(self.alloc, "(*{s})", .{c_path});
        defer self.alloc.free(value);
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
        defer self.alloc.free(inner);
        try self.emitCleanupField(tr, dims, value, inner);
        try self.print("{s}    _zidl_py_free({s}, sizeof *{s});\n", .{ pad, c_path, c_path });
        try self.print("{s}    {s} = NULL;\n", .{ pad, c_path });
        try self.print("{s}}}\n", .{pad});
    }

    /// Makes each failure return in the conversion emitted from `start` on
    /// release the `_attr` reference its enclosing block holds. Code that
    /// declares an `_attr` of its own is left as it is.
    fn releaseAttrOnFailure(self: *CGen, start: usize) !void {
        if (std.mem.indexOf(u8, self.out.items[start..], "PyObject *_attr") != null) return;
        try self.releaseOnFailure(start, "Py_DECREF(_attr);");
    }

    /// Makes each failure in the conversion emitted from `start` on run
    /// `release` (the references the enclosing code holds) before it
    /// returns. Enclosing loops apply theirs in turn, so a nested failure
    /// releases every level.
    fn releaseOnFailure(self: *CGen, start: usize, release: []const u8) !void {
        const replacement = try std.fmt.allocPrint(self.alloc, "{{ {s} return -1; }}", .{release});
        defer self.alloc.free(replacement);
        const released = try std.mem.replaceOwned(u8, self.alloc, self.out.items[start..], "return -1;", replacement);
        defer self.alloc.free(released);
        self.out.shrinkRetainingCapacity(start);
        try self.out.appendSlice(self.alloc, released);
    }

    fn write(self: *CGen, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *CGen, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn cName(self: *CGen, qname: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qname, self.opts.type_prefix);
    }

    fn collectAll(self: *CGen, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| switch (item) {
            .module => |m| {
                // Collect structs/seqs from imported modules too so cross-file marshalers exist.
                if (m.is_imported) {
                    try self.collectImportedMarshalingTypes(m.items);
                } else {
                    try self.collectAll(m.items);
                }
            },
            .type_decl => |td| switch (td) {
                .struct_ => |s| try self.addStruct(s),
                .typedef => |t| {
                    if (isCollectionTypedefDecl(t)) {
                        try self.addSeqTypedef(t);
                    }
                },
                .interface => |iface| {
                    if (ir.isCallbackInterface(iface)) {
                        try self.addCallback(iface);
                    } else {
                        try self.interfaces.append(self.alloc, iface);
                    }
                },
                else => {},
            },
            .const_ => {},
        };
    }

    fn addCallback(self: *CGen, cb: *const ir.Interface) anyerror!void {
        const gop = try self.seen_callbacks.getOrPut(self.alloc, cb.qualified_name);
        if (gop.found_existing) return;
        try self.callbacks.append(self.alloc, cb);
    }

    fn collectImportedMarshalingTypes(self: *CGen, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| switch (item) {
            .module => |m| try self.collectImportedMarshalingTypes(m.items),
            .type_decl => |td| switch (td) {
                .struct_ => |s| try self.addStruct(s),
                .typedef => |t| {
                    if (isCollectionTypedefDecl(t)) {
                        try self.addSeqTypedef(t);
                    }
                },
                .interface => |iface| {
                    if (ir.isCallbackInterface(iface)) try self.addCallback(iface);
                },
                else => {},
            },
            .const_ => {},
        };
    }

    fn addStruct(self: *CGen, s: *const ir.Struct) anyerror!void {
        const gop = try self.seen_structs.getOrPut(self.alloc, s.qualified_name);
        if (gop.found_existing) return;
        // Ensure nested struct/sequence dependencies are collected first.
        if (s.base) |b| if (b == .struct_) try self.addStruct(b.struct_);
        for (s.members) |m| try self.collectTypeRefDeps(m.type_ref);
        try self.structs.append(self.alloc, s);
    }

    fn addUnion(self: *CGen, u: *const ir.Union) anyerror!void {
        const gop = try self.seen_unions.getOrPut(self.alloc, u.qualified_name);
        if (gop.found_existing) return;
        for (u.cases) |cas| try self.collectTypeRefDeps(cas.type_ref);
        try self.unions.append(self.alloc, u);
    }

    /// A `long double` crosses inside structs, unions and sequences, as
    /// `zidl_cdr.Float128`; the parameter, result and attribute glue
    /// doesn't convert one on its own yet.
    fn rejectBareLongDouble(self: *CGen, tr: ir.TypeRef, owner: []const u8, what: []const u8) anyerror!void {
        const r = cdr_skip.resolveAlias(tr);
        if (r != .base or r.base != .long_double) return;
        try self.opts.unsupportedMember("Python", owner, what, "the C ABI does not pass a long double on its own yet; put it in a struct", error.UnsupportedInterfaceType);
    }

    /// An operation's parameter and result types: refuses a bare `long
    /// double`, notes one held in a sequence, and collects what they name.
    fn collectOpLongDoubleDeps(self: *CGen, iface: *const ir.Interface, op: *const ir.Operation) anyerror!void {
        try self.rejectBareLongDoubleOp(iface, op);
        if (op.return_type) |rt| {
            self.noteLongDouble(rt);
            try self.collectTypeRefDeps(rt);
        }
        for (op.params) |p| {
            self.noteLongDouble(p.type_ref);
            try self.collectTypeRefDeps(p.type_ref);
        }
    }

    /// A type converted in place (an anonymous sequence) rather than through
    /// a collected struct, union or sequence typedef still needs the
    /// binary128 helpers.
    fn noteLongDouble(self: *CGen, tr: ir.TypeRef) void {
        if (holdsLongDouble(tr)) self.direct_long_double = true;
    }

    fn rejectBareLongDoubleOp(self: *CGen, iface: *const ir.Interface, op: *const ir.Operation) anyerror!void {
        const owner = try std.fmt.allocPrint(self.alloc, "{s}::{s}", .{ iface.qualified_name, op.name });
        defer self.alloc.free(owner);
        if (op.return_type) |rt| try self.rejectBareLongDouble(rt, owner, "result");
        for (op.params) |p| try self.rejectBareLongDouble(p.type_ref, owner, p.name);
    }

    fn addSeqTypedef(self: *CGen, t: *const ir.Typedef) anyerror!void {
        const gop = try self.seen_seqs.getOrPut(self.alloc, t.qualified_name);
        if (gop.found_existing) return;
        try self.collectTypeRefDeps(t.type_ref);
        try self.seq_typedefs.append(self.alloc, t);
    }

    fn collectTypeRefDeps(self: *CGen, tr: ir.TypeRef) anyerror!void {
        switch (tr) {
            .named => |td| switch (td) {
                .struct_ => |s| try self.addStruct(s),
                .union_ => |u| try self.addUnion(u),
                .typedef => |t| {
                    if (isCollectionTypedefDecl(t)) {
                        try self.addSeqTypedef(t);
                    } else {
                        try self.collectTypeRefDeps(t.type_ref);
                    }
                },
                .interface => |iface| {
                    if (ir.isCallbackInterface(iface)) {
                        try self.addCallback(iface);
                    }
                },
                else => {},
            },
            .sequence => |seq| try self.collectTypeRefDeps(seq.element.*),
            .map => |mp| {
                try self.collectTypeRefDeps(mp.key.*);
                try self.collectTypeRefDeps(mp.value.*);
            },
            else => {},
        }
    }

    fn emit(self: *CGen) !void {
        try self.collectAll(self.spec.items);
        try interface.collectSharedCAbiBoxFamilies(self.alloc, self.spec.items, &self.families);
        // Also collect deps referenced directly in interface operations (including imported structs and callbacks).
        for (self.interfaces.items) |iface| {
            var ops = std.ArrayListUnmanaged(*const ir.Operation).empty;
            defer ops.deinit(self.alloc);
            try collectAllInterfaceOps(self.alloc, iface, &ops);
            for (ops.items) |op| try self.collectOpLongDoubleDeps(iface, op);
            for (iface.attributes) |attr| {
                try self.rejectBareLongDouble(attr.type_ref, iface.qualified_name, attr.name);
                self.noteLongDouble(attr.type_ref);
            }
            for (iface.constructors) |*op| try self.collectOpLongDoubleDeps(iface, op);
            for (iface.statics) |*op| try self.collectOpLongDoubleDeps(iface, op);
        }
        var cb_i: usize = 0;
        while (cb_i < self.callbacks.items.len) : (cb_i += 1) {
            const cb = self.callbacks.items[cb_i];
            var ops = std.ArrayListUnmanaged(*const ir.Operation).empty;
            defer ops.deinit(self.alloc);
            try collectAllInterfaceOps(self.alloc, cb, &ops);
            for (ops.items) |op| try self.collectOpLongDoubleDeps(cb, op);
        }

        try self.emitPreamble();
        try self.emitRuntimeCore();
        try self.emitStructForwardDecls();
        try self.emitSeqForwardDecls();
        try self.emitFamilyResolvers();
        try self.emitStructMarshalers();
        try self.emitUnionMarshalers();
        try self.emitSeqMarshalers();
        try self.emitCallbackTrampolines();
        try self.emitInterfaceWrappers();
        try self.emitModuleInit();
    }

    fn emitPreamble(self: *CGen) !void {
        try self.print("/* Generated by zidl from {s}.idl — DO NOT EDIT */\n", .{self.opts.input_stem});
        try self.write("#define Py_LIMITED_API 0x030A0000\n");
        try self.write("#include <Python.h>\n");
        try self.write("#include <stdbool.h>\n");
        try self.write("#include <stdint.h>\n");
        try self.write("#include <stdlib.h>\n");
        try self.write("#include <string.h>\n");
        try self.write("#ifdef _WIN32\n#include <windows.h>\n#else\n#include <pthread.h>\n#endif\n\n");
        try self.print("#include \"{s}.h\"\n", .{self.opts.input_stem});
        if (self.spec.import_files.len != 0) {
            for (self.spec.import_files) |stem| {
                try self.print("#include \"{s}.h\"\n", .{stem});
            }
        } else {
            for (self.spec.imports) |imp| {
                const stem = try interface.includeStemForImport(self.alloc, imp);
                defer self.alloc.free(stem);
                try self.print("#include \"{s}.h\"\n", .{stem});
            }
        }
        if (self.opts.python_c_api_cdr_allocator) {
            // zidl_cdr_alloc and zidl_cdr_free: the IDL's own header includes
            // zidl_cdr.h only for some types.
            try self.write("#include \"zidl_allocator.h\"\n#include \"zidl_cdr.h\"\n");
        }
        try self.write("\n");
        if (self.opts.handle_retire_hook.len > 0) {
            try self.print("extern int {s}_observe(void (*fn)(void *ctx, void *handle), void *ctx);\n", .{self.opts.handle_retire_hook});
            try self.print("extern int {s}_unobserve(void (*fn)(void *ctx, void *handle), void *ctx);\n", .{self.opts.handle_retire_hook});
        }
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("extern int {s}(void *handle);\n", .{self.opts.handle_retire_query});
        }
        if (self.opts.listener_failure_report.len > 0) {
            try self.print("extern bool {s}(int reason);\n", .{self.opts.listener_failure_report});
        }
        if (self.opts.python_init_hook.len > 0) {
            try self.print("extern int {s}(PyObject *module);\n", .{self.opts.python_init_hook});
        }
        try self.write("\n");
    }

    fn emitRuntimeCore(self: *CGen) !void {
        try self.write(
            \\#if defined(__GNUC__) || defined(__clang__)
            \\#define ZIDL_PY_UNUSED __attribute__((unused))
            \\#else
            \\#define ZIDL_PY_UNUSED
            \\#endif
            \\
        );
        if (self.opts.python_c_api_cdr_allocator) {
            try self.write(
                \\ZIDL_PY_UNUSED static void *_zidl_py_alloc(size_t n) { return zidl_cdr_alloc(n ? n : 1); }
                \\ZIDL_PY_UNUSED static void _zidl_py_free(void *p, size_t n) { if (p) zidl_cdr_free(p, n); }
                \\ZIDL_PY_UNUSED static char *_zidl_py_strdup(const char *s, size_t len) {
                \\    char *out = (char *)zidl_cdr_alloc(len + 1);
                \\    if (!out) return NULL;
                \\    if (len) memcpy(out, s, len);
                \\    out[len] = '\0';
                \\    return out;
                \\}
                \\
            );
        } else {
            try self.write(
                \\ZIDL_PY_UNUSED static void *_zidl_py_alloc(size_t n) { return malloc(n ? n : 1); }
                \\ZIDL_PY_UNUSED static void _zidl_py_free(void *p, size_t n) { (void)n; free(p); }
                \\ZIDL_PY_UNUSED static char *_zidl_py_strdup(const char *s, size_t len) {
                \\    char *out = (char *)malloc(len + 1);
                \\    if (!out) return NULL;
                \\    if (len) memcpy(out, s, len);
                \\    out[len] = '\0';
                \\    return out;
                \\}
                \\
            );
        }

        try self.write(
            \\
            \\#ifdef _WIN32
            \\typedef CRITICAL_SECTION zidl_py_mutex_t;
            \\typedef volatile long zidl_py_atomic_t;
            \\#else
            \\typedef pthread_mutex_t zidl_py_mutex_t;
            \\typedef int zidl_py_atomic_t;
            \\#endif
            \\
            \\typedef struct zidl_py_listener_ctx {
            \\    PyObject *ref;
            \\    zidl_py_atomic_t refcount;
            \\} zidl_py_listener_ctx;
            \\
            \\#ifdef ZIDL_PY_IMPORT_RUNTIME
            \\extern int zidl_py_rt_can_enter(void);
            \\extern PyObject *zidl_py_rt_handle_new(void *ptr);
            \\extern void *zidl_py_rt_handle_ptr(PyObject *obj, int *is_retired_out);
            \\extern PyObject *zidl_py_rt_box_in_callback(void *ptr, const char *tag);
            \\extern PyObject *zidl_py_rt_new_struct(const char *qname);
            \\extern PyObject *zidl_py_rt_wrap_enum(const char *qname, long long value);
            \\extern zidl_py_listener_ctx *zidl_py_rt_listener_ctx_new(PyObject *py_listener);
            \\extern void zidl_py_rt_retain_listener_data(void *data);
            \\extern void zidl_py_rt_release_listener_data(void *data);
            \\extern void zidl_py_rt_report_listener_failure(int reason);
            \\#define _zidl_py_can_enter zidl_py_rt_can_enter
            \\#define _zidl_py_handle_new zidl_py_rt_handle_new
            \\#define _zidl_py_handle_ptr zidl_py_rt_handle_ptr
            \\#define _zidl_py_box_in_callback zidl_py_rt_box_in_callback
            \\#define _zidl_py_new_struct zidl_py_rt_new_struct
            \\#define _zidl_py_wrap_enum zidl_py_rt_wrap_enum
            \\#define _zidl_py_listener_ctx_new zidl_py_rt_listener_ctx_new
            \\#define zidl_py_retain_listener_data zidl_py_rt_retain_listener_data
            \\#define zidl_py_release_listener_data zidl_py_rt_release_listener_data
            \\#define _zidl_py_report_listener_failure zidl_py_rt_report_listener_failure
            \\#else
            \\#ifdef ZIDL_PY_EXPORT_RUNTIME
            \\#define ZIDL_PY_RT_API
            \\#define _zidl_py_can_enter zidl_py_rt_can_enter
            \\#define _zidl_py_handle_new zidl_py_rt_handle_new
            \\#define _zidl_py_handle_ptr zidl_py_rt_handle_ptr
            \\#define _zidl_py_box_in_callback zidl_py_rt_box_in_callback
            \\#define _zidl_py_new_struct zidl_py_rt_new_struct
            \\#define _zidl_py_wrap_enum zidl_py_rt_wrap_enum
            \\#define _zidl_py_listener_ctx_new zidl_py_rt_listener_ctx_new
            \\#define zidl_py_retain_listener_data zidl_py_rt_retain_listener_data
            \\#define zidl_py_release_listener_data zidl_py_rt_release_listener_data
            \\#define _zidl_py_report_listener_failure zidl_py_rt_report_listener_failure
            \\#else
            \\#define ZIDL_PY_RT_API ZIDL_PY_UNUSED static
            \\#endif
            \\
            \\#ifdef _WIN32
            \\static void zidl_py_mutex_init(zidl_py_mutex_t *m) { InitializeCriticalSection(m); }
            \\static void zidl_py_mutex_lock(zidl_py_mutex_t *m) { EnterCriticalSection(m); }
            \\static void zidl_py_mutex_unlock(zidl_py_mutex_t *m) { LeaveCriticalSection(m); }
            \\static int zidl_py_atomic_load(volatile long *p) { return (int)InterlockedCompareExchange(p, 0, 0); }
            \\static void zidl_py_atomic_store(volatile long *p, int v) { InterlockedExchange(p, (long)v); }
            \\static int zidl_py_atomic_inc(volatile long *p) { return (int)InterlockedIncrement(p); }
            \\static int zidl_py_atomic_dec(volatile long *p) { return (int)InterlockedDecrement(p); }
            \\#else
            \\static void zidl_py_mutex_init(zidl_py_mutex_t *m) { pthread_mutex_init(m, NULL); }
            \\static void zidl_py_mutex_lock(zidl_py_mutex_t *m) { pthread_mutex_lock(m); }
            \\static void zidl_py_mutex_unlock(zidl_py_mutex_t *m) { pthread_mutex_unlock(m); }
            \\static int zidl_py_atomic_load(int *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
            \\static void zidl_py_atomic_store(int *p, int v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
            \\static int zidl_py_atomic_inc(int *p) { return __atomic_add_fetch(p, 1, __ATOMIC_ACQ_REL); }
            \\static int zidl_py_atomic_dec(int *p) { return __atomic_sub_fetch(p, 1, __ATOMIC_ACQ_REL); }
            \\#endif
            \\
            \\typedef struct ZidlPyHandle {
            \\    PyObject_HEAD
            \\    void *ptr;
            \\    zidl_py_atomic_t retired;
            \\    int linked;
            \\    struct ZidlPyHandle *next;
            \\    struct ZidlPyHandle *prev;
            \\} ZidlPyHandle;
            \\
            \\#define ZIDL_PY_HANDLE_BUCKETS 256
            \\static zidl_py_mutex_t g_handle_mu;
            \\static int g_handle_mu_inited = 0;
            \\static ZidlPyHandle *g_handle_buckets[ZIDL_PY_HANDLE_BUCKETS];
            \\static PyObject *g_handle_type = NULL;
            \\static PyObject *g_type_registry = NULL;
            \\static PyObject *g_box_cb = NULL;
            \\static zidl_py_atomic_t g_finalizing = 0;
            \\
            \\static size_t _zidl_py_hash_ptr(void *p) {
            \\    uintptr_t x = (uintptr_t)p;
            \\    x ^= x >> 16;
            \\    return (size_t)((x >> 3) & (ZIDL_PY_HANDLE_BUCKETS - 1));
            \\}
            \\
            \\static void _zidl_py_at_exit(void) {
            \\    zidl_py_atomic_store(&g_finalizing, 1);
            \\}
            \\
            \\static PyObject *_zidl_py_mark_finalizing(PyObject *self, PyObject *args) {
            \\    (void)self; (void)args;
            \\    zidl_py_atomic_store(&g_finalizing, 1);
            \\    Py_RETURN_NONE;
            \\}
            \\
            \\ZIDL_PY_RT_API int _zidl_py_can_enter(void) {
            \\    return Py_IsInitialized() && !zidl_py_atomic_load(&g_finalizing);
            \\}
            \\
            \\static void _zidl_py_unlink_locked(ZidlPyHandle *h) {
            \\    if (!h->linked) return;
            \\    size_t b = _zidl_py_hash_ptr(h->ptr);
            \\    if (h->prev) h->prev->next = h->next;
            \\    else g_handle_buckets[b] = h->next;
            \\    if (h->next) h->next->prev = h->prev;
            \\    h->next = NULL;
            \\    h->prev = NULL;
            \\    h->linked = 0;
            \\}
            \\
            \\/* Pure C handle-retire observer: never acquires the Python GIL. */
            \\ZIDL_PY_UNUSED static void _zidl_py_on_retire(void *ctx, void *handle) {
            \\    (void)ctx;
            \\    if (!handle || !g_handle_mu_inited) return;
            \\    zidl_py_mutex_lock(&g_handle_mu);
            \\    size_t b = _zidl_py_hash_ptr(handle);
            \\    ZidlPyHandle *cur = g_handle_buckets[b];
            \\    while (cur) {
            \\        ZidlPyHandle *next = cur->next;
            \\        if (cur->ptr == handle) {
            \\            _zidl_py_unlink_locked(cur);
            \\            cur->ptr = NULL;
            \\            zidl_py_atomic_store(&cur->retired, 1);
            \\        }
            \\        cur = next;
            \\    }
            \\    zidl_py_mutex_unlock(&g_handle_mu);
            \\}
            \\
            \\static void _zidl_py_handle_dealloc(PyObject *self_obj) {
            \\    ZidlPyHandle *h = (ZidlPyHandle *)self_obj;
            \\    if (g_handle_mu_inited) {
            \\        zidl_py_mutex_lock(&g_handle_mu);
            \\        _zidl_py_unlink_locked(h);
            \\        zidl_py_mutex_unlock(&g_handle_mu);
            \\    }
            \\    PyObject_Free(self_obj);
            \\}
            \\
            \\static PyObject *_zidl_py_handle_is_retired(PyObject *self_obj, PyObject *args) {
            \\    (void)args;
            \\    ZidlPyHandle *h = (ZidlPyHandle *)self_obj;
            \\    void *p = NULL;
            \\    int r = 0;
            \\    if (g_handle_mu_inited) {
            \\        zidl_py_mutex_lock(&g_handle_mu);
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\        zidl_py_mutex_unlock(&g_handle_mu);
            \\    } else {
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\    }
            \\    if (p == NULL) r = 1;
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("    if (!r && {s}(p)) r = 1;\n", .{self.opts.handle_retire_query});
        }
        try self.write(
            \\    return PyBool_FromLong(r);
            \\}
            \\
            \\static PyObject *_zidl_py_handle_raw_ptr(PyObject *self_obj, PyObject *args) {
            \\    (void)args;
            \\    ZidlPyHandle *h = (ZidlPyHandle *)self_obj;
            \\    void *p = NULL;
            \\    int r = 0;
            \\    if (g_handle_mu_inited) {
            \\        zidl_py_mutex_lock(&g_handle_mu);
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\        zidl_py_mutex_unlock(&g_handle_mu);
            \\    } else {
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\    }
            \\    if (r || p == NULL) return PyLong_FromUnsignedLongLong(0);
            \\    return PyLong_FromUnsignedLongLong((unsigned long long)(uintptr_t)p);
            \\}
            \\
            \\static PyObject *_zidl_py_handle_retire(PyObject *self_obj, PyObject *args) {
            \\    (void)args;
            \\    ZidlPyHandle *h = (ZidlPyHandle *)self_obj;
            \\    if (g_handle_mu_inited) {
            \\        zidl_py_mutex_lock(&g_handle_mu);
            \\        _zidl_py_unlink_locked(h);
            \\        h->ptr = NULL;
            \\        zidl_py_atomic_store(&h->retired, 1);
            \\        zidl_py_mutex_unlock(&g_handle_mu);
            \\    } else {
            \\        h->ptr = NULL;
            \\        zidl_py_atomic_store(&h->retired, 1);
            \\    }
            \\    Py_RETURN_NONE;
            \\}
            \\
            \\static PyMethodDef g_handle_methods[] = {
            \\    {"is_retired", _zidl_py_handle_is_retired, METH_NOARGS, NULL},
            \\    {"raw_ptr", _zidl_py_handle_raw_ptr, METH_NOARGS, NULL},
            \\    {"retire", _zidl_py_handle_retire, METH_NOARGS, NULL},
            \\    {NULL, NULL, 0, NULL}
            \\};
            \\
            \\static PyType_Slot g_handle_slots[] = {
            \\    {Py_tp_dealloc, (void *)_zidl_py_handle_dealloc},
            \\    {Py_tp_methods, g_handle_methods},
            \\    {0, NULL}
            \\};
            \\
            \\static PyType_Spec g_handle_spec = {
            \\    "zidl_py.ZidlPyHandle",
            \\    sizeof(ZidlPyHandle),
            \\    0,
            \\    Py_TPFLAGS_DEFAULT,
            \\    g_handle_slots
            \\};
            \\
            \\ZIDL_PY_RT_API PyObject *_zidl_py_handle_new(void *ptr) {
            \\    if (!ptr) Py_RETURN_NONE;
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("    if ({s}(ptr)) Py_RETURN_NONE;\n", .{self.opts.handle_retire_query});
        }
        try self.write(
            \\    ZidlPyHandle *h = PyObject_New(ZidlPyHandle, (PyTypeObject *)g_handle_type);
            \\    if (!h) return NULL;
            \\    h->ptr = ptr;
            \\    h->retired = 0;
            \\    h->linked = 0;
            \\    h->next = NULL;
            \\    h->prev = NULL;
            \\    zidl_py_mutex_lock(&g_handle_mu);
            \\    size_t b = _zidl_py_hash_ptr(ptr);
            \\    h->next = g_handle_buckets[b];
            \\    if (g_handle_buckets[b]) g_handle_buckets[b]->prev = h;
            \\    g_handle_buckets[b] = h;
            \\    h->linked = 1;
            \\    zidl_py_mutex_unlock(&g_handle_mu);
            \\    return (PyObject *)h;
            \\}
            \\
            \\ZIDL_PY_RT_API void *_zidl_py_handle_ptr(PyObject *obj, int *is_retired_out) {
            \\    if (is_retired_out) *is_retired_out = 0;
            \\    if (!obj || obj == Py_None) return NULL;
            \\    if (!PyObject_TypeCheck(obj, (PyTypeObject *)g_handle_type)) {
            \\        PyObject *inner = PyObject_GetAttrString(obj, "_h");
            \\        if (!inner) { PyErr_Clear(); return NULL; }
            \\        void *p = _zidl_py_handle_ptr(inner, is_retired_out);
            \\        Py_DECREF(inner);
            \\        return p;
            \\    }
            \\    ZidlPyHandle *h = (ZidlPyHandle *)obj;
            \\    void *p = NULL;
            \\    int r = 0;
            \\    if (g_handle_mu_inited) {
            \\        zidl_py_mutex_lock(&g_handle_mu);
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\        zidl_py_mutex_unlock(&g_handle_mu);
            \\    } else {
            \\        r = zidl_py_atomic_load(&h->retired);
            \\        p = h->ptr;
            \\    }
            \\    if (r || p == NULL) {
            \\        if (is_retired_out) *is_retired_out = 1;
            \\        return NULL;
            \\    }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("    if ({s}(p)) {{ if (is_retired_out) *is_retired_out = 1; return NULL; }}\n", .{self.opts.handle_retire_query});
        }
        try self.write(
            \\    return p;
            \\}
            \\
            \\static PyObject *_zidl_py_register_types(PyObject *self, PyObject *args) {
            \\    (void)self;
            \\    PyObject *mapping = NULL;
            \\    PyObject *box_cb = NULL;
            \\    if (!PyArg_ParseTuple(args, "O|O", &mapping, &box_cb)) return NULL;
            \\    if (!g_type_registry) g_type_registry = PyDict_New();
            \\    if (!g_type_registry) return NULL;
            \\    if (PyDict_Update(g_type_registry, mapping) < 0) return NULL;
            \\    if (box_cb && box_cb != Py_None) {
            \\        Py_XDECREF(g_box_cb);
            \\        Py_INCREF(box_cb);
            \\        g_box_cb = box_cb;
            \\    }
            \\    Py_RETURN_NONE;
            \\}
            \\
            \\ZIDL_PY_RT_API PyObject *_zidl_py_box_in_callback(void *ptr, const char *tag) {
            \\    if (!ptr) Py_RETURN_NONE;
            \\    PyObject *h = _zidl_py_handle_new(ptr);
            \\    if (!h) return NULL;
            \\    if (h == Py_None) return h;
            \\    if (!g_box_cb) return h;
            \\    PyObject *tag_obj = PyUnicode_FromString(tag);
            \\    if (!tag_obj) { Py_DECREF(h); return NULL; }
            \\    PyObject *wrapped = PyObject_CallFunctionObjArgs(g_box_cb, h, tag_obj, NULL);
            \\    Py_DECREF(h);
            \\    Py_DECREF(tag_obj);
            \\    return wrapped;
            \\}
            \\
            \\ZIDL_PY_RT_API PyObject *_zidl_py_new_struct(const char *qname) {
            \\    if (!g_type_registry) {
            \\        PyErr_Format(PyExc_RuntimeError, "zidl Python type registry not initialized for %s", qname);
            \\        return NULL;
            \\    }
            \\    PyObject *cls = PyDict_GetItemString(g_type_registry, qname);
            \\    if (!cls) {
            \\        PyErr_Format(PyExc_RuntimeError, "zidl Python type not registered: %s", qname);
            \\        return NULL;
            \\    }
            \\    return PyObject_CallObject(cls, NULL);
            \\}
            \\
            \\ZIDL_PY_RT_API PyObject *_zidl_py_wrap_enum(const char *qname, long long value) {
            \\    PyObject *v = PyLong_FromLongLong(value);
            \\    if (!v) return NULL;
            \\    if (!g_type_registry) return v;
            \\    PyObject *cls = PyDict_GetItemString(g_type_registry, qname);
            \\    if (!cls) return v;
            \\    PyObject *res = PyObject_CallFunctionObjArgs(cls, v, NULL);
            \\    Py_DECREF(v);
            \\    return res;
            \\}
            \\
            \\ZIDL_PY_RT_API void zidl_py_retain_listener_data(void *data) {
            \\    if (!data) return;
            \\    zidl_py_listener_ctx *ctx = (zidl_py_listener_ctx *)data;
            \\    zidl_py_atomic_inc(&ctx->refcount);
            \\}
            \\
            \\ZIDL_PY_RT_API void zidl_py_release_listener_data(void *data) {
            \\    if (!data) return;
            \\    zidl_py_listener_ctx *ctx = (zidl_py_listener_ctx *)data;
            \\    if (zidl_py_atomic_dec(&ctx->refcount) != 0) return;
            \\    if (_zidl_py_can_enter()) {
            \\        PyGILState_STATE gstate = PyGILState_Ensure();
            \\        Py_XDECREF(ctx->ref);
            \\        PyGILState_Release(gstate);
            \\    }
            \\    free(ctx);
            \\}
            \\
            \\ZIDL_PY_RT_API zidl_py_listener_ctx *_zidl_py_listener_ctx_new(PyObject *py_listener) {
            \\    zidl_py_listener_ctx *ctx = (zidl_py_listener_ctx *)malloc(sizeof(zidl_py_listener_ctx));
            \\    if (!ctx) { PyErr_NoMemory(); return NULL; }
            \\    Py_INCREF(py_listener);
            \\    ctx->ref = py_listener;
            \\    ctx->refcount = 1;
            \\    return ctx;
            \\}
            \\
            \\ZIDL_PY_RT_API void _zidl_py_report_listener_failure(int reason) {
            \\
        );
        if (self.opts.listener_failure_report.len > 0) {
            try self.print("    (void){s}(reason);\n", .{self.opts.listener_failure_report});
        } else {
            try self.write("    (void)reason;\n");
        }
        try self.write(
            \\}
            \\#endif /* ZIDL_PY_IMPORT_RUNTIME */
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_i64_range(PyObject *obj, int64_t lo, int64_t hi, int64_t *out) {
            \\    long long v = PyLong_AsLongLong(obj);
            \\    if (v == -1 && PyErr_Occurred()) return -1;
            \\    if ((int64_t)v < lo || (int64_t)v > hi) {
            \\        PyErr_SetString(PyExc_OverflowError, "integer out of IDL type range");
            \\        return -1;
            \\    }
            \\    *out = (int64_t)v;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_u64_range(PyObject *obj, uint64_t hi, uint64_t *out) {
            \\    unsigned long long v = PyLong_AsUnsignedLongLong(obj);
            \\    if (v == (unsigned long long)-1 && PyErr_Occurred()) return -1;
            \\    if ((uint64_t)v > hi) {
            \\        PyErr_SetString(PyExc_OverflowError, "unsigned integer out of IDL type range");
            \\        return -1;
            \\    }
            \\    *out = (uint64_t)v;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_decode_single_cp(PyObject *obj, uint32_t *cp_out) {
            \\    if (!PyUnicode_Check(obj)) {
            \\        PyErr_SetString(PyExc_TypeError, "expected single-character str");
            \\        return -1;
            \\    }
            \\    Py_ssize_t slen = 0;
            \\    const char *s = PyUnicode_AsUTF8AndSize(obj, &slen);
            \\    if (!s) return -1;
            \\    const unsigned char *u = (const unsigned char *)s;
            \\    uint32_t cp = 0;
            \\    Py_ssize_t need = 0;
            \\    if (slen == 0) {
            \\        PyErr_SetString(PyExc_ValueError, "expected single-character str, got empty str");
            \\        return -1;
            \\    }
            \\    if (u[0] < 0x80) { cp = u[0]; need = 1; }
            \\    else if ((u[0] & 0xE0) == 0xC0 && slen >= 2) { cp = ((uint32_t)(u[0] & 0x1F) << 6) | (uint32_t)(u[1] & 0x3F); need = 2; }
            \\    else if ((u[0] & 0xF0) == 0xE0 && slen >= 3) { cp = ((uint32_t)(u[0] & 0x0F) << 12) | ((uint32_t)(u[1] & 0x3F) << 6) | (uint32_t)(u[2] & 0x3F); need = 3; }
            \\    else if ((u[0] & 0xF8) == 0xF0 && slen >= 4) { cp = ((uint32_t)(u[0] & 0x07) << 18) | ((uint32_t)(u[1] & 0x3F) << 12) | ((uint32_t)(u[2] & 0x3F) << 6) | (uint32_t)(u[3] & 0x3F); need = 4; }
            \\    else { PyErr_SetString(PyExc_ValueError, "invalid UTF-8 character"); return -1; }
            \\    if (slen != need) {
            \\        PyErr_SetString(PyExc_ValueError, "expected single-character str");
            \\        return -1;
            \\    }
            \\    *cp_out = cp;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_char(PyObject *obj, char *out) {
            \\    uint32_t cp = 0;
            \\    if (_zidl_py_decode_single_cp(obj, &cp) < 0) return -1;
            \\    if (cp > 0xFF) {
            \\        PyErr_SetString(PyExc_ValueError, "char code point out of 0..255 range");
            \\        return -1;
            \\    }
            \\    *out = (char)(unsigned char)cp;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static PyObject *_zidl_py_from_char(char c) {
            \\    unsigned char uc = (unsigned char)c;
            \\    if (uc < 0x80) {
            \\        char b[2] = { c, '\0' };
            \\        return PyUnicode_FromStringAndSize(b, 1);
            \\    }
            \\    char b[3] = { (char)(0xC0 | (uc >> 6)), (char)(0x80 | (uc & 0x3F)), '\0' };
            \\    return PyUnicode_FromStringAndSize(b, 2);
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_wchar(PyObject *obj, uint16_t *out) {
            \\    uint32_t cp = 0;
            \\    if (_zidl_py_decode_single_cp(obj, &cp) < 0) return -1;
            \\    if (cp > 0xFFFF) {
            \\        PyErr_SetString(PyExc_ValueError, "wchar code point out of BMP range (0..65535)");
            \\        return -1;
            \\    }
            \\    *out = (uint16_t)cp;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static PyObject *_zidl_py_from_wchar(uint16_t w) {
            \\    union { uint16_t u; uint8_t b[2]; } _end = { 1 };
            \\    int bo = _end.b[0] ? -1 : 1;
            \\    return PyUnicode_DecodeUTF16((const char *)&w, 2, NULL, &bo);
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_string_alloc(PyObject *obj, char **out) {
            \\    Py_ssize_t slen = 0;
            \\    const char *s = PyUnicode_AsUTF8AndSize(obj, &slen);
            \\    if (!s) return -1;
            \\    if (slen > 0 && memchr(s, '\0', (size_t)slen) != NULL) {
            \\        PyErr_SetString(PyExc_ValueError, "string must not contain embedded NUL");
            \\        return -1;
            \\    }
            \\    char *dup = _zidl_py_strdup(s, (size_t)slen);
            \\    if (!dup) { PyErr_NoMemory(); return -1; }
            \\    *out = dup;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_string_bounded(PyObject *obj, char *out, size_t max_bytes) {
            \\    Py_ssize_t slen = 0;
            \\    const char *s = PyUnicode_AsUTF8AndSize(obj, &slen);
            \\    if (!s) return -1;
            \\    if (slen > 0 && memchr(s, '\0', (size_t)slen) != NULL) {
            \\        PyErr_SetString(PyExc_ValueError, "string must not contain embedded NUL");
            \\        return -1;
            \\    }
            \\    if ((size_t)slen > max_bytes) {
            \\        PyErr_SetString(PyExc_ValueError, "bounded string exceeds bound");
            \\        return -1;
            \\    }
            \\    if (slen > 0) memcpy(out, s, (size_t)slen);
            \\    out[slen] = '\0';
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_wstring_alloc(PyObject *obj, uint16_t **out) {
            \\    if (!PyUnicode_Check(obj)) {
            \\        PyErr_SetString(PyExc_TypeError, "expected str for wstring");
            \\        return -1;
            \\    }
            \\    PyObject *u16 = PyUnicode_AsUTF16String(obj);
            \\    if (!u16) return -1;
            \\    Py_ssize_t nbytes = PyBytes_Size(u16);
            \\    const char *raw = PyBytes_AsString(u16);
            \\    size_t units = (nbytes >= 2) ? (size_t)(nbytes - 2) / 2 : 0;
            \\    for (size_t _i = 0; _i < units; _i++) {
            \\        uint16_t _cu = 0;
            \\        memcpy(&_cu, raw + 2 + _i * 2, sizeof(uint16_t));
            \\        if (_cu == 0) {
            \\            Py_DECREF(u16);
            \\            PyErr_SetString(PyExc_ValueError, "wstring must not contain embedded NUL");
            \\            return -1;
            \\        }
            \\    }
            \\    uint16_t *buf = (uint16_t *)_zidl_py_alloc((units + 1) * sizeof(uint16_t));
            \\    if (!buf) { Py_DECREF(u16); PyErr_NoMemory(); return -1; }
            \\    if (units > 0) memcpy(buf, raw + 2, units * sizeof(uint16_t));
            \\    buf[units] = 0;
            \\    Py_DECREF(u16);
            \\    *out = buf;
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static int _zidl_py_to_wstring_bounded(PyObject *obj, uint16_t *out, size_t max_units) {
            \\    if (!PyUnicode_Check(obj)) {
            \\        PyErr_SetString(PyExc_TypeError, "expected str for wstring");
            \\        return -1;
            \\    }
            \\    PyObject *u16 = PyUnicode_AsUTF16String(obj);
            \\    if (!u16) return -1;
            \\    Py_ssize_t nbytes = PyBytes_Size(u16);
            \\    const char *raw = PyBytes_AsString(u16);
            \\    size_t units = (nbytes >= 2) ? (size_t)(nbytes - 2) / 2 : 0;
            \\    for (size_t _i = 0; _i < units; _i++) {
            \\        uint16_t _cu = 0;
            \\        memcpy(&_cu, raw + 2 + _i * 2, sizeof(uint16_t));
            \\        if (_cu == 0) {
            \\            Py_DECREF(u16);
            \\            PyErr_SetString(PyExc_ValueError, "wstring must not contain embedded NUL");
            \\            return -1;
            \\        }
            \\    }
            \\    if (units > max_units) {
            \\        Py_DECREF(u16);
            \\        PyErr_SetString(PyExc_ValueError, "wstring exceeds declared bound");
            \\        return -1;
            \\    }
            \\    if (units > 0) memcpy(out, raw + 2, units * sizeof(uint16_t));
            \\    out[units] = 0;
            \\    Py_DECREF(u16);
            \\    return 0;
            \\}
            \\
            \\ZIDL_PY_UNUSED static PyObject *_zidl_py_from_wstring(const uint16_t *ws) {
            \\    if (!ws) return PyUnicode_FromString("");
            \\    size_t units = 0;
            \\    while (ws[units] != 0) units++;
            \\    union { uint16_t u; uint8_t b[2]; } _end = { 1 };
            \\    int bo = _end.b[0] ? -1 : 1;
            \\    return PyUnicode_DecodeUTF16((const char *)ws, (Py_ssize_t)(units * 2), NULL, &bo);
            \\}
            \\
            \\ZIDL_PY_UNUSED static void _zidl_py_free_wstring(uint16_t **p) {
            \\    if (*p) {
            \\        size_t units = 0;
            \\        while ((*p)[units] != 0) units++;
            \\        _zidl_py_free(*p, (units + 1) * sizeof(uint16_t));
            \\        *p = NULL;
            \\    }
            \\}
            \\
            \\
        );
    }

    fn emitStructForwardDecls(self: *CGen) !void {
        for (self.structs.items) |s| try self.emitMarshalerForwardDecls(s.qualified_name);
        for (self.unions.items) |u| try self.emitMarshalerForwardDecls(u.qualified_name);
        if (!self.usesLongDouble()) return self.write("\n");
        try self.write(
            \\/* binary128 crosses as zidl_cdr.Float128: 16 bytes, most significant first. */
            \\ZIDL_PY_UNUSED static int _zidl_py_to_f128(PyObject *o, ZidlFloat128 *out) {
            \\    if (!PyBytes_Check(o) || PyBytes_Size(o) != 16) {
            \\        PyErr_SetString(PyExc_TypeError, "long double must be a 16-byte zidl_cdr.Float128");
            \\        return -1;
            \\    }
            \\    memcpy(out->bytes, PyBytes_AsString(o), 16);
            \\    return 0;
            \\}
            \\ZIDL_PY_UNUSED static PyObject *_zidl_py_from_f128(const ZidlFloat128 *v) {
            \\    static PyObject *cls = NULL;
            \\    if (!cls) {
            \\        PyObject *m = PyImport_ImportModule("zidl_cdr");
            \\        if (!m) return NULL;
            \\        cls = PyObject_GetAttrString(m, "Float128");
            \\        Py_DECREF(m);
            \\        if (!cls) return NULL;
            \\    }
            \\    PyObject *b = PyBytes_FromStringAndSize((const char *)v->bytes, 16);
            \\    if (!b) return NULL;
            \\    PyObject *r = PyObject_CallFunctionObjArgs(cls, b, NULL);
            \\    Py_DECREF(b);
            \\    return r;
            \\}
            \\
            \\
        );
    }

    /// Whether any type this module marshals holds a `long double`. Named
    /// types it holds are collected themselves, so direct members suffice.
    fn usesLongDouble(self: *const CGen) bool {
        if (self.direct_long_double) return true;
        for (self.structs.items) |s| for (s.members) |m| if (holdsLongDouble(m.type_ref)) return true;
        for (self.unions.items) |u| for (u.cases) |cas| if (holdsLongDouble(cas.type_ref)) return true;
        for (self.seq_typedefs.items) |t| if (holdsLongDouble(t.type_ref)) return true;
        return false;
    }

    fn holdsLongDouble(tr: ir.TypeRef) bool {
        return switch (tr) {
            .base => |b| b == .long_double,
            .sequence => |seq| holdsLongDouble(seq.element.*),
            .named => |td| td == .typedef and holdsLongDouble(td.typedef.type_ref),
            else => false,
        };
    }

    fn emitMarshalerForwardDecls(self: *CGen, qname: []const u8) !void {
        const cn = try self.cName(qname);
        defer self.alloc.free(cn);
        try self.print("ZIDL_PY_UNUSED static int _zidl_py_to_{s}(PyObject *py, {s} *out);\n", .{ cn, cn });
        try self.print("ZIDL_PY_UNUSED static int _zidl_py_from_{s}(const {s} *in, PyObject *py);\n", .{ cn, cn });
        try self.print("ZIDL_PY_UNUSED static void _zidl_py_cleanup_{s}({s} *v);\n", .{ cn, cn });
    }

    fn emitSeqForwardDecls(self: *CGen) !void {
        for (self.seq_typedefs.items) |t| {
            const cn = try self.cName(t.qualified_name);
            defer self.alloc.free(cn);
            try self.print("ZIDL_PY_UNUSED static int _zidl_py_to_{s}(PyObject *py, {s} *out);\n", .{ cn, cn });
            try self.print("ZIDL_PY_UNUSED static int _zidl_py_from_{s}(const {s} *in, PyObject *py);\n", .{ cn, cn });
            try self.print("ZIDL_PY_UNUSED static void _zidl_py_cleanup_{s}({s} *v);\n", .{ cn, cn });
        }
        try self.write("\n");
    }

    // ── Shared-box most-derived downcast resolvers ────────────────────────────

    fn emitFamilyResolvers(self: *CGen) !void {
        var it = self.families.iterator();
        while (it.next()) |entry| {
            const root_qname = entry.key_ptr.*;
            const members = entry.value_ptr.items;
            if (members.len <= 1) continue;
            const root_cn = try self.cName(root_qname);
            defer self.alloc.free(root_cn);
            try self.print("ZIDL_PY_UNUSED static const char *_zidl_py_resolve_{s}(void *ptr) {{\n", .{root_cn});
            try self.write("    if (!ptr) return NULL;\n");
            // Sort deepest inheritance depth first so leaf types match before intermediate bases.
            const sorted = try self.alloc.dupe(*const ir.Interface, members);
            defer self.alloc.free(sorted);
            std.mem.sort(*const ir.Interface, sorted, {}, struct {
                fn less(_: void, a: *const ir.Interface, b: *const ir.Interface) bool {
                    return primaryDepth(a) > primaryDepth(b);
                }
            }.less);
            for (sorted) |iface| {
                if (std.mem.eql(u8, iface.qualified_name, root_qname)) continue;
                try self.write("    {\n");
                try self.print("        void *_cur = ptr;\n", .{});
                // Walk downcast chain from root down to iface.
                var chain = std.ArrayListUnmanaged(*const ir.Interface).empty;
                defer chain.deinit(self.alloc);
                var cur = iface;
                while (!std.mem.eql(u8, cur.qualified_name, root_qname)) {
                    try chain.append(self.alloc, cur);
                    cur = cur.bases[0].interface;
                }
                var idx: usize = chain.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const derived = chain.items[idx];
                    const base_iface = derived.bases[0].interface;
                    const base_cn = try self.cName(base_iface.qualified_name);
                    defer self.alloc.free(base_cn);
                    const der_cn = try self.cName(derived.qualified_name);
                    defer self.alloc.free(der_cn);
                    try self.print("        if (_cur) _cur = (void *){s}_as_{s}(({s})_cur);\n", .{ base_cn, der_cn, base_cn });
                }
                try self.print("        if (_cur) return \"{s}\";\n", .{iface.qualified_name});
                try self.write("    }\n");
            }
            try self.print("    return \"{s}\";\n}}\n\n", .{root_qname});
        }
    }

    fn primaryDepth(iface: *const ir.Interface) usize {
        var d: usize = 0;
        var cur = iface;
        while (cur.bases.len > 0 and cur.bases[0] == .interface and ir.hasSharedCAbiBox(cur.bases[0].interface)) {
            cur = cur.bases[0].interface;
            d += 1;
        }
        return d;
    }

    fn emitResolveTagExpr(self: *CGen, iface: *const ir.Interface, ptr_var: []const u8) ![]u8 {
        const root = interface.sharedCAbiBoxFamilyRoot(iface);
        if (self.families.get(root.qualified_name)) |fam| {
            if (fam.items.len > 1) {
                const root_cn = try self.cName(root.qualified_name);
                defer self.alloc.free(root_cn);
                return std.fmt.allocPrint(self.alloc, "_zidl_py_resolve_{s}((void *){s})", .{ root_cn, ptr_var });
            }
        }
        return std.fmt.allocPrint(self.alloc, "\"{s}\"", .{iface.qualified_name});
    }

    // ── Struct marshalers ─────────────────────────────────────────────────────

    fn emitStructMarshalers(self: *CGen) !void {
        for (self.structs.items) |s| {
            const cn = try self.cName(s.qualified_name);
            defer self.alloc.free(cn);
            const fields = try canonical.wireFields(self.alloc, s, false);
            defer self.alloc.free(fields);

            // to_C
            try self.print("static int _zidl_py_to_{s}(PyObject *py, {s} *out) {{\n", .{ cn, cn });
            try self.print("    memset(out, 0, sizeof({s}));\n", .{cn});
            try self.write("    if (!py || py == Py_None) return 0;\n");
            for (fields) |f| {
                const m = f.member.*;
                const opt_idx = optionalBit(f);
                const c_path = try cMemberAccess(self.alloc, f, "out->");
                defer self.alloc.free(c_path);
                const py_attr = try pyIdent(self.alloc, m.name);
                defer self.alloc.free(py_attr);
                try self.print("    {{\n        PyObject *_attr = PyObject_GetAttrString(py, \"{s}\");\n", .{py_attr});
                try self.write("        if (!_attr) return -1;\n");
                if (m.annotations.is_external) {
                    try self.emitPyToExternal(m.type_ref, m.dimensions, c_path);
                } else if (m.annotations.is_optional) {
                    const pres_path = try cPresentAccess(self.alloc, f, "out->");
                    defer self.alloc.free(pres_path);
                    try self.write("        if (_attr != Py_None) {\n");
                    try self.print("            {s} |= (1ULL << {d});\n", .{ pres_path, opt_idx });
                    const start = self.out.items.len;
                    try self.emitPyToField(m.type_ref, m.dimensions, "_attr", c_path, "            ");
                    try self.releaseAttrOnFailure(start);
                    try self.write("        }\n");
                } else {
                    const start = self.out.items.len;
                    try self.emitPyToField(m.type_ref, m.dimensions, "_attr", c_path, "        ");
                    try self.releaseAttrOnFailure(start);
                }
                try self.write("        Py_DECREF(_attr);\n    }\n");
            }
            try self.write("    return 0;\n}\n\n");

            // from_C
            try self.print("static int _zidl_py_from_{s}(const {s} *in, PyObject *py) {{\n", .{ cn, cn });
            try self.write("    (void)in; (void)py;\n");
            try self.write("    if (!py || py == Py_None) return 0;\n");
            for (fields) |f| {
                const m = f.member.*;
                const fopt_idx = optionalBit(f);
                const c_path = try cMemberAccess(self.alloc, f, "in->");
                defer self.alloc.free(c_path);
                const py_attr = try pyIdent(self.alloc, m.name);
                defer self.alloc.free(py_attr);
                try self.write("    {\n        PyObject *_val = NULL;\n");
                if (m.annotations.is_external) {
                    try self.emitExternalToPy(m.type_ref, m.dimensions, c_path, "        ");
                } else if (m.annotations.is_optional) {
                    const pres_path = try cPresentAccess(self.alloc, f, "in->");
                    defer self.alloc.free(pres_path);
                    try self.print("        if (({s} & (1ULL << {d})) == 0) {{\n", .{ pres_path, fopt_idx });
                    try self.write("            Py_INCREF(Py_None); _val = Py_None;\n");
                    try self.write("        } else {\n");
                    try self.emitFieldToPy(m.type_ref, m.dimensions, c_path, "_val", "            ");
                    try self.write("        }\n");
                } else {
                    try self.emitFieldToPy(m.type_ref, m.dimensions, c_path, "_val", "        ");
                }
                try self.write("        if (!_val) return -1;\n");
                try self.print("        int _rc = PyObject_SetAttrString(py, \"{s}\", _val);\n", .{py_attr});
                try self.write("        Py_DECREF(_val);\n");
                try self.write("        if (_rc < 0) return -1;\n    }\n");
            }
            try self.write("    return 0;\n}\n\n");

            // cleanup
            try self.print("static void _zidl_py_cleanup_{s}({s} *v) {{\n", .{ cn, cn });
            try self.write("    (void)v;\n");
            for (fields) |f| {
                const m = f.member.*;
                const c_path = try cMemberAccess(self.alloc, f, "v->");
                defer self.alloc.free(c_path);
                if (m.annotations.is_external) {
                    try self.emitCleanupExternal(m.type_ref, m.dimensions, c_path, "    ");
                } else {
                    try self.emitCleanupField(m.type_ref, m.dimensions, c_path, "    ");
                }
            }
            try self.write("}\n\n");
        }
    }

    /// `expr` (the C discriminant) selects `cas`, as C reads the union.
    fn unionCaseCondition(self: *CGen, u: *const ir.Union, cas: ir.UnionCase, expr: []const u8) ![]u8 {
        return interface.cUnionCaseCondition(self.alloc, u, cas, expr) catch |err| switch (err) {
            error.UnsupportedUnionLabel => error.UnsupportedInterfaceType,
            else => err,
        };
    }

    /// A union crosses as C lays it out, `{ _d, _u }`; the Python object's
    /// `_d` and `_value` slots carry the discriminant and the case's value.
    fn emitUnionMarshalers(self: *CGen) !void {
        for (self.unions.items) |u| {
            const cn = try self.cName(u.qualified_name);
            defer self.alloc.free(cn);

            try self.print("static int _zidl_py_to_{s}(PyObject *py, {s} *out) {{\n", .{ cn, cn });
            try self.print("    memset(out, 0, sizeof({s}));\n", .{cn});
            try self.write("    if (!py || py == Py_None) return 0;\n");
            try self.write("    {\n        PyObject *_attr = PyObject_GetAttrString(py, \"_d\");\n        if (!_attr) return -1;\n");
            const d_start = self.out.items.len;
            try self.emitPyToValue(u.discriminant, "_attr", "out->_d", "        ");
            try self.releaseAttrOnFailure(d_start);
            try self.write("        Py_DECREF(_attr);\n    }\n");
            try self.write("    PyObject *_attr = PyObject_GetAttrString(py, \"_value\");\n    if (!_attr) return -1;\n");
            for (u.cases, 0..) |cas, i| {
                const cond = try self.unionCaseCondition(u, cas, "out->_d");
                defer self.alloc.free(cond);
                const fname = cas.name;
                const target = try std.fmt.allocPrint(self.alloc, "out->_u.{s}", .{fname});
                defer self.alloc.free(target);
                try self.print("    {s}if ({s}) {{\n", .{ if (i == 0) "" else "} else ", cond });
                if (cas.annotations.is_external) {
                    try self.emitPyToExternal(cas.type_ref, cas.dimensions, target);
                } else {
                    const start = self.out.items.len;
                    try self.emitPyToField(cas.type_ref, cas.dimensions, "_attr", target, "        ");
                    try self.releaseAttrOnFailure(start);
                }
            }
            if (u.cases.len > 0) try self.write("    }\n");
            try self.write("    Py_DECREF(_attr);\n    return 0;\n}\n\n");

            try self.print("static int _zidl_py_from_{s}(const {s} *in, PyObject *py) {{\n", .{ cn, cn });
            try self.write("    if (!py || py == Py_None) return 0;\n    PyObject *_val = NULL;\n");
            try self.emitValueToPy(u.discriminant, "in->_d", "_val", "    ");
            try self.write("    if (!_val) return -1;\n");
            try self.write("    if (PyObject_SetAttrString(py, \"_d\", _val) < 0) { Py_DECREF(_val); return -1; }\n");
            try self.write("    Py_DECREF(_val);\n    _val = NULL;\n");
            for (u.cases, 0..) |cas, i| {
                const cond = try self.unionCaseCondition(u, cas, "in->_d");
                defer self.alloc.free(cond);
                const fname = cas.name;
                const src = try std.fmt.allocPrint(self.alloc, "in->_u.{s}", .{fname});
                defer self.alloc.free(src);
                try self.print("    {s}if ({s}) {{\n", .{ if (i == 0) "" else "} else ", cond });
                if (cas.annotations.is_external) {
                    try self.emitExternalToPy(cas.type_ref, cas.dimensions, src, "        ");
                } else {
                    try self.emitFieldToPy(cas.type_ref, cas.dimensions, src, "_val", "        ");
                }
            }
            if (u.cases.len > 0) try self.write("    } else {\n        Py_INCREF(Py_None);\n        _val = Py_None;\n    }\n") else try self.write("    Py_INCREF(Py_None);\n    _val = Py_None;\n");
            try self.write("    if (!_val) return -1;\n");
            try self.write("    int _rc = PyObject_SetAttrString(py, \"_value\", _val);\n    Py_DECREF(_val);\n    return _rc < 0 ? -1 : 0;\n}\n\n");

            try self.print("static void _zidl_py_cleanup_{s}({s} *v) {{\n    (void)v;\n", .{ cn, cn });
            for (u.cases) |cas| {
                // An `@external` case always owns its pointee.
                if (!cas.annotations.is_external and !elemNeedsCleanup(cas.type_ref)) continue;
                const cond = try self.unionCaseCondition(u, cas, "v->_d");
                defer self.alloc.free(cond);
                const fname = cas.name;
                const target = try std.fmt.allocPrint(self.alloc, "v->_u.{s}", .{fname});
                defer self.alloc.free(target);
                try self.print("    if ({s}) {{\n", .{cond});
                if (cas.annotations.is_external) {
                    try self.emitCleanupExternal(cas.type_ref, cas.dimensions, target, "        ");
                } else {
                    try self.emitCleanupField(cas.type_ref, cas.dimensions, target, "        ");
                }
                try self.write("    }\n");
            }
            try self.write("}\n\n");
        }
    }

    /// A map typedef's marshalers: `dict` to C's entries and back. Like a
    /// list for a sequence, the `dict` an `out` or `inout` parameter passes
    /// is updated in place.
    fn emitMapTypedefMarshalers(self: *CGen, t: *const ir.Typedef, cn: []const u8) !void {
        try self.print("static int _zidl_py_to_{s}(PyObject *py, {s} *out) {{\n", .{ cn, cn });
        try self.print("    memset(out, 0, sizeof({s}));\n", .{cn});
        try self.write("    if (!py || py == Py_None) return 0;\n");
        try self.emitPyToValue(t.type_ref, "py", "(*out)", "    ");
        try self.write("    return 0;\n}\n\n");

        try self.print("static int _zidl_py_from_{s}(const {s} *in, PyObject *py) {{\n", .{ cn, cn });
        try self.write("    if (!py || py == Py_None || !PyDict_Check(py)) return 0;\n");
        try self.write("    PyObject *_tmp = NULL;\n");
        try self.emitValueToPy(t.type_ref, "(*in)", "_tmp", "    ");
        try self.write("    if (!_tmp) return -1;\n");
        try self.write("    PyDict_Clear(py);\n");
        try self.write("    int _rc = PyDict_Update(py, _tmp);\n");
        try self.write("    Py_DECREF(_tmp);\n    return _rc;\n}\n\n");

        try self.print("static void _zidl_py_cleanup_{s}({s} *v) {{\n", .{ cn, cn });
        try self.emitCleanupField(t.type_ref, &.{}, "(*v)", "    ");
        try self.write("}\n\n");
    }

    fn emitSeqMarshalers(self: *CGen) !void {
        for (self.seq_typedefs.items) |t| {
            const cn = try self.cName(t.qualified_name);
            defer self.alloc.free(cn);
            if (t.type_ref == .map) {
                try self.emitMapTypedefMarshalers(t, cn);
                continue;
            }
            const elem = t.type_ref.sequence.element.*;
            const elem_r = cdr_skip.resolveAlias(elem);
            const c_elem = try self.cTypeName(elem);
            defer self.alloc.free(c_elem);

            // to_C
            try self.print("static int _zidl_py_to_{s}(PyObject *py, {s} *out) {{\n", .{ cn, cn });
            try self.print("    memset(out, 0, sizeof({s}));\n", .{cn});
            try self.write("    if (!py || py == Py_None) return 0;\n");
            if (elem_r == .base and elem_r.base == .octet) {
                try self.write(
                    \\    if (PyBytes_Check(py)) {
                    \\        Py_ssize_t _n = PyBytes_Size(py);
                    \\        if (_n > 0) {
                    \\            out->_buffer = (uint8_t *)_zidl_py_alloc((size_t)_n);
                    \\            if (!out->_buffer) { PyErr_NoMemory(); return -1; }
                    \\            memcpy(out->_buffer, PyBytes_AsString(py), (size_t)_n);
                    \\            out->_length = (uint32_t)_n; out->_maximum = (uint32_t)_n; out->_release = true;
                    \\        }
                    \\        return 0;
                    \\    }
                    \\    if (PyByteArray_Check(py)) {
                    \\        Py_ssize_t _n = PyByteArray_Size(py);
                    \\        if (_n > 0) {
                    \\            out->_buffer = (uint8_t *)_zidl_py_alloc((size_t)_n);
                    \\            if (!out->_buffer) { PyErr_NoMemory(); return -1; }
                    \\            memcpy(out->_buffer, PyByteArray_AsString(py), (size_t)_n);
                    \\            out->_length = (uint32_t)_n; out->_maximum = (uint32_t)_n; out->_release = true;
                    \\        }
                    \\        return 0;
                    \\    }
                    \\    PyErr_SetString(PyExc_TypeError, "expected bytes or bytearray for octet sequence");
                    \\    return -1;
                    \\}
                    \\
                    \\
                );
            } else {
                try self.write("    PyObject *_seq = PySequence_Fast(py, \"expected sequence\");\n");
                try self.write("    if (!_seq) return -1;\n");
                try self.write("    Py_ssize_t _n = PySequence_Size(_seq);\n");
                try self.write("    if (_n > 0) {\n");
                try self.print("        out->_buffer = ({s} *)_zidl_py_alloc((size_t)_n * sizeof({s}));\n", .{ c_elem, c_elem });
                try self.write("        if (!out->_buffer) { Py_DECREF(_seq); PyErr_NoMemory(); return -1; }\n");
                try self.print("        memset(out->_buffer, 0, (size_t)_n * sizeof({s}));\n", .{c_elem});
                try self.write("        out->_maximum = (uint32_t)_n; out->_release = true;\n");
                try self.write("        for (Py_ssize_t _i = 0; _i < _n; _i++) {\n");
                try self.write("            PyObject *_it = PySequence_GetItem(_seq, _i);\n");
                try self.write("            if (!_it) { out->_length = (uint32_t)_i; Py_DECREF(_seq); return -1; }\n");
                // Counted first: cleanup frees what a failed element holds.
                try self.write("            out->_length = (uint32_t)(_i + 1);\n");
                const elem_start = self.out.items.len;
                try self.emitPyToValue(elem, "_it", "out->_buffer[_i]", "            ");
                try self.releaseOnFailure(elem_start, "Py_DECREF(_it); Py_DECREF(_seq);");
                try self.write("            Py_DECREF(_it);\n");
                try self.write("        }\n");
                try self.write("    }\n");
                try self.write("    Py_DECREF(_seq);\n    return 0;\n}\n\n");
            }

            // from_C (mutates existing list/bytearray in place!)
            try self.print("static int _zidl_py_from_{s}(const {s} *in, PyObject *py) {{\n", .{ cn, cn });
            try self.write("    if (!py || py == Py_None) return 0;\n");
            if (elem_r == .base and elem_r.base == .octet) {
                try self.write(
                    \\    if (PyByteArray_Check(py)) {
                    \\        if (PyByteArray_Resize(py, (Py_ssize_t)in->_length) < 0) return -1;
                    \\        if (in->_length > 0 && in->_buffer) memcpy(PyByteArray_AsString(py), in->_buffer, in->_length);
                    \\        return 0;
                    \\    }
                    \\    if (PyList_Check(py)) {
                    \\        PyObject *_b = PyBytes_FromStringAndSize(in->_buffer ? (const char *)in->_buffer : "", (Py_ssize_t)in->_length);
                    \\        if (!_b) return -1;
                    \\        PyObject *_tmp = PyList_New(1);
                    \\        if (!_tmp) { Py_DECREF(_b); return -1; }
                    \\        PyList_SetItem(_tmp, 0, _b);
                    \\        int _rc = PyList_SetSlice(py, 0, PyList_Size(py), _tmp);
                    \\        Py_DECREF(_tmp);
                    \\        return _rc;
                    \\    }
                    \\    return 0;
                    \\}
                    \\
                    \\
                );
            } else {
                try self.write("    PyObject *_tmp = PyList_New((Py_ssize_t)in->_length);\n");
                try self.write("    if (!_tmp) return -1;\n");
                try self.write("    for (uint32_t _i = 0; _i < in->_length; _i++) {\n");
                try self.write("        PyObject *_v = NULL;\n");
                try self.emitValueToPy(elem, "in->_buffer[_i]", "_v", "        ");
                try self.write("        if (!_v) { Py_DECREF(_tmp); return -1; }\n");
                try self.write("        PyList_SetItem(_tmp, (Py_ssize_t)_i, _v);\n");
                try self.write("    }\n");
                try self.write("    int _rc = PyList_Check(py) ? PyList_SetSlice(py, 0, PyList_Size(py), _tmp) : 0;\n");
                try self.write("    Py_DECREF(_tmp);\n    return _rc;\n}\n\n");
            }

            // cleanup
            try self.print("static void _zidl_py_cleanup_{s}({s} *v) {{\n", .{ cn, cn });
            try self.write("    if (v->_buffer && v->_release) {\n");
            if (elemNeedsCleanup(elem)) {
                try self.write("        for (uint32_t _i = 0; _i < v->_length; _i++) {\n");
                try self.emitCleanupField(elem, &.{}, "v->_buffer[_i]", "            ");
                try self.write("        }\n");
            }
            try self.print("        _zidl_py_free(v->_buffer, (size_t)v->_maximum * sizeof({s}));\n", .{c_elem});
            try self.write("    }\n    v->_buffer = NULL; v->_length = 0; v->_maximum = 0; v->_release = false;\n}\n\n");
        }
    }

    fn emitPyToField(self: *CGen, tr: ir.TypeRef, dims: []const u64, py_expr: []const u8, c_target: []const u8, pad: []const u8) anyerror!void {
        if (dims.len > 0) {
            try self.emitPyToArray(tr, dims, py_expr, c_target, pad);
            return;
        }
        try self.emitPyToValue(tr, py_expr, c_target, pad);
    }

    fn emitPyToArray(self: *CGen, tr: ir.TypeRef, dims: []const u64, py_expr: []const u8, c_target: []const u8, pad: []const u8) anyerror!void {
        const lid = self.nextLoopId();
        if (dims.len == 1 and cdr_skip.arrayTypedefOf(tr) == null) {
            const elem_r = cdr_skip.resolveAlias(tr);
            if (elem_r == .base and elem_r.base == .octet) {
                try self.print("{s}if (PyBytes_Check({s})) {{\n", .{ pad, py_expr });
                try self.print("{s}    if (PyBytes_Size({s}) != {d}) {{ PyErr_SetString(PyExc_ValueError, \"octet array length mismatch\"); return -1; }}\n", .{ pad, py_expr, dims[0] });
                try self.print("{s}    memcpy({s}, PyBytes_AsString({s}), {d});\n", .{ pad, c_target, py_expr, dims[0] });
                try self.print("{s}}} else {{\n", .{pad});
                try self.print("{s}    PyObject *_aseq{d} = PySequence_Fast({s}, \"expected octet array\");\n", .{ pad, lid, py_expr });
                try self.print("{s}    if (!_aseq{d}) return -1;\n", .{ pad, lid });
                try self.print("{s}    if (PySequence_Size(_aseq{d}) != {d}) {{ Py_DECREF(_aseq{d}); PyErr_SetString(PyExc_ValueError, \"octet array length mismatch\"); return -1; }}\n", .{ pad, lid, dims[0], lid });
                try self.print("{s}    for (Py_ssize_t _ai{d} = 0; _ai{d} < {d}; _ai{d}++) {{\n", .{ pad, lid, lid, dims[0], lid });
                try self.print("{s}        PyObject *_ael{d} = PySequence_GetItem(_aseq{d}, _ai{d});\n", .{ pad, lid, lid, lid });
                try self.print("{s}        if (!_ael{d}) {{ Py_DECREF(_aseq{d}); return -1; }}\n", .{ pad, lid, lid });
                try self.print("{s}        uint64_t _av{d} = 0;\n", .{ pad, lid });
                try self.print("{s}        if (_zidl_py_to_u64_range(_ael{d}, 255ULL, &_av{d}) < 0) {{ Py_DECREF(_ael{d}); Py_DECREF(_aseq{d}); return -1; }}\n", .{ pad, lid, lid, lid, lid });
                try self.print("{s}        ({s})[_ai{d}] = (uint8_t)_av{d};\n", .{ pad, c_target, lid, lid });
                try self.print("{s}        Py_DECREF(_ael{d});\n", .{ pad, lid });
                try self.print("{s}    }}\n{s}    Py_DECREF(_aseq{d});\n{s}}}\n", .{ pad, pad, lid, pad });
                return;
            }
        }
        try self.print("{s}{{\n{s}    PyObject *_aseq{d} = PySequence_Fast({s}, \"expected array\");\n", .{ pad, pad, lid, py_expr });
        try self.print("{s}    if (!_aseq{d}) return -1;\n", .{ pad, lid });
        try self.print("{s}    Py_ssize_t _an{d} = PySequence_Size(_aseq{d});\n", .{ pad, lid, lid });
        try self.print("{s}    if (_an{d} != {d}) {{ Py_DECREF(_aseq{d}); PyErr_SetString(PyExc_ValueError, \"fixed array length mismatch\"); return -1; }}\n", .{ pad, lid, dims[0], lid });
        try self.print("{s}    for (Py_ssize_t _ai{d} = 0; _ai{d} < {d}; _ai{d}++) {{\n", .{ pad, lid, lid, dims[0], lid });
        try self.print("{s}        PyObject *_ael{d} = PySequence_GetItem(_aseq{d}, _ai{d});\n", .{ pad, lid, lid, lid });
        try self.print("{s}        if (!_ael{d}) {{ Py_DECREF(_aseq{d}); return -1; }}\n", .{ pad, lid, lid });
        const elem_target = try std.fmt.allocPrint(self.alloc, "({s})[_ai{d}]", .{ c_target, lid });
        defer self.alloc.free(elem_target);
        const elem_py = try std.fmt.allocPrint(self.alloc, "_ael{d}", .{lid});
        defer self.alloc.free(elem_py);
        const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
        defer self.alloc.free(sub_pad);
        const elem_start = self.out.items.len;
        if (dims.len > 1) {
            try self.emitPyToArray(tr, dims[1..], elem_py, elem_target, sub_pad);
        } else {
            try self.emitPyToValue(tr, elem_py, elem_target, sub_pad);
        }
        const release = try std.fmt.allocPrint(self.alloc, "Py_DECREF(_ael{d}); Py_DECREF(_aseq{d});", .{ lid, lid });
        defer self.alloc.free(release);
        try self.releaseOnFailure(elem_start, release);
        try self.print("{s}        Py_DECREF(_ael{d});\n", .{ pad, lid });
        try self.print("{s}    }}\n{s}    Py_DECREF(_aseq{d});\n{s}}}\n", .{ pad, pad, lid, pad });
    }

    fn emitPyToBase(self: *CGen, b: ast.BaseTypeSpec, py_expr: []const u8, c_target: []const u8, pad: []const u8, err_stmt: []const u8) !void {
        switch (b) {
            .boolean => try self.print("{s}{{ int _bv = PyObject_IsTrue({s}); if (_bv < 0) {s} {s} = _bv ? true : false; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .int8 => try self.print("{s}{{ int64_t _iv = 0; if (_zidl_py_to_i64_range({s}, -128LL, 127LL, &_iv) < 0) {s} {s} = (int8_t)_iv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .octet, .uint8 => try self.print("{s}{{ uint64_t _uv = 0; if (_zidl_py_to_u64_range({s}, 255ULL, &_uv) < 0) {s} {s} = (uint8_t)_uv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .char => try self.print("{s}if (_zidl_py_to_char({s}, &({s})) < 0) {s}\n", .{ pad, py_expr, c_target, err_stmt }),
            .wchar => try self.print("{s}if (_zidl_py_to_wchar({s}, &({s})) < 0) {s}\n", .{ pad, py_expr, c_target, err_stmt }),
            .short, .int16 => try self.print("{s}{{ int64_t _iv = 0; if (_zidl_py_to_i64_range({s}, -32768LL, 32767LL, &_iv) < 0) {s} {s} = (int16_t)_iv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .unsigned_short, .uint16 => try self.print("{s}{{ uint64_t _uv = 0; if (_zidl_py_to_u64_range({s}, 65535ULL, &_uv) < 0) {s} {s} = (uint16_t)_uv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .long, .int32 => try self.print("{s}{{ int64_t _iv = 0; if (_zidl_py_to_i64_range({s}, -2147483648LL, 2147483647LL, &_iv) < 0) {s} {s} = (int32_t)_iv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .unsigned_long, .uint32 => try self.print("{s}{{ uint64_t _uv = 0; if (_zidl_py_to_u64_range({s}, 4294967295ULL, &_uv) < 0) {s} {s} = (uint32_t)_uv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .long_long, .int64 => try self.print("{s}{{ int64_t _iv = 0; if (_zidl_py_to_i64_range({s}, INT64_MIN, INT64_MAX, &_iv) < 0) {s} {s} = _iv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .unsigned_long_long, .uint64 => try self.print("{s}{{ uint64_t _uv = 0; if (_zidl_py_to_u64_range({s}, UINT64_MAX, &_uv) < 0) {s} {s} = _uv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .float => try self.print("{s}{{ double _fv = PyFloat_AsDouble({s}); if (PyErr_Occurred()) {s} {s} = (float)_fv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .double => try self.print("{s}{{ double _fv = PyFloat_AsDouble({s}); if (PyErr_Occurred()) {s} {s} = _fv; }}\n", .{ pad, py_expr, err_stmt, c_target }),
            .long_double => try self.print("{s}if (_zidl_py_to_f128({s}, &({s})) < 0) {s}\n", .{ pad, py_expr, c_target, err_stmt }),
            else => return error.UnsupportedInterfaceType,
        }
    }

    fn emitPyToValue(self: *CGen, tr: ir.TypeRef, py_expr: []const u8, c_target: []const u8, pad: []const u8) anyerror!void {
        // Check named sequence or map typedef before resolving alias away.
        if (isSeqTypedef(tr)) {
            const cn = try self.cName(tr.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("{s}if (_zidl_py_to_{s}({s}, &({s})) < 0) return -1;\n", .{ pad, cn, py_expr, c_target });
            return;
        }
        const r = cdr_skip.resolveAlias(tr);
        switch (r) {
            .base => |b| try self.emitPyToBase(b, py_expr, c_target, pad, "return -1;"),
            .string => |bound| {
                if (bound) |n| {
                    try self.print("{s}if (_zidl_py_to_string_bounded({s}, {s}, {d}) < 0) return -1;\n", .{ pad, py_expr, c_target, n });
                } else {
                    try self.print("{s}if (_zidl_py_to_string_alloc({s}, &({s})) < 0) return -1;\n", .{ pad, py_expr, c_target });
                }
            },
            .wstring => |bound| {
                if (bound) |n| {
                    try self.print("{s}if (_zidl_py_to_wstring_bounded({s}, {s}, {d}) < 0) return -1;\n", .{ pad, py_expr, c_target, n });
                } else {
                    try self.print("{s}if (_zidl_py_to_wstring_alloc({s}, &({s})) < 0) return -1;\n", .{ pad, py_expr, c_target });
                }
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const cn = try self.cName(e.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{{ int64_t _ev = 0; if (_zidl_py_to_i64_range({s}, -2147483648LL, 2147483647LL, &_ev) < 0) return -1; {s} = ({s})_ev; }}\n", .{ pad, py_expr, c_target, cn });
                },
                .bitmask => |bm| {
                    const cn = try self.cName(bm.qualified_name);
                    defer self.alloc.free(cn);
                    const bits: u7 = @intCast(bm.annotations.bit_bound orelse 32);
                    const max_u: u64 = if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
                    try self.print("{s}{{ uint64_t _bv = 0; if (_zidl_py_to_u64_range({s}, {d}ULL, &_bv) < 0) return -1; {s} = ({s})_bv; }}\n", .{ pad, py_expr, max_u, c_target, cn });
                },
                .struct_, .union_ => {
                    const cn = try self.cName(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(cn);
                    try self.print("{s}if (_zidl_py_to_{s}({s}, &({s})) < 0) return -1;\n", .{ pad, cn, py_expr, c_target });
                },
                .interface => |iface| {
                    const cn = try self.cName(iface.qualified_name);
                    defer self.alloc.free(cn);
                    // Upcast as a bare parameter does (`_as_handle`): a
                    // derived object's own handle is not this interface's.
                    try self.print(
                        "{[p]s}{{ PyObject *_up = NULL;\n" ++
                            "{[p]s}  if ({[py]s} != Py_None && PyObject_HasAttrString({[py]s}, \"_as_handle\")) _up = PyObject_CallMethod({[py]s}, \"_as_handle\", \"s\", \"{[q]s}\");\n" ++
                            "{[p]s}  else {{ _up = {[py]s}; Py_INCREF(_up); }}\n" ++
                            "{[p]s}  if (!_up) return -1;\n" ++
                            "{[p]s}  {[c]s} = ({[cn]s})_zidl_py_handle_ptr(_up, NULL);\n" ++
                            "{[p]s}  Py_DECREF(_up); }}\n",
                        .{ .p = pad, .py = py_expr, .q = iface.qualified_name, .c = c_target, .cn = cn },
                    );
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitPyToArray(t.type_ref, t.dimensions, py_expr, c_target, pad);
                    } else {
                        try self.emitPyToValue(t.type_ref, py_expr, c_target, pad);
                    }
                },
                else => return error.UnsupportedInterfaceType,
            },
            .sequence => |seq| {
                // Inline anonymous sequence inside a struct (e.g. `sequence<QosPolicyCount> policies;` in dcps.idl)
                const lid = self.nextLoopId();
                const elem = seq.element.*;
                const elem_r = cdr_skip.resolveAlias(elem);
                const c_elem = try self.cTypeName(elem);
                defer self.alloc.free(c_elem);
                if (elem_r == .base and elem_r.base == .octet) {
                    try self.print("{s}if (PyBytes_Check({s})) {{\n", .{ pad, py_expr });
                    try self.print("{s}    Py_ssize_t _sn{d} = PyBytes_Size({s});\n", .{ pad, lid, py_expr });
                    try self.print("{s}    if (_sn{d} > 0) {{\n", .{ pad, lid });
                    try self.print("{s}        ({s})._buffer = (uint8_t *)_zidl_py_alloc((size_t)_sn{d});\n", .{ pad, c_target, lid });
                    try self.print("{s}        if (!({s})._buffer) {{ PyErr_NoMemory(); return -1; }}\n", .{ pad, c_target });
                    try self.print("{s}        memcpy(({s})._buffer, PyBytes_AsString({s}), (size_t)_sn{d});\n", .{ pad, c_target, py_expr, lid });
                    try self.print("{s}        ({s})._length = (uint32_t)_sn{d}; ({s})._maximum = (uint32_t)_sn{d}; ({s})._release = true;\n", .{ pad, c_target, lid, c_target, lid, c_target });
                    try self.print("{s}    }}\n{s}}} else {{\n", .{ pad, pad });
                    try self.print("{s}    PyObject *_oseq{d} = PySequence_Fast({s}, \"expected bytes or octet sequence\");\n", .{ pad, lid, py_expr });
                    try self.print("{s}    if (!_oseq{d}) return -1;\n", .{ pad, lid });
                    try self.print("{s}    Py_ssize_t _sn{d} = PySequence_Size(_oseq{d});\n", .{ pad, lid, lid });
                    try self.print("{s}    if (_sn{d} > 0) {{\n", .{ pad, lid });
                    try self.print("{s}        ({s})._buffer = (uint8_t *)_zidl_py_alloc((size_t)_sn{d});\n", .{ pad, c_target, lid });
                    try self.print("{s}        if (!({s})._buffer) {{ Py_DECREF(_oseq{d}); PyErr_NoMemory(); return -1; }}\n", .{ pad, c_target, lid });
                    try self.print("{s}        ({s})._maximum = (uint32_t)_sn{d}; ({s})._release = true;\n", .{ pad, c_target, lid, c_target });
                    try self.print("{s}        for (Py_ssize_t _si{d} = 0; _si{d} < _sn{d}; _si{d}++) {{\n", .{ pad, lid, lid, lid, lid });
                    try self.print("{s}            PyObject *_sel{d} = PySequence_GetItem(_oseq{d}, _si{d});\n", .{ pad, lid, lid, lid });
                    try self.print("{s}            if (!_sel{d}) {{ ({s})._length = (uint32_t)_si{d}; Py_DECREF(_oseq{d}); return -1; }}\n", .{ pad, lid, c_target, lid, lid });
                    try self.print("{s}            uint64_t _ov{d} = 0;\n", .{ pad, lid });
                    try self.print("{s}            if (_zidl_py_to_u64_range(_sel{d}, 255ULL, &_ov{d}) < 0) {{ ({s})._length = (uint32_t)_si{d}; Py_DECREF(_sel{d}); Py_DECREF(_oseq{d}); return -1; }}\n", .{ pad, lid, lid, c_target, lid, lid, lid });
                    try self.print("{s}            ({s})._buffer[_si{d}] = (uint8_t)_ov{d};\n", .{ pad, c_target, lid, lid });
                    try self.print("{s}            Py_DECREF(_sel{d});\n", .{ pad, lid });
                    try self.print("{s}            ({s})._length = (uint32_t)(_si{d} + 1);\n", .{ pad, c_target, lid });
                    try self.print("{s}        }}\n{s}    }}\n{s}    Py_DECREF(_oseq{d});\n{s}}}\n", .{ pad, pad, pad, lid, pad });
                } else {
                    try self.print("{s}{{\n{s}    PyObject *_iseq{d} = PySequence_Fast({s}, \"expected sequence\");\n{s}    if (!_iseq{d}) return -1;\n{s}    Py_ssize_t _in{d} = PySequence_Size(_iseq{d});\n{s}    if (_in{d} > 0) {{\n", .{ pad, pad, lid, py_expr, pad, lid, pad, lid, lid, pad, lid });
                    try self.print("{s}        ({s})._buffer = ({s} *)_zidl_py_alloc((size_t)_in{d} * sizeof({s}));\n", .{ pad, c_target, c_elem, lid, c_elem });
                    try self.print("{s}        if (!({s})._buffer) {{ Py_DECREF(_iseq{d}); PyErr_NoMemory(); return -1; }}\n", .{ pad, c_target, lid });
                    try self.print("{s}        memset(({s})._buffer, 0, (size_t)_in{d} * sizeof({s}));\n", .{ pad, c_target, lid, c_elem });
                    try self.print("{s}        ({s})._maximum = (uint32_t)_in{d}; ({s})._release = true;\n", .{ pad, c_target, lid, c_target });
                    try self.print("{s}        for (Py_ssize_t _ii{d} = 0; _ii{d} < _in{d}; _ii{d}++) {{\n{s}            PyObject *_iel{d} = PySequence_GetItem(_iseq{d}, _ii{d});\n{s}            if (!_iel{d}) {{ ({s})._length = (uint32_t)_ii{d}; Py_DECREF(_iseq{d}); return -1; }}\n", .{ pad, lid, lid, lid, lid, pad, lid, lid, lid, pad, lid, c_target, lid, lid });
                    const elem_tgt = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ii{d}]", .{ c_target, lid });
                    defer self.alloc.free(elem_tgt);
                    const iel_name = try std.fmt.allocPrint(self.alloc, "_iel{d}", .{lid});
                    defer self.alloc.free(iel_name);
                    const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}            ", .{pad});
                    defer self.alloc.free(sub_pad);
                    // Counted first: cleanup frees what a failed element holds.
                    try self.print("{s}            ({s})._length = (uint32_t)(_ii{d} + 1);\n", .{ pad, c_target, lid });
                    const elem_start = self.out.items.len;
                    try self.emitPyToValue(elem, iel_name, elem_tgt, sub_pad);
                    const release = try std.fmt.allocPrint(self.alloc, "Py_DECREF(_iel{d}); Py_DECREF(_iseq{d});", .{ lid, lid });
                    defer self.alloc.free(release);
                    try self.releaseOnFailure(elem_start, release);
                    try self.print("{s}            Py_DECREF(_iel{d});\n{s}        }}\n{s}    }}\n{s}    Py_DECREF(_iseq{d});\n{s}}}\n", .{ pad, lid, pad, pad, pad, lid, pad });
                }
            },
            .map => |m| {
                // The dict's items are borrowed: nothing to release on failure.
                const lid = self.nextLoopId();
                try self.print("{s}{{\n", .{pad});
                try self.print("{s}    PyObject *_md{d} = {s};\n", .{ pad, lid, py_expr });
                try self.print("{s}    if (!PyDict_Check(_md{d})) {{ PyErr_SetString(PyExc_TypeError, \"expected dict\"); return -1; }}\n", .{ pad, lid });
                try self.print("{s}    Py_ssize_t _mn{d} = PyDict_Size(_md{d});\n", .{ pad, lid, lid });
                // Through unsigned types: a 32-bit Py_ssize_t can't hold
                // UINT32_MAX, and a 32-bit size_t can't hold every byte count.
                try self.print(
                    "{[p]s}    if ((uint64_t)_mn{[l]d} > (uint64_t)UINT32_MAX || (size_t)_mn{[l]d} > SIZE_MAX / sizeof(*({[c]s})._buffer)) {{ PyErr_SetString(PyExc_OverflowError, \"map too large\"); return -1; }}\n",
                    .{ .p = pad, .l = lid, .c = c_target },
                );
                try self.print("{s}    if (_mn{d} > 0) {{\n", .{ pad, lid });
                try self.print("{s}        ({s})._buffer = _zidl_py_alloc((size_t)_mn{d} * sizeof(*({s})._buffer));\n", .{ pad, c_target, lid, c_target });
                try self.print("{s}        if (!({s})._buffer) {{ PyErr_NoMemory(); return -1; }}\n", .{ pad, c_target });
                try self.print("{s}        memset(({s})._buffer, 0, (size_t)_mn{d} * sizeof(*({s})._buffer));\n", .{ pad, c_target, lid, c_target });
                try self.print("{s}        ({s})._maximum = (uint32_t)_mn{d}; ({s})._release = true;\n", .{ pad, c_target, lid, c_target });
                try self.print("{s}        Py_ssize_t _mpos{d} = 0; PyObject *_mk{d} = NULL, *_mv{d} = NULL;\n", .{ pad, lid, lid, lid });
                try self.print("{s}        for (uint32_t _mi{d} = 0; _mi{d} < (uint32_t)_mn{d} && PyDict_Next(_md{d}, &_mpos{d}, &_mk{d}, &_mv{d}); _mi{d}++) {{\n", .{ pad, lid, lid, lid, lid, lid, lid, lid, lid });
                // Counted first: cleanup frees what a failed entry holds.
                try self.print("{s}            ({s})._length = _mi{d} + 1;\n", .{ pad, c_target, lid });
                const key_tgt = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_mi{d}].key", .{ c_target, lid });
                defer self.alloc.free(key_tgt);
                const value_tgt = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_mi{d}].value", .{ c_target, lid });
                defer self.alloc.free(value_tgt);
                const key_py = try std.fmt.allocPrint(self.alloc, "_mk{d}", .{lid});
                defer self.alloc.free(key_py);
                const value_py = try std.fmt.allocPrint(self.alloc, "_mv{d}", .{lid});
                defer self.alloc.free(value_py);
                const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}            ", .{pad});
                defer self.alloc.free(sub_pad);
                try self.emitPyToValue(m.key.*, key_py, key_tgt, sub_pad);
                try self.emitPyToValue(m.value.*, value_py, value_tgt, sub_pad);
                try self.print("{s}        }}\n{s}    }}\n{s}}}\n", .{ pad, pad, pad });
            },
            else => return error.UnsupportedInterfaceType,
        }
    }

    fn emitFieldToPy(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, py_out: []const u8, pad: []const u8) anyerror!void {
        if (dims.len > 0) {
            try self.emitArrayToPy(tr, dims, c_expr, py_out, pad);
            return;
        }
        try self.emitValueToPy(tr, c_expr, py_out, pad);
    }

    fn emitArrayToPy(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, py_out: []const u8, pad: []const u8) anyerror!void {
        const lid = self.nextLoopId();
        if (dims.len == 1 and cdr_skip.arrayTypedefOf(tr) == null) {
            const elem_r = cdr_skip.resolveAlias(tr);
            if (elem_r == .base and elem_r.base == .octet) {
                try self.print("{s}{s} = PyBytes_FromStringAndSize((const char *)({s}), {d});\n", .{ pad, py_out, c_expr, dims[0] });
                return;
            }
        }
        try self.print("{s}{s} = PyList_New({d});\n{s}if ({s}) {{\n{s}    for (size_t _ai{d} = 0; _ai{d} < {d}; _ai{d}++) {{\n{s}        PyObject *_ael{d} = NULL;\n", .{ pad, py_out, dims[0], pad, py_out, pad, lid, lid, dims[0], lid, pad, lid });
        const elem_expr = try std.fmt.allocPrint(self.alloc, "({s})[_ai{d}]", .{ c_expr, lid });
        defer self.alloc.free(elem_expr);
        const elem_py = try std.fmt.allocPrint(self.alloc, "_ael{d}", .{lid});
        defer self.alloc.free(elem_py);
        const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
        defer self.alloc.free(sub_pad);
        if (dims.len > 1) {
            try self.emitArrayToPy(tr, dims[1..], elem_expr, elem_py, sub_pad);
        } else {
            try self.emitValueToPy(tr, elem_expr, elem_py, sub_pad);
        }
        try self.print("{s}        if (!_ael{d}) {{ Py_DECREF({s}); {s} = NULL; break; }}\n{s}        PyList_SetItem({s}, (Py_ssize_t)_ai{d}, _ael{d});\n{s}    }}\n{s}}}\n", .{ pad, lid, py_out, py_out, pad, py_out, lid, lid, pad, pad });
    }

    fn emitValueToPy(self: *CGen, tr: ir.TypeRef, c_expr: []const u8, py_out: []const u8, pad: []const u8) anyerror!void {
        if (isSeqTypedef(tr) and tr.named.typedef.type_ref == .map) {
            const cn = try self.cName(tr.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("{s}{s} = PyDict_New();\n{s}if ({s} && _zidl_py_from_{s}(&({s}), {s}) < 0) {{ Py_DECREF({s}); {s} = NULL; }}\n", .{ pad, py_out, pad, py_out, cn, c_expr, py_out, py_out, py_out });
            return;
        }
        if (tr == .named and tr.named == .typedef and tr.named.typedef.type_ref == .sequence and tr.named.typedef.dimensions.len == 0) {
            const elem_r = cdr_skip.resolveAlias(tr.named.typedef.type_ref.sequence.element.*);
            if (elem_r == .base and elem_r.base == .octet) {
                try self.print("{s}{s} = PyBytes_FromStringAndSize(({s})._buffer ? (const char *)({s})._buffer : \"\", (Py_ssize_t)({s})._length);\n", .{ pad, py_out, c_expr, c_expr, c_expr });
                return;
            }
            const cn = try self.cName(tr.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("{s}{s} = PyList_New(0);\n{s}if ({s} && _zidl_py_from_{s}(&({s}), {s}) < 0) {{ Py_DECREF({s}); {s} = NULL; }}\n", .{ pad, py_out, pad, py_out, cn, c_expr, py_out, py_out, py_out });
            return;
        }
        const r = cdr_skip.resolveAlias(tr);
        switch (r) {
            .base => |b| switch (b) {
                .boolean => try self.print("{s}{s} = PyBool_FromLong(({s}) ? 1 : 0);\n", .{ pad, py_out, c_expr }),
                .int8, .short, .int16, .long, .int32, .long_long, .int64 => try self.print("{s}{s} = PyLong_FromLongLong((long long)({s}));\n", .{ pad, py_out, c_expr }),
                .octet, .uint8, .unsigned_short, .uint16, .unsigned_long, .uint32, .unsigned_long_long, .uint64 => try self.print("{s}{s} = PyLong_FromUnsignedLongLong((unsigned long long)({s}));\n", .{ pad, py_out, c_expr }),
                .char => try self.print("{s}{s} = _zidl_py_from_char((char)({s}));\n", .{ pad, py_out, c_expr }),
                .wchar => try self.print("{s}{s} = _zidl_py_from_wchar((uint16_t)({s}));\n", .{ pad, py_out, c_expr }),
                .float, .double => try self.print("{s}{s} = PyFloat_FromDouble((double)({s}));\n", .{ pad, py_out, c_expr }),
                .long_double => try self.print("{s}{s} = _zidl_py_from_f128(&({s}));\n", .{ pad, py_out, c_expr }),
                else => return error.UnsupportedInterfaceType,
            },
            // C holds a bounded string inline, as `char[N + 1]`: never NULL.
            .string => |bound| if (bound != null)
                try self.print("{s}{s} = PyUnicode_FromString({s});\n", .{ pad, py_out, c_expr })
            else
                try self.print("{s}{s} = PyUnicode_FromString(({s}) ? ({s}) : \"\");\n", .{ pad, py_out, c_expr, c_expr }),
            .wstring => try self.print("{s}{s} = _zidl_py_from_wstring({s});\n", .{ pad, py_out, c_expr }),
            .named => |td| switch (td) {
                .enum_ => |e| try self.print("{s}{s} = _zidl_py_wrap_enum(\"{s}\", (long long)({s}));\n", .{ pad, py_out, e.qualified_name, c_expr }),
                .bitmask => |bm| try self.print("{s}{s} = _zidl_py_wrap_enum(\"{s}\", (long long)({s}));\n", .{ pad, py_out, bm.qualified_name, c_expr }),
                .struct_, .union_ => {
                    const qname = ir.typeDeclQualifiedName(td);
                    const cn = try self.cName(qname);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = _zidl_py_new_struct(\"{s}\");\n{s}if ({s} && _zidl_py_from_{s}(&({s}), {s}) < 0) {{ Py_DECREF({s}); {s} = NULL; }}\n", .{ pad, py_out, qname, pad, py_out, cn, c_expr, py_out, py_out, py_out });
                },
                .interface => |iface| {
                    const tag = try self.emitResolveTagExpr(iface, c_expr);
                    defer self.alloc.free(tag);
                    try self.print("{s}{s} = _zidl_py_box_in_callback((void *)({s}), {s});\n", .{ pad, py_out, c_expr, tag });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitArrayToPy(t.type_ref, t.dimensions, c_expr, py_out, pad);
                    } else {
                        try self.emitValueToPy(t.type_ref, c_expr, py_out, pad);
                    }
                },
                else => return error.UnsupportedInterfaceType,
            },
            .sequence => |seq| {
                const lid = self.nextLoopId();
                const elem = seq.element.*;
                const elem_r = cdr_skip.resolveAlias(elem);
                if (elem_r == .base and elem_r.base == .octet) {
                    try self.print("{s}{s} = PyBytes_FromStringAndSize(({s})._buffer ? (const char *)({s})._buffer : \"\", (Py_ssize_t)({s})._length);\n", .{ pad, py_out, c_expr, c_expr, c_expr });
                } else {
                    try self.print("{s}{s} = PyList_New((Py_ssize_t)({s})._length);\n{s}if ({s}) {{\n{s}    for (uint32_t _si{d} = 0; _si{d} < ({s})._length; _si{d}++) {{\n{s}        PyObject *_sel{d} = NULL;\n", .{ pad, py_out, c_expr, pad, py_out, pad, lid, lid, c_expr, lid, pad, lid });
                    const elem_expr = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_si{d}]", .{ c_expr, lid });
                    defer self.alloc.free(elem_expr);
                    const sel_name = try std.fmt.allocPrint(self.alloc, "_sel{d}", .{lid});
                    defer self.alloc.free(sel_name);
                    const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                    defer self.alloc.free(sub_pad);
                    try self.emitValueToPy(elem, elem_expr, sel_name, sub_pad);
                    try self.print("{s}        if (!_sel{d}) {{ Py_DECREF({s}); {s} = NULL; break; }}\n{s}        PyList_SetItem({s}, (Py_ssize_t)_si{d}, _sel{d});\n{s}    }}\n{s}}}\n", .{ pad, lid, py_out, py_out, pad, py_out, lid, lid, pad, pad });
                }
            },
            .map => |m| {
                // A key C repeats keeps its first value.
                const lid = self.nextLoopId();
                try self.print("{s}{s} = PyDict_New();\n", .{ pad, py_out });
                try self.print("{s}if ({s}) {{\n", .{ pad, py_out });
                try self.print("{s}    for (uint32_t _mi{d} = 0; _mi{d} < ({s})._length; _mi{d}++) {{\n", .{ pad, lid, lid, c_expr, lid });
                try self.print("{s}        PyObject *_mk{d} = NULL, *_mv{d} = NULL;\n", .{ pad, lid, lid });
                const key_expr = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_mi{d}].key", .{ c_expr, lid });
                defer self.alloc.free(key_expr);
                const value_expr = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_mi{d}].value", .{ c_expr, lid });
                defer self.alloc.free(value_expr);
                const key_py = try std.fmt.allocPrint(self.alloc, "_mk{d}", .{lid});
                defer self.alloc.free(key_py);
                const value_py = try std.fmt.allocPrint(self.alloc, "_mv{d}", .{lid});
                defer self.alloc.free(value_py);
                const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                defer self.alloc.free(sub_pad);
                try self.emitValueToPy(m.key.*, key_expr, key_py, sub_pad);
                try self.print("{s}        if (!_mk{d}) {{ Py_DECREF({s}); {s} = NULL; break; }}\n", .{ pad, lid, py_out, py_out });
                try self.emitValueToPy(m.value.*, value_expr, value_py, sub_pad);
                try self.print("{s}        int _mc{d} = _mv{d} ? PyDict_Contains({s}, _mk{d}) : -1;\n", .{ pad, lid, lid, py_out, lid });
                try self.print("{s}        if (_mc{d} == 0) _mc{d} = PyDict_SetItem({s}, _mk{d}, _mv{d});\n", .{ pad, lid, lid, py_out, lid, lid });
                try self.print("{s}        Py_DECREF(_mk{d}); Py_XDECREF(_mv{d});\n", .{ pad, lid, lid });
                try self.print("{s}        if (_mc{d} < 0) {{ Py_DECREF({s}); {s} = NULL; break; }}\n", .{ pad, lid, py_out, py_out });
                try self.print("{s}    }}\n{s}}}\n", .{ pad, pad });
            },
            else => return error.UnsupportedInterfaceType,
        }
    }

    fn emitCleanupArray(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, pad: []const u8) anyerror!void {
        if (!elemNeedsCleanup(tr)) return;
        const lid = self.nextLoopId();
        try self.print("{s}for (size_t _ci{d} = 0; _ci{d} < {d}; _ci{d}++) {{\n", .{ pad, lid, lid, dims[0], lid });
        const el = try std.fmt.allocPrint(self.alloc, "({s})[_ci{d}]", .{ c_expr, lid });
        defer self.alloc.free(el);
        const sp = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
        defer self.alloc.free(sp);
        if (dims.len > 1) {
            try self.emitCleanupArray(tr, dims[1..], el, sp);
        } else {
            try self.emitCleanupField(tr, &.{}, el, sp);
        }
        try self.print("{s}}}\n", .{pad});
    }

    fn emitCleanupField(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, pad: []const u8) anyerror!void {
        if (dims.len > 0) {
            try self.emitCleanupArray(tr, dims, c_expr, pad);
            return;
        }
        if (isSeqTypedef(tr)) {
            const cn = try self.cName(tr.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("{s}_zidl_py_cleanup_{s}(&({s}));\n", .{ pad, cn, c_expr });
            return;
        }
        const r = cdr_skip.resolveAlias(tr);
        switch (r) {
            .string => |bound| {
                if (bound == null) {
                    try self.print("{s}if ({s}) {{ _zidl_py_free({s}, strlen({s}) + 1); {s} = NULL; }}\n", .{ pad, c_expr, c_expr, c_expr, c_expr });
                }
            },
            .wstring => |bound| {
                if (bound == null) {
                    try self.print("{s}_zidl_py_free_wstring(&({s}));\n", .{ pad, c_expr });
                }
            },
            .named => |td| switch (td) {
                .struct_, .union_ => {
                    const cn = try self.cName(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(cn);
                    try self.print("{s}_zidl_py_cleanup_{s}(&({s}));\n", .{ pad, cn, c_expr });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitCleanupArray(t.type_ref, t.dimensions, c_expr, pad);
                    }
                },
                else => {},
            },
            .sequence => |seq| {
                const lid = self.nextLoopId();
                const c_elem = try self.cTypeName(seq.element.*);
                defer self.alloc.free(c_elem);
                try self.print("{s}if (({s})._buffer && ({s})._release) {{\n", .{ pad, c_expr, c_expr });
                if (elemNeedsCleanup(seq.element.*)) {
                    try self.print("{s}    for (uint32_t _ci{d} = 0; _ci{d} < ({s})._length; _ci{d}++) {{\n", .{ pad, lid, lid, c_expr, lid });
                    const el = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ci{d}]", .{ c_expr, lid });
                    defer self.alloc.free(el);
                    const sp = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                    defer self.alloc.free(sp);
                    try self.emitCleanupField(seq.element.*, &.{}, el, sp);
                    try self.print("{s}    }}\n", .{pad});
                }
                try self.print("{s}    _zidl_py_free(({s})._buffer, (size_t)({s})._maximum * sizeof({s}));\n", .{ pad, c_expr, c_expr, c_elem });
                try self.print("{s}}}\n{s}({s})._buffer = NULL; ({s})._length = 0; ({s})._maximum = 0; ({s})._release = false;\n", .{ pad, pad, c_expr, c_expr, c_expr, c_expr });
            },
            .map => |m| {
                const lid = self.nextLoopId();
                try self.print("{s}if (({s})._buffer && ({s})._release) {{\n", .{ pad, c_expr, c_expr });
                if (elemNeedsCleanup(m.key.*) or elemNeedsCleanup(m.value.*)) {
                    try self.print("{s}    for (uint32_t _ci{d} = 0; _ci{d} < ({s})._length; _ci{d}++) {{\n", .{ pad, lid, lid, c_expr, lid });
                    const key = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ci{d}].key", .{ c_expr, lid });
                    defer self.alloc.free(key);
                    const value = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ci{d}].value", .{ c_expr, lid });
                    defer self.alloc.free(value);
                    const sp = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                    defer self.alloc.free(sp);
                    try self.emitCleanupField(m.key.*, &.{}, key, sp);
                    try self.emitCleanupField(m.value.*, &.{}, value, sp);
                    try self.print("{s}    }}\n", .{pad});
                }
                try self.print("{s}    _zidl_py_free(({s})._buffer, (size_t)({s})._maximum * sizeof(*({s})._buffer));\n", .{ pad, c_expr, c_expr, c_expr });
                try self.print("{s}}}\n{s}({s})._buffer = NULL; ({s})._length = 0; ({s})._maximum = 0; ({s})._release = false;\n", .{ pad, pad, c_expr, c_expr, c_expr, c_expr });
            },
            else => {},
        }
    }

    fn elemNeedsCleanup(tr: ir.TypeRef) bool {
        if (tr == .named and tr.named == .typedef and (tr.named.typedef.type_ref == .sequence or tr.named.typedef.type_ref == .map)) return true;
        const r = cdr_skip.resolveAlias(tr);
        return switch (r) {
            .string => |b| b == null,
            .wstring => |b| b == null,
            .sequence, .map => true,
            .named => |td| switch (td) {
                .struct_, .union_ => true,
                .typedef => |t| elemNeedsCleanup(t.type_ref),
                else => false,
            },
            else => false,
        };
    }

    // ── Callback trampolines ──────────────────────────────────────────────────

    fn emitCallbackTrampolines(self: *CGen) !void {
        for (self.callbacks.items) |cb| {
            const cb_cn = try self.cName(cb.qualified_name);
            defer self.alloc.free(cb_cn);
            var ops = std.ArrayListUnmanaged(*const ir.Operation).empty;
            defer ops.deinit(self.alloc);
            try collectAllInterfaceOps(self.alloc, cb, &ops);

            for (ops.items) |op| {
                try self.print("static void _zidl_py_cb_{s}_{s}(", .{ cb_cn, op.name });
                for (op.params, 0..) |p, idx| {
                    if (idx > 0) try self.write(", ");
                    const ct = try self.cCallbackParamType(p);
                    defer self.alloc.free(ct);
                    try self.print("{s} p{d}", .{ ct, idx });
                }
                if (op.params.len > 0) try self.write(", ");
                try self.write("void *listener_data) {\n");
                try self.write("    if (!listener_data) return;\n");
                try self.write("    if (!_zidl_py_can_enter()) { _zidl_py_report_listener_failure(2); return; }\n");
                try self.write("    zidl_py_listener_ctx *_ctx = (zidl_py_listener_ctx *)listener_data;\n");
                try self.write("    PyGILState_STATE _gstate = PyGILState_Ensure();\n");
                const py_op = try pyIdent(self.alloc, op.name);
                defer self.alloc.free(py_op);
                try self.print("    PyObject *_fn = PyObject_GetAttrString(_ctx->ref, \"{s}\");\n", .{py_op});
                try self.write("    if (!_fn) {\n");
                if (self.opts.listener_failure_report.len > 0) {
                    try self.write("        PyErr_Clear(); _zidl_py_report_listener_failure(2);\n");
                } else {
                    try self.write("        PyErr_Print();\n");
                }
                try self.write("        PyGILState_Release(_gstate); return;\n    }\n");

                try self.print("    PyObject *_args = PyTuple_New({d});\n", .{op.params.len});
                try self.write("    if (!_args) { Py_DECREF(_fn); PyErr_Clear(); _zidl_py_report_listener_failure(2); PyGILState_Release(_gstate); return; }\n");
                for (op.params, 0..) |p, idx| {
                    try self.write("    {\n        PyObject *_pv = NULL;\n");
                    const by_ptr = (p.mode == .out or p.mode == .inout) or !isCPrimitiveParam(p.type_ref);
                    if (by_ptr) {
                        const pexpr = try std.fmt.allocPrint(self.alloc, "*p{d}", .{idx});
                        defer self.alloc.free(pexpr);
                        try self.print("        if (p{d} != NULL) {{\n", .{idx});
                        try self.emitValueToPy(p.type_ref, pexpr, "_pv", "            ");
                        try self.write("        } else { Py_INCREF(Py_None); _pv = Py_None; }\n");
                    } else {
                        const pexpr = try std.fmt.allocPrint(self.alloc, "p{d}", .{idx});
                        defer self.alloc.free(pexpr);
                        try self.emitValueToPy(p.type_ref, pexpr, "_pv", "        ");
                    }
                    try self.write("        if (!_pv) {\n");
                    if (self.opts.listener_failure_report.len > 0) {
                        try self.write("            PyErr_Clear(); _zidl_py_report_listener_failure(2);\n");
                    } else {
                        try self.write("            PyErr_Print();\n");
                    }
                    try self.write("            Py_DECREF(_args); Py_DECREF(_fn); PyGILState_Release(_gstate); return;\n        }\n");
                    if (isEntityTypeRef(p.type_ref) and !by_ptr) {
                        try self.print("        if (p{d} != NULL && _pv == Py_None) {{ Py_DECREF(_pv); Py_DECREF(_args); Py_DECREF(_fn); PyGILState_Release(_gstate); return; }}\n", .{idx});
                    }
                    try self.print("        PyTuple_SetItem(_args, {d}, _pv);\n    }}\n", .{idx});
                }
                try self.write("    PyObject *_res = PyObject_CallObject(_fn, _args);\n");
                try self.write("    Py_DECREF(_args); Py_DECREF(_fn);\n");
                try self.write("    if (!_res) {\n");
                if (self.opts.listener_failure_report.len > 0) {
                    try self.write("        PyErr_Clear(); _zidl_py_report_listener_failure(1);\n");
                } else {
                    try self.write("        PyErr_Print();\n");
                }
                try self.write("    } else { Py_DECREF(_res); }\n");
                try self.write("    PyGILState_Release(_gstate);\n}\n\n");
            }

            // Helper populating the C callback struct from a Python listener object.
            try self.print("ZIDL_PY_UNUSED static int _zidl_py_fill_cb_{s}(PyObject *py_listener, {s} *out, zidl_py_listener_ctx **ctx_out) {{\n", .{ cb_cn, cb_cn });
            try self.print("    memset(out, 0, sizeof({s}));\n", .{cb_cn});
            try self.write("    *ctx_out = NULL;\n");
            try self.write("    if (!py_listener || py_listener == Py_None) return 0;\n");
            try self.write("    zidl_py_listener_ctx *_ctx = _zidl_py_listener_ctx_new(py_listener);\n");
            try self.write("    if (!_ctx) return -1;\n");
            try self.write("    out->listener_data = _ctx;\n");
            try self.write("    out->release_listener_data = zidl_py_release_listener_data;\n");
            try self.write("    out->retain_listener_data = zidl_py_retain_listener_data;\n");
            try self.write("    out->listener_identity = (void *)py_listener;\n");
            for (ops.items) |op| {
                try self.print("    out->{s} = _zidl_py_cb_{s}_{s};\n", .{ op.name, cb_cn, op.name });
            }
            try self.write("    *ctx_out = _ctx;\n    return 0;\n}\n\n");
        }
    }

    // ── Interface method wrappers ─────────────────────────────────────────────

    fn emitInterfaceWrappers(self: *CGen) !void {
        for (self.interfaces.items) |iface| {
            const cn = try self.cName(iface.qualified_name);
            defer self.alloc.free(cn);

            // Upcast/downcast helpers for direct bases.
            for (iface.bases) |base_td| {
                if (base_td != .interface) continue;
                const base_cn = try self.cName(base_td.interface.qualified_name);
                defer self.alloc.free(base_cn);
                const fn_name = try std.fmt.allocPrint(self.alloc, "{s}_as_{s}", .{ cn, base_cn });
                defer self.alloc.free(fn_name);
                const c_wrap = try std.fmt.allocPrint(self.alloc, "_py_{s}", .{fn_name});
                try self.methods.append(self.alloc, .{
                    .py_name = try self.alloc.dupe(u8, fn_name),
                    .c_fn = c_wrap,
                });
                try self.print("static PyObject *{s}(PyObject *mod, PyObject *args) {{\n", .{c_wrap});
                try self.write("    (void)mod;\n    PyObject *_h = NULL;\n    if (!PyArg_ParseTuple(args, \"O\", &_h)) return NULL;\n");
                try self.print("    {s} _self = ({s})_zidl_py_handle_ptr(_h, NULL);\n", .{ cn, cn });
                try self.write("    if (!_self) Py_RETURN_NONE;\n");
                try self.print("    {s} _res = {s}_as_{s}(_self);\n", .{ base_cn, cn, base_cn });
                try self.write("    return _zidl_py_handle_new((void *)_res);\n}\n\n");
            }

            // @constructor operations
            for (iface.constructors) |*op| {
                try self.emitOpWrapper(iface, cn, op, .constructor);
            }

            // @static operations
            for (iface.statics) |*op| {
                try self.emitOpWrapper(iface, cn, op, .static_op);
            }

            // Own instance operations (inherited ops are inherited in Python!).
            for (iface.operations) |*op| {
                try self.emitOpWrapper(iface, cn, op, .instance);
            }
        }
    }

    const OpKind = enum { instance, constructor, static_op };

    fn emitOpWrapper(self: *CGen, iface: *const ir.Interface, cn: []const u8, op: *const ir.Operation, kind: OpKind) !void {
        _ = iface;
        const py_name = try std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ cn, op.name });
        const c_wrap = try std.fmt.allocPrint(self.alloc, "_py_{s}_{s}", .{ cn, op.name });
        try self.methods.append(self.alloc, .{ .py_name = py_name, .c_fn = c_wrap });

        const has_self = (kind == .instance);
        const total_args = op.params.len + (if (has_self) @as(usize, 1) else 0);

        try self.print("static PyObject *{s}(PyObject *mod, PyObject *args) {{\n", .{c_wrap});
        try self.write("    (void)mod;\n");
        if (total_args == 0) {
            try self.write("    (void)args;\n");
        } else {
            if (has_self) try self.write("    PyObject *_py_self = NULL;\n");
            for (op.params, 0..) |_, idx| {
                try self.print("    PyObject *_py_p{d} = NULL;\n", .{idx});
            }
            var fmt = std.ArrayList(u8).empty;
            defer fmt.deinit(self.alloc);
            for (0..total_args) |_| try fmt.append(self.alloc, 'O');
            try self.print("    if (!PyArg_ParseTuple(args, \"{s}\"", .{fmt.items});
            if (has_self) try self.write(", &_py_self");
            for (op.params, 0..) |_, idx| try self.print(", &_py_p{d}", .{idx});
            try self.write(")) return NULL;\n");
        }

        // Unbox receiver and check retirement.
        if (has_self) {
            try self.write("    int _self_retired = 0;\n");
            try self.print("    {s} _self = ({s})_zidl_py_handle_ptr(_py_self, &_self_retired);\n", .{ cn, cn });
            try self.write("    if (_self_retired || !_self) {\n");
            try self.emitRetiredReturn(op.return_type);
            try self.write("    }\n");
        }

        // Phase A: Declare & zero-initialize all C parameters so a conversion
        // error in any later parameter can safely jump to _zidl_fail and clean up.
        var has_cleanup = false;
        var has_cb_param = false;
        for (op.params, 0..) |p, idx| {
            try self.emitParamDecl(p, idx, &has_cleanup, &has_cb_param);
        }

        // Phase B: Marshal Python arguments into C parameters.
        var has_fail_label = false;
        for (op.params, 0..) |p, idx| {
            try self.emitParamPrep(p, idx, &has_fail_label);
        }

        // Invoke C function with GIL released.
        const ret_is_void = (op.return_type == null);
        if (!ret_is_void) {
            const c_ret = try self.cTypeName(op.return_type.?);
            defer self.alloc.free(c_ret);
            try self.print("    {s} _ret;\n", .{c_ret});
        }
        try self.write("    Py_BEGIN_ALLOW_THREADS\n");
        if (!ret_is_void) {
            try self.print("    _ret = {s}_{s}(", .{ cn, op.name });
        } else {
            try self.print("    {s}_{s}(", .{ cn, op.name });
        }
        var arg_idx: usize = 0;
        if (has_self) {
            try self.write("_self");
            arg_idx += 1;
        }
        for (op.params, 0..) |p, idx| {
            if (arg_idx > 0) try self.write(", ");
            try self.emitParamCallArg(p, idx);
            arg_idx += 1;
        }
        try self.write(");\n");
        try self.write("    Py_END_ALLOW_THREADS\n");

        // If operation carries @success_result(ok) and failed, release any callback ctx we created.
        const success_val = if (op.return_type) |rt| ir.successResult(rt) else null;
        for (op.params, 0..) |p, idx| {
            if (isCallbackTypeRef(p.type_ref)) {
                if (success_val) |ok| {
                    try self.print("    if (_cb_ctx_{d} && (long long)_ret != {d}LL) zidl_py_release_listener_data(_cb_ctx_{d});\n", .{ idx, ok, idx });
                } else if (op.return_type) |rt| {
                    if (isEntityTypeRef(rt)) {
                        try self.print("    if (_cb_ctx_{d} && _ret == NULL) zidl_py_release_listener_data(_cb_ctx_{d});\n", .{ idx, idx });
                    }
                }
            }
        }

        // Write back out / inout parameters before cleanup.
        try self.write("    int _wb_err = 0;\n");
        for (op.params, 0..) |p, idx| {
            if (p.mode == .out or p.mode == .inout) {
                try self.emitParamWriteback(p, idx);
            }
        }

        // Cleanup temporary parameter allocations.
        if (has_cleanup) {
            for (op.params, 0..) |p, idx| {
                try self.emitParamCleanup(p, idx);
            }
        }
        try self.write("    if (_wb_err) return NULL;\n");

        // Marshal return value.
        if (op.return_type) |rt| {
            try self.emitReturnMarshal(rt);
        } else {
            try self.write("    Py_RETURN_NONE;\n");
        }
        if (has_fail_label) {
            try self.write("_zidl_fail:\n");
            if (has_cb_param) {
                for (op.params, 0..) |p, idx| {
                    if (isCallbackTypeRef(p.type_ref)) {
                        try self.print("    if (_cb_ctx_{d}) {{ zidl_py_release_listener_data(_cb_ctx_{d}); _cb_ctx_{d} = NULL; }}\n", .{ idx, idx, idx });
                    }
                }
            }
            if (has_cleanup) {
                for (op.params, 0..) |p, idx| {
                    try self.emitParamCleanup(p, idx);
                }
            }
            try self.write("    return NULL;\n");
        }
        try self.write("}\n\n");
    }

    fn emitRetiredReturn(self: *CGen, ret: ?ir.TypeRef) !void {
        const rt = ret orelse {
            try self.write("        Py_RETURN_NONE;\n");
            return;
        };
        if (ir.retiredResult(rt)) |val| {
            try self.print("        return PyLong_FromLongLong({d}LL);\n", .{val});
            return;
        }
        const r = cdr_skip.resolveAlias(rt);
        switch (r) {
            .base => |b| switch (b) {
                .boolean => try self.write("        Py_RETURN_FALSE;\n"),
                .float, .double, .long_double => try self.write("        return PyFloat_FromDouble(0.0);\n"),
                else => try self.write("        return PyLong_FromLong(0);\n"),
            },
            .string => try self.write("        return PyUnicode_FromString(\"\");\n"),
            else => try self.write("        Py_RETURN_NONE;\n"),
        }
    }

    fn emitParamDecl(self: *CGen, p: ir.Parameter, idx: usize, has_cleanup: *bool, has_cb_param: *bool) !void {
        const is_mut = (p.mode == .out or p.mode == .inout);
        if (isCallbackTypeRef(p.type_ref)) {
            const cb_cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cb_cn);
            has_cb_param.* = true;
            try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d})); zidl_py_listener_ctx *_cb_ctx_{d} = NULL;\n", .{ cb_cn, idx, idx, idx, idx });
            return;
        }
        if (isSeqTypedef(p.type_ref)) {
            const cn = try self.cName(p.type_ref.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            has_cleanup.* = true;
            try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d}));\n", .{ cn, idx, idx, idx });
            return;
        }
        if (isStructTypeRef(p.type_ref)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cn);
            has_cleanup.* = true;
            try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d}));\n", .{ cn, idx, idx, idx });
            try self.print("    int _p{d}_is_none = (_py_p{d} == Py_None);\n", .{ idx, idx });
            return;
        }
        const r = cdr_skip.resolveAlias(p.type_ref);
        switch (r) {
            .string => {
                if (is_mut) {
                    has_cleanup.* = true;
                    try self.print("    char *_c_p{d} = NULL;\n", .{idx});
                } else {
                    try self.print("    const char *_c_p{d} = NULL;\n", .{idx});
                }
            },
            .wstring => {
                has_cleanup.* = true;
                try self.print("    uint16_t *_c_p{d} = NULL;\n", .{idx});
            },
            .named => |td| switch (td) {
                .interface => |iface| {
                    const cn = try self.cName(iface.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("    {s} _c_p{d} = NULL;\n", .{ cn, idx });
                },
                .enum_ => |e| {
                    const cn = try self.cName(e.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("    {s} _c_p{d} = ({s})0;\n", .{ cn, idx, cn });
                },
                .bitmask => |bm| {
                    const cn = try self.cName(bm.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("    {s} _c_p{d} = ({s})0;\n", .{ cn, idx, cn });
                },
                else => return error.UnsupportedInterfaceType,
            },
            .base => {
                const ct = try self.cTypeName(p.type_ref);
                defer self.alloc.free(ct);
                try self.print("    {s} _c_p{d} = 0;\n", .{ ct, idx });
            },
            else => return error.UnsupportedInterfaceType,
        }
    }

    fn emitParamPrep(self: *CGen, p: ir.Parameter, idx: usize, has_fail_label: *bool) !void {
        const is_mut = (p.mode == .out or p.mode == .inout);
        if (isCallbackTypeRef(p.type_ref)) {
            const cb_cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cb_cn);
            has_fail_label.* = true;
            try self.print("    if (_zidl_py_fill_cb_{s}(_py_p{d}, &_c_p{d}, &_cb_ctx_{d}) < 0) goto _zidl_fail;\n", .{ cb_cn, idx, idx, idx });
            return;
        }
        if (isSeqTypedef(p.type_ref)) {
            if (p.mode != .out) {
                const cn = try self.cName(p.type_ref.named.typedef.qualified_name);
                defer self.alloc.free(cn);
                has_fail_label.* = true;
                try self.print("    if (_zidl_py_to_{s}(_py_p{d}, &_c_p{d}) < 0) goto _zidl_fail;\n", .{ cn, idx, idx });
            }
            return;
        }
        if (isStructTypeRef(p.type_ref)) {
            if (p.mode != .out) {
                const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
                defer self.alloc.free(cn);
                has_fail_label.* = true;
                try self.print("    if (!_p{d}_is_none && _zidl_py_to_{s}(_py_p{d}, &_c_p{d}) < 0) goto _zidl_fail;\n", .{ idx, cn, idx, idx });
            }
            return;
        }
        const r = cdr_skip.resolveAlias(p.type_ref);
        switch (r) {
            .string => {
                if (is_mut) {
                    if (p.mode == .inout) {
                        has_fail_label.* = true;
                        try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
                        try self.print("        PyObject *_h0 = PyList_GetItem(_py_p{d}, 0);\n", .{idx});
                        try self.print("        if (_h0 != Py_None) {{ if (_zidl_py_to_string_alloc(_h0, &_c_p{d}) < 0) goto _zidl_fail; }}\n", .{idx});
                        try self.write("    }\n");
                    }
                } else {
                    has_fail_label.* = true;
                    try self.print("    if (_py_p{d} != Py_None) {{ Py_ssize_t _sl{d} = 0; _c_p{d} = PyUnicode_AsUTF8AndSize(_py_p{d}, &_sl{d}); if (!_c_p{d}) goto _zidl_fail; if (_sl{d} > 0 && memchr(_c_p{d}, '\\0', (size_t)_sl{d}) != NULL) {{ PyErr_SetString(PyExc_ValueError, \"string must not contain embedded NUL\"); goto _zidl_fail; }} }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx, idx });
                }
            },
            .wstring => {
                if (is_mut) {
                    if (p.mode == .inout) {
                        has_fail_label.* = true;
                        try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
                        try self.print("        PyObject *_h0 = PyList_GetItem(_py_p{d}, 0);\n", .{idx});
                        try self.print("        if (_h0 != Py_None && _zidl_py_to_wstring_alloc(_h0, &_c_p{d}) < 0) goto _zidl_fail;\n", .{idx});
                        try self.write("    }\n");
                    }
                } else {
                    has_fail_label.* = true;
                    try self.print("    if (_py_p{d} != Py_None && _zidl_py_to_wstring_alloc(_py_p{d}, &_c_p{d}) < 0) goto _zidl_fail;\n", .{ idx, idx, idx });
                }
            },
            .named => |td| switch (td) {
                .interface => |iface| {
                    const cn = try self.cName(iface.qualified_name);
                    defer self.alloc.free(cn);
                    if (is_mut) {
                        if (p.mode == .inout) {
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) _c_p{d} = ({s})_zidl_py_handle_ptr(PyList_GetItem(_py_p{d}, 0), NULL);\n", .{ idx, idx, idx, cn, idx });
                        }
                    } else {
                        try self.print("    _c_p{d} = ({s})_zidl_py_handle_ptr(_py_p{d}, NULL);\n", .{ idx, cn, idx });
                    }
                },
                .enum_ => |e| {
                    const cn = try self.cName(e.qualified_name);
                    defer self.alloc.free(cn);
                    if (is_mut) {
                        if (p.mode == .inout) {
                            has_fail_label.* = true;
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{ int64_t _ev{d} = 0; if (_zidl_py_to_i64_range(PyList_GetItem(_py_p{d}, 0), -2147483648LL, 2147483647LL, &_ev{d}) < 0) goto _zidl_fail; _c_p{d} = ({s})_ev{d}; }}\n", .{ idx, idx, idx, idx, idx, idx, cn, idx });
                        }
                    } else {
                        has_fail_label.* = true;
                        try self.print("    {{ int64_t _ev{d} = 0; if (_zidl_py_to_i64_range(_py_p{d}, -2147483648LL, 2147483647LL, &_ev{d}) < 0) goto _zidl_fail; _c_p{d} = ({s})_ev{d}; }}\n", .{ idx, idx, idx, idx, cn, idx });
                    }
                },
                .bitmask => |bm| {
                    const cn = try self.cName(bm.qualified_name);
                    defer self.alloc.free(cn);
                    const bits: u7 = @intCast(bm.annotations.bit_bound orelse 32);
                    const max_u: u64 = if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
                    if (is_mut) {
                        if (p.mode == .inout) {
                            has_fail_label.* = true;
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{ uint64_t _bv{d} = 0; if (_zidl_py_to_u64_range(PyList_GetItem(_py_p{d}, 0), {d}ULL, &_bv{d}) < 0) goto _zidl_fail; _c_p{d} = ({s})_bv{d}; }}\n", .{ idx, idx, idx, idx, max_u, idx, idx, cn, idx });
                        }
                    } else {
                        has_fail_label.* = true;
                        try self.print("    {{ uint64_t _bv{d} = 0; if (_zidl_py_to_u64_range(_py_p{d}, {d}ULL, &_bv{d}) < 0) goto _zidl_fail; _c_p{d} = ({s})_bv{d}; }}\n", .{ idx, idx, max_u, idx, idx, cn, idx });
                    }
                },
                else => unreachable,
            },
            .base => |b| {
                if (is_mut) {
                    if (p.mode == .inout) {
                        has_fail_label.* = true;
                        try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
                        try self.print("        PyObject *_h0 = PyList_GetItem(_py_p{d}, 0);\n", .{idx});
                        const tgt = try std.fmt.allocPrint(self.alloc, "_c_p{d}", .{idx});
                        defer self.alloc.free(tgt);
                        try self.emitPyToBase(b, "_h0", tgt, "        ", "goto _zidl_fail;");
                        try self.write("    }\n");
                    }
                } else {
                    has_fail_label.* = true;
                    const tgt = try std.fmt.allocPrint(self.alloc, "_c_p{d}", .{idx});
                    defer self.alloc.free(tgt);
                    const pexpr = try std.fmt.allocPrint(self.alloc, "_py_p{d}", .{idx});
                    defer self.alloc.free(pexpr);
                    try self.emitPyToBase(b, pexpr, tgt, "    ", "goto _zidl_fail;");
                }
            },
            else => unreachable,
        }
    }

    fn emitParamCallArg(self: *CGen, p: ir.Parameter, idx: usize) !void {
        if (isCallbackTypeRef(p.type_ref)) {
            try self.print("(_py_p{d} == Py_None ? NULL : &_c_p{d})", .{ idx, idx });
            return;
        }
        if (isSeqTypedef(p.type_ref)) {
            try self.print("(_py_p{d} == Py_None ? NULL : &_c_p{d})", .{ idx, idx });
            return;
        }
        if (isStructTypeRef(p.type_ref)) {
            try self.print("(_p{d}_is_none ? NULL : &_c_p{d})", .{ idx, idx });
            return;
        }
        if (p.mode == .out or p.mode == .inout) {
            try self.print("&_c_p{d}", .{idx});
        } else {
            try self.print("_c_p{d}", .{idx});
        }
    }

    fn emitParamWriteback(self: *CGen, p: ir.Parameter, idx: usize) !void {
        if (isSeqTypedef(p.type_ref)) {
            const cn = try self.cName(p.type_ref.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("    if (!_wb_err && _py_p{d} != Py_None && _zidl_py_from_{s}(&_c_p{d}, _py_p{d}) < 0) _wb_err = 1;\n", .{ idx, cn, idx, idx });
            return;
        }
        if (isStructTypeRef(p.type_ref)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cn);
            try self.print("    if (!_wb_err && !_p{d}_is_none && _zidl_py_from_{s}(&_c_p{d}, _py_p{d}) < 0) _wb_err = 1;\n", .{ idx, cn, idx, idx });
            return;
        }
        const r = cdr_skip.resolveAlias(p.type_ref);
        if (r == .base or r == .string or r == .wstring or (r == .named and (r.named == .enum_ or r.named == .bitmask or r.named == .interface))) {
            try self.print("    if (!_wb_err && PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
            try self.write("        PyObject *_wv = NULL;\n");
            const cexpr = try std.fmt.allocPrint(self.alloc, "_c_p{d}", .{idx});
            defer self.alloc.free(cexpr);
            try self.emitValueToPy(p.type_ref, cexpr, "_wv", "        ");
            try self.print("        if (!_wv || PyList_SetItem(_py_p{d}, 0, _wv) < 0) _wb_err = 1;\n    }}\n", .{idx});
        }
    }

    fn emitParamCleanup(self: *CGen, p: ir.Parameter, idx: usize) !void {
        if (isSeqTypedef(p.type_ref)) {
            const cn = try self.cName(p.type_ref.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("    _zidl_py_cleanup_{s}(&_c_p{d});\n", .{ cn, idx });
        } else if (isStructTypeRef(p.type_ref)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cn);
            try self.print("    _zidl_py_cleanup_{s}(&_c_p{d});\n", .{ cn, idx });
        } else if ((p.mode == .out or p.mode == .inout) and cdr_skip.resolveAlias(p.type_ref) == .string) {
            try self.print("    if (_c_p{d}) {{ _zidl_py_free(_c_p{d}, strlen(_c_p{d}) + 1); _c_p{d} = NULL; }}\n", .{ idx, idx, idx, idx });
        } else if (cdr_skip.resolveAlias(p.type_ref) == .wstring) {
            try self.print("    _zidl_py_free_wstring(&_c_p{d});\n", .{idx});
        }
    }

    fn emitReturnMarshal(self: *CGen, rt: ir.TypeRef) !void {
        if (isCallbackTypeRef(rt)) {
            try self.write(
                \\    PyObject *_lres = NULL;
                \\    if (_ret.listener_data != NULL && _ret.release_listener_data == zidl_py_release_listener_data) {
                \\        _lres = ((zidl_py_listener_ctx *)_ret.listener_data)->ref;
                \\        Py_INCREF(_lres);
                \\    } else {
                \\        Py_INCREF(Py_None);
                \\        _lres = Py_None;
                \\    }
                \\    if (_ret.listener_data != NULL && _ret.retain_listener_data != NULL && _ret.release_listener_data != NULL)
                \\        _ret.release_listener_data(_ret.listener_data);
                \\    return _lres;
                \\
            );
            return;
        }
        const r = cdr_skip.resolveAlias(rt);
        if (r == .named and r.named == .interface) {
            const iface = r.named.interface;
            const tag = try self.emitResolveTagExpr(iface, "_ret");
            defer self.alloc.free(tag);
            try self.write("    if (!_ret) Py_RETURN_NONE;\n");
            try self.write("    PyObject *_h = _zidl_py_handle_new((void *)_ret);\n");
            try self.write("    if (!_h || _h == Py_None) return _h;\n");
            try self.print("    PyObject *_tag = PyUnicode_FromString({s});\n", .{tag});
            try self.write("    if (!_tag) { Py_DECREF(_h); return NULL; }\n");
            try self.write("    PyObject *_pair = PyTuple_New(2);\n");
            try self.write("    if (!_pair) { Py_DECREF(_h); Py_DECREF(_tag); return NULL; }\n");
            try self.write("    PyTuple_SetItem(_pair, 0, _h);\n");
            try self.write("    PyTuple_SetItem(_pair, 1, _tag);\n");
            try self.write("    return _pair;\n");
            return;
        }
        try self.write("    PyObject *_out = NULL;\n");
        try self.emitValueToPy(rt, "_ret", "_out", "    ");
        if (isSeqTypedef(rt)) {
            const cn = try self.cName(rt.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("    _zidl_py_cleanup_{s}(&_ret);\n", .{cn});
        } else if (isStructTypeRef(rt)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(r.named));
            defer self.alloc.free(cn);
            try self.print("    _zidl_py_cleanup_{s}(&_ret);\n", .{cn});
        } else if (r == .map or r == .sequence) {
            // An anonymous collection, or an alias of a collection typedef.
            try self.emitCleanupField(rt, &.{}, "_ret", "    ");
        }
        try self.write("    return _out;\n");
    }

    // ── Module registration & PyInit ──────────────────────────────────────────

    fn emitModuleInit(self: *CGen) !void {
        const mod_name = try defaultCModuleName(self.alloc, self.opts);
        defer self.alloc.free(mod_name);

        try self.write("static PyMethodDef g_module_methods[] = {\n");
        try self.write("#ifndef ZIDL_PY_IMPORT_RUNTIME\n");
        try self.write("    {\"_register_types\", _zidl_py_register_types, METH_VARARGS, NULL},\n");
        try self.write("    {\"_mark_finalizing\", _zidl_py_mark_finalizing, METH_NOARGS, NULL},\n");
        try self.write("#endif\n");
        for (self.methods.items) |m| {
            try self.print("    {{\"{s}\", {s}, METH_VARARGS, NULL}},\n", .{ m.py_name, m.c_fn });
        }
        try self.write("    {NULL, NULL, 0, NULL}\n};\n\n");

        try self.print(
            \\int zidl_py_register_{s}(PyObject *module) {{
            \\    return PyModule_AddFunctions(module, g_module_methods);
            \\}}
            \\
            \\#if !defined(ZIDL_PY_NO_MODULE_INIT) && !defined(ZIDL_PY_IMPORT_RUNTIME)
            \\static struct PyModuleDef g_module_def = {{
            \\    PyModuleDef_HEAD_INIT,
            \\    "{s}",
            \\    NULL,
            \\    -1,
            \\    g_module_methods,
            \\    NULL, NULL, NULL, NULL
            \\}};
            \\
            \\PyMODINIT_FUNC PyInit_{s}(void) {{
            \\    if (!g_handle_mu_inited) {{
            \\        zidl_py_mutex_init(&g_handle_mu);
            \\        g_handle_mu_inited = 1;
            \\        Py_AtExit(_zidl_py_at_exit);
            \\
        , .{ self.opts.input_stem, mod_name, mod_name });
        if (self.opts.handle_retire_hook.len > 0) {
            try self.print(
                \\        if ({s}_observe(_zidl_py_on_retire, NULL) != 0) {{
                \\            PyErr_SetString(PyExc_RuntimeError, "failed to register zidl handle retire observer");
                \\            return NULL;
                \\        }}
                \\
            , .{self.opts.handle_retire_hook});
        }
        try self.write(
            \\    }
            \\    if (!g_handle_type) {
            \\        g_handle_type = PyType_FromSpec(&g_handle_spec);
            \\        if (!g_handle_type) return NULL;
            \\    }
            \\    PyObject *m = PyModule_Create(&g_module_def);
            \\    if (!m) return NULL;
            \\    Py_INCREF(g_handle_type);
            \\    if (PyModule_AddObject(m, "ZidlPyHandle", g_handle_type) < 0) {
            \\        Py_DECREF(g_handle_type);
            \\        Py_DECREF(m);
            \\        return NULL;
            \\    }
            \\    /* Register Python atexit hook to mark finalization before Py_Finalize tears down CPython. */
            \\    {
            \\        PyObject *atexit_mod = PyImport_ImportModule("atexit");
            \\        if (atexit_mod) {
            \\            PyObject *mark_fn = PyObject_GetAttrString(m, "_mark_finalizing");
            \\            if (mark_fn) {
            \\                PyObject *r = PyObject_CallMethod(atexit_mod, "register", "O", mark_fn);
            \\                Py_XDECREF(r);
            \\                Py_DECREF(mark_fn);
            \\            }
            \\            Py_DECREF(atexit_mod);
            \\        }
            \\        PyErr_Clear();
            \\    }
            \\
        );
        if (self.opts.python_init_hook.len > 0) {
            try self.print(
                \\    if ({s}(m) != 0) {{
                \\        Py_DECREF(m);
                \\        return NULL;
                \\    }}
                \\
            , .{self.opts.python_init_hook});
        }
        try self.write(
            \\    return m;
            \\}
            \\#endif
            \\
        );
    }

    // ── C type name helpers ───────────────────────────────────────────────────

    fn cSeqTypeName(self: *CGen, elem: ir.TypeRef) anyerror![]u8 {
        const key = switch (elem) {
            .base => |b| try self.alloc.dupe(u8, switch (b) {
                .boolean => "bool",
                .int8 => "int8_t",
                .octet, .uint8 => "uint8_t",
                .char => "char",
                .wchar => "uint16_t",
                .short, .int16 => "int16_t",
                .unsigned_short, .uint16 => "uint16_t",
                .long, .int32 => "int32_t",
                .unsigned_long, .uint32 => "uint32_t",
                .long_long, .int64 => "int64_t",
                .unsigned_long_long, .uint64 => "uint64_t",
                .float => "float",
                .double => "double",
                .long_double => "long_double",
                else => return error.UnsupportedInterfaceType,
            }),
            .named => |td| try self.cName(ir.typeDeclQualifiedName(td)),
            .sequence => |inner| try self.cSeqTypeName(inner.element.*),
            .string => |b| if (b) |n| try std.fmt.allocPrint(self.alloc, "string{d}", .{n}) else try self.alloc.dupe(u8, "string"),
            .wstring => |b| if (b) |n| try std.fmt.allocPrint(self.alloc, "wstring{d}", .{n}) else try self.alloc.dupe(u8, "wstring"),
            else => return error.UnsupportedInterfaceType,
        };
        defer self.alloc.free(key);
        return std.fmt.allocPrint(self.alloc, "{s}_seq", .{key});
    }

    fn cTypeName(self: *CGen, tr: ir.TypeRef) anyerror![]u8 {
        if (tr == .named and tr.named == .typedef) {
            return self.cName(tr.named.typedef.qualified_name);
        }
        const r = cdr_skip.resolveAlias(tr);
        return switch (r) {
            .base => |b| self.alloc.dupe(u8, switch (b) {
                .boolean => "bool",
                .int8 => "int8_t",
                .octet, .uint8 => "uint8_t",
                .char => "char",
                .wchar => "uint16_t",
                .short, .int16 => "int16_t",
                .unsigned_short, .uint16 => "uint16_t",
                .long, .int32 => "int32_t",
                .unsigned_long, .uint32 => "uint32_t",
                .long_long, .int64 => "int64_t",
                .unsigned_long_long, .uint64 => "uint64_t",
                .float => "float",
                .double => "double",
                .long_double => "ZidlFloat128",
                else => return error.UnsupportedInterfaceType,
            }),
            .string => self.alloc.dupe(u8, "char *"),
            .wstring => self.alloc.dupe(u8, "uint16_t *"),
            .sequence => |seq| self.cSeqTypeName(seq.element.*),
            .map => c_backend.cTypeName(self.alloc, self.opts.type_prefix, r),
            .named => |td| self.cName(ir.typeDeclQualifiedName(td)),
            else => error.UnsupportedInterfaceType,
        };
    }

    fn cCallbackParamType(self: *CGen, p: ir.Parameter) ![]u8 {
        const base = try self.cTypeName(p.type_ref);
        defer self.alloc.free(base);
        return switch (p.mode) {
            .in_ => switch (p.type_ref) {
                .string => self.alloc.dupe(u8, "const char *"),
                .wstring => self.alloc.dupe(u8, "const uint16_t *"),
                else => if (isCPrimitiveParam(p.type_ref))
                    self.alloc.dupe(u8, base)
                else
                    std.fmt.allocPrint(self.alloc, "const {s} *", .{base}),
            },
            .out, .inout => std.fmt.allocPrint(self.alloc, "{s} *", .{base}),
        };
    }
};

fn isCPrimitiveParam(tr: ir.TypeRef) bool {
    return switch (tr) {
        .base, .string, .wstring => true,
        .named => |td| switch (td) {
            .typedef => |t| isCPrimitiveParam(t.type_ref),
            .enum_, .bitmask, .bitset => true,
            .interface => |iface| !ir.isCallbackInterface(iface),
            else => false,
        },
        else => false,
    };
}

// ── Shared helpers ────────────────────────────────────────────────────────────

fn collectAllInterfaceOps(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    out: *std.ArrayListUnmanaged(*const ir.Operation),
) anyerror!void {
    for (iface.bases) |base_td| {
        if (base_td == .interface) {
            try collectAllInterfaceOps(alloc, base_td.interface, out);
        }
    }
    for (iface.operations) |*op| {
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, op.name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(alloc, op);
    }
}

/// A struct or union: both cross by pointer to their C layout, with
/// `_zidl_py_to_`, `_from_` and `_cleanup_` marshalers.
fn isStructTypeRef(tr: ir.TypeRef) bool {
    const r = cdr_skip.resolveAlias(tr);
    return r == .named and (r.named == .struct_ or r.named == .union_);
}

/// A sequence or map typedef: both cross with `_zidl_py_to_`, `_from_` and
/// `_cleanup_` marshalers of their own.
fn isSeqTypedef(tr: ir.TypeRef) bool {
    return tr == .named and tr.named == .typedef and isCollectionTypedefDecl(tr.named.typedef);
}

fn isCollectionTypedefDecl(t: *const ir.Typedef) bool {
    return (t.type_ref == .sequence or t.type_ref == .map) and t.dimensions.len == 0;
}

fn isCallbackTypeRef(tr: ir.TypeRef) bool {
    const r = cdr_skip.resolveAlias(tr);
    return r == .named and r.named == .interface and ir.isCallbackInterface(r.named.interface);
}

fn isEntityTypeRef(tr: ir.TypeRef) bool {
    const r = cdr_skip.resolveAlias(tr);
    return r == .named and r.named == .interface and !ir.isCallbackInterface(r.named.interface);
}

fn cMemberAccess(alloc: std.mem.Allocator, field: canonical.Field, prefix: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prefix);
    for (0..field.base_depth) |_| try out.appendSlice(alloc, "_base.");
    try out.appendSlice(alloc, field.member.name);
    return out.toOwnedSlice(alloc);
}

/// The member's bit in its own struct's `_present`, as the C header
/// numbers it: each struct in a base chain counts only its own optionals.
fn optionalBit(field: canonical.Field) usize {
    var bit: usize = 0;
    for (field.owner.members[0..field.index]) |m| {
        // As in C: an `@optional @external` member is absent as NULL.
        if (m.annotations.is_optional and !m.annotations.is_external) bit += 1;
    }
    return bit;
}

fn cPresentAccess(alloc: std.mem.Allocator, field: canonical.Field, prefix: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prefix);
    for (0..field.base_depth) |_| try out.appendSlice(alloc, "_base.");
    try out.appendSlice(alloc, "_present");
    return out.toOwnedSlice(alloc);
}

const py_kw_list = [_][]const u8{
    "False",  "None",   "True",    "and",      "as",       "assert", "async",
    "await",  "break",  "class",   "continue", "def",      "del",    "elif",
    "else",   "except", "finally", "for",      "from",     "global", "if",
    "import", "in",     "is",      "lambda",   "nonlocal", "not",    "or",
    "pass",   "raise",  "return",  "try",      "while",    "with",   "yield",
};

fn pyIdent(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    for (py_kw_list) |kw| {
        if (std.mem.eql(u8, name, kw)) {
            return std.fmt.allocPrint(alloc, "{s}_", .{name});
        }
    }
    return alloc.dupe(u8, name);
}

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

fn genCExt(alloc: std.mem.Allocator, src: []const u8, opts: interface.Options) ![]u8 {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(src, ast_arena.allocator());
    const ast_spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try generateCSource(alloc, &ir_spec, opts, &out);
    return out.toOwnedSlice(alloc);
}

test "python_capi: comprehensive C-ABI marshaling, imported types, and cdr allocator" {
    const dep_src =
        \\module Dep {
        \\    struct BaseInfo {
        \\        string<16> tag;
        \\        wstring<8> wtag;
        \\        @optional long opt_base;
        \\    };
        \\    typedef sequence<octet> Bytes;
        \\    typedef sequence<BaseInfo> BaseInfoSeq;
        \\    @callback interface DepListener {
        \\        void on_info(in BaseInfo info, in Bytes raw);
        \\    };
        \\};
    ;
    const main_src =
        \\module Api {
        \\    const long RC_OK = 0;
        \\    @success_result(RC_OK) typedef long ReturnCode_t;
        \\    enum Kind { K0, K1 };
        \\    @bit_bound(64) bitmask Mask64 { M0, M1 };
        \\    typedef long Grid2x2[2][2];
        \\    typedef sequence<string> StrSeq;
        \\    typedef sequence<Kind> KindSeq;
        \\
        \\    struct ChildInfo : Dep::BaseInfo {
        \\        boolean b;
        \\        int8 i8;
        \\        octet u8;
        \\        short s16;
        \\        unsigned short u16;
        \\        long s32;
        \\        unsigned long u32;
        \\        long long s64;
        \\        unsigned long long u64;
        \\        float f32;
        \\        double f64;
        \\        char ch;
        \\        wchar wch;
        \\        string str;
        \\        wstring wstr;
        \\        Kind k;
        \\        Mask64 m64;
        \\        Grid2x2 grid;
        \\        octet buf4[4];
        \\        sequence<octet> inline_bytes;
        \\        sequence<long> inline_longs;
        \\        @optional string opt_note;
        \\    };
        \\
        \\    @callback interface MyListener {
        \\        void on_event(in long code, in ChildInfo info, in sequence<octet> data, inout long count);
        \\    };
        \\
        \\    interface Item {
        \\        long get_id();
        \\    };
        \\
        \\    typedef sequence<Item> ItemSeq;
        \\
        \\    @standalone interface Service {
        \\        @constructor Service open(in string name);
        \\        @destructor ReturnCode_t close();
        \\        @finalizer void release();
        \\        void all_in(in boolean b, in int8 i8, in octet u8, in short s16, in unsigned short u16,
        \\                    in long s32, in unsigned long u32, in long long s64, in unsigned long long u64,
        \\                    in float f32, in double f64, in char c, in wchar wc,
        \\                    in string s, in wstring ws, in Kind k, in Mask64 m, in ChildInfo ci,
        \\                    in Dep::Bytes bytes, in StrSeq strs, in KindSeq kinds, in ItemSeq items);
        \\        void all_inout(inout boolean b, inout int8 i8, inout octet u8, inout short s16,
        \\                       inout unsigned short u16, inout long s32, inout unsigned long u32,
        \\                       inout long long s64, inout unsigned long long u64, inout float f32,
        \\                       inout double f64, inout char c, inout wchar wc, inout string s,
        \\                       inout wstring ws, inout Kind k, inout Mask64 m, inout ChildInfo ci,
        \\                       inout Dep::Bytes bytes, inout StrSeq strs, inout Item item);
        \\        void set_listeners(in MyListener a, in Dep::DepListener b);
        \\        string ret_str();
        \\        wstring ret_wstr();
        \\        boolean ret_bool();
        \\        float ret_f32();
        \\        double ret_f64();
        \\        char ret_char();
        \\        wchar ret_wchar();
        \\        unsigned long long ret_u64();
        \\        Kind ret_enum();
        \\        Mask64 ret_mask();
        \\        ChildInfo ret_struct();
        \\    };
        \\};
    ;
    const alloc = testing.allocator;
    var base_arena = std.heap.ArenaAllocator.init(alloc);
    defer base_arena.deinit();
    var p_dep = parser_mod.Parser.init(dep_src, base_arena.allocator());
    const dep_spec = try p_dep.parseSpecification();
    var dep_az = try semantic_mod.Analyzer.init(alloc);
    defer dep_az.deinit();
    try dep_az.analyze(&dep_spec);

    var main_arena = std.heap.ArenaAllocator.init(alloc);
    defer main_arena.deinit();
    var p_main = parser_mod.Parser.init(main_src, main_arena.allocator());
    const main_spec = try p_main.parseSpecification();
    var main_az = try semantic_mod.Analyzer.init(alloc);
    defer main_az.deinit();
    try main_az.preloadScope(dep_az.global_scope);
    try main_az.analyze(&main_spec);

    var ir_spec = try ir.buildWithImportedUnits(
        alloc,
        &main_spec,
        main_az.global_scope,
        &.{"Dep"},
        &.{.{ .ast_spec = &dep_spec, .scope = dep_az.global_scope }},
        &.{"dep"},
        false,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateCSource(alloc, &ir_spec, .{
        .input_stem = "api",
        .generate_interfaces = true,
        .python_c_api_cdr_allocator = true,
        .python_init_hook = "api_init_hook",
        .handle_retire_hook = "api_retire",
        .handle_retire_query = "api_is_retired",
    }, &out);

    try testing.expect(std.mem.indexOf(u8, out.items, "#include \"dep.h\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "zidl_cdr_alloc") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "_zidl_py_to_Api_ChildInfo") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "_zidl_py_to_Dep_Bytes") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "_zidl_py_cb_Api_MyListener_on_event") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "api_init_hook") != null);
}

test "python_capi: unions cross through their _d and _value slots" {
    // test/integration/c_abi_mirrors round-trips these through a Zig provider.
    const code = try genCExt(testing.allocator,
        \\module M {
        \\    enum K { KA, KB };
        \\    union U switch (K) { case KA: long a; case KB: long double q; };
        \\    struct S { U u; sequence<U> us; };
        \\    interface I { U f(in U val, inout S io); };
        \\};
    , .{ .input_stem = "u", .generate_interfaces = true });
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "static int _zidl_py_to_M_U(PyObject *py, M_U *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, code, "PyObject_GetAttrString(py, \"_value\")") != null);
    try testing.expect(std.mem.indexOf(u8, code, "if ((out->_d) == 0) {") != null);
    try testing.expect(std.mem.indexOf(u8, code, "} else if ((out->_d) == 1) {") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_zidl_py_to_f128(_attr, &(out->_u.q))") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_zidl_py_new_struct(\"M::U\")") != null);
}

test "python_capi: an anonymous map result is freed once converted; dict sizes check unsigned" {
    const code = try genCExt(testing.allocator,
        \\module M {
        \\    struct S { map<string, long> m; };
        \\    interface I { map<string, long> get(); void put(in S s1); };
        \\};
    , .{ .input_stem = "am", .generate_interfaces = true });
    defer testing.allocator.free(code);
    const get = std.mem.indexOf(u8, code, "static PyObject *_py_M_I_get(") orelse return error.TestExpectedEqual;
    const body = code[get..][0 .. std.mem.indexOf(u8, code[get..], "\n}\n") orelse return error.TestExpectedEqual];
    // The C result's keys and buffer go once the dict holds copies.
    try testing.expect(std.mem.indexOf(u8, body, "_zidl_py_free((_ret)._buffer") != null);
    // A 32-bit Py_ssize_t can't hold UINT32_MAX.
    try testing.expect(std.mem.indexOf(u8, code, "if ((uint64_t)_mn") != null);
    try testing.expect(std.mem.indexOf(u8, code, "(Py_ssize_t)UINT32_MAX") == null);
}

test "python_capi: an entity inside a value is upcast as a bare parameter is" {
    // test/integration/c_abi_interfaces round-trips these through a Zig provider.
    const code = try genCExt(testing.allocator,
        \\module M {
        \\    interface J { long id(); };
        \\    interface K : J { long kk(); };
        \\    struct S { J one; sequence<J> many; };
        \\    interface I { void f(in S s1); };
        \\};
    , .{ .input_stem = "ents", .generate_interfaces = true });
    defer testing.allocator.free(code);
    // A K object holds K's handle; J's is what its `_as_handle` gives.
    try testing.expect(std.mem.indexOf(u8, code, "_up = PyObject_CallMethod(_attr, \"_as_handle\", \"s\", \"M::J\");") != null);
    try testing.expect(std.mem.indexOf(u8, code, "out->one = (M_J)_zidl_py_handle_ptr(_up, NULL);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "out->one = (M_J)_zidl_py_handle_ptr(_attr, NULL);") == null);
}

test "python_capi: an @external member or case points at its C value, NULL when absent" {
    // test/integration/c_abi_mirrors round-trips these through a Zig provider.
    const code = try genCExt(testing.allocator,
        \\module M {
        \\    struct Tgt { long n; string s; };
        \\    struct H { @external Tgt held; @optional @external string os; @optional long n; };
        \\    union U switch (long) { case 1: @external Tgt et; case 2: long v; };
        \\    interface I { H f(in H hv, in U uv); };
        \\};
    , .{ .input_stem = "x", .generate_interfaces = true });
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "out->held = _zidl_py_alloc(sizeof *out->held);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "if (!out->held) { PyErr_NoMemory(); { Py_DECREF(_attr); return -1; } }") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_zidl_py_to_M_Tgt(_attr, &((*out->held)))") != null);
    try testing.expect(std.mem.indexOf(u8, code, "if (in->os == NULL) {") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_zidl_py_free(v->os, sizeof *v->os);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "out->_u.et = _zidl_py_alloc(sizeof *out->_u.et);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "_zidl_py_free(v->_u.et, sizeof *v->_u.et);") != null);
    // Only the plain @optional member takes a present bit.
    try testing.expect(std.mem.indexOf(u8, code, "out->_present |= (1ULL << 0);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "(1ULL << 1)") == null);
}

test "python_capi: a derived struct numbers its own optionals from bit 0" {
    const code = try genCExt(testing.allocator,
        \\module M {
        \\    struct B { @optional long a; };
        \\    struct D : B { @optional long b; };
        \\    interface I { void f(in D d); };
        \\};
    , .{ .input_stem = "d", .generate_interfaces = true });
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "out->_base._present |= (1ULL << 0);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "out->_present |= (1ULL << 0);") != null);
    try testing.expect(std.mem.indexOf(u8, code, "(1ULL << 1)") == null);
}

test "python_capi: a long double on its own names what fails" {
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "module M { interface I { void f(in long double x); }; };", .message = "Python: M::I::f.x: the C ABI does not pass a long double on its own yet" },
        .{ .source = "module M { interface I { long double f(); }; };", .message = "Python: M::I::f.result: the C ABI does not pass a long double on its own yet" },
        .{ .source = "module M { interface I { attribute long double x; }; };", .message = "Python: M::I.x: the C ABI does not pass a long double on its own yet" },
        // Statics and callbacks are refused as ordinary operations are.
        .{ .source = "module M { interface I { @static void f(in long double x); }; };", .message = "Python: M::I::f.x: the C ABI does not pass a long double on its own yet" },
        .{ .source = "module M { @callback interface L { void on_v(in long double x); }; interface I { void set_l(in L cb); }; };", .message = "Python: M::L::on_v.x: the C ABI does not pass a long double on its own yet" },
    };
    for (cases) |case| {
        var diag: std.Io.Writer.Allocating = .init(testing.allocator);
        defer diag.deinit();
        try testing.expectError(error.UnsupportedInterfaceType, genCExt(testing.allocator, case.source, .{
            .input_stem = "bad",
            .generate_interfaces = true,
            .diagnostic = &diag.writer,
        }));
        testing.expect(std.mem.indexOf(u8, diag.written(), case.message) != null) catch |err| {
            std.debug.print("diagnostic: {s}\n", .{diag.written()});
            return err;
        };
    }
}

test "python_capi: a callback's sequence of long double gets the binary128 helpers" {
    const out = try genCExt(testing.allocator,
        \\module M {
        \\    @callback interface L { void on_values(in sequence<long double> xs); };
        \\    interface I { void set_l(in L cb); };
        \\};
    , .{ .input_stem = "cb", .generate_interfaces = true });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "static PyObject *_zidl_py_from_f128(") != null);
}

test "python_capi: unsupported C-ABI field and parameter types fail explicitly" {
    const fixed_struct =
        \\module Bad {
        \\    struct HasFixed { fixed<5, 2> price; };
        \\    interface Svc { void send(in HasFixed x); };
        \\};
    ;
    try testing.expectError(error.UnsupportedInterfaceType, genCExt(testing.allocator, fixed_struct, .{
        .input_stem = "bad",
        .generate_interfaces = true,
    }));

    // A map member converts from a dict (test/integration/c_abi_maps).
    const map_struct =
        \\module OkMap {
        \\    struct HasMap { map<long, long> m; };
        \\    interface Svc { void send(in HasMap x); };
        \\};
    ;
    const map_code = try genCExt(testing.allocator, map_struct, .{
        .input_stem = "ok_map",
        .generate_interfaces = true,
    });
    defer testing.allocator.free(map_code);
    try testing.expect(std.mem.indexOf(u8, map_code, "PyDict_Next(") != null);

    const any_struct =
        \\module BadAny {
        \\    struct HasAny { any v; };
        \\    interface Svc { void send(in HasAny x); };
        \\};
    ;
    try testing.expectError(error.UnsupportedInterfaceType, genCExt(testing.allocator, any_struct, .{
        .input_stem = "bad_any",
        .generate_interfaces = true,
    }));
}
