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
    seq_typedefs: std.ArrayListUnmanaged(*const ir.Typedef) = .empty,
    interfaces: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    callbacks: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    families: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Interface)) = .empty,
    methods: std.ArrayListUnmanaged(MethodEntry) = .empty,
    seen_structs: std.StringHashMapUnmanaged(void) = .empty,
    seen_seqs: std.StringHashMapUnmanaged(void) = .empty,
    seen_callbacks: std.StringHashMapUnmanaged(void) = .empty,

    const MethodEntry = struct {
        py_name: []u8,
        c_fn: []u8,
    };

    fn deinit(self: *CGen) void {
        self.structs.deinit(self.alloc);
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
                    if (t.type_ref == .sequence and t.dimensions.len == 0) {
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
                    if (t.type_ref == .sequence and t.dimensions.len == 0) {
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

    fn addSeqTypedef(self: *CGen, t: *const ir.Typedef) anyerror!void {
        const gop = try self.seen_seqs.getOrPut(self.alloc, t.qualified_name);
        if (gop.found_existing) return;
        try self.collectTypeRefDeps(t.type_ref.sequence.element.*);
        try self.seq_typedefs.append(self.alloc, t);
    }

    fn collectTypeRefDeps(self: *CGen, tr: ir.TypeRef) anyerror!void {
        switch (tr) {
            .named => |td| switch (td) {
                .struct_ => |s| try self.addStruct(s),
                .typedef => |t| {
                    if (t.type_ref == .sequence and t.dimensions.len == 0) {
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
            for (ops.items) |op| {
                if (op.return_type) |rt| try self.collectTypeRefDeps(rt);
                for (op.params) |p| try self.collectTypeRefDeps(p.type_ref);
            }
            for (iface.constructors) |*op| {
                for (op.params) |p| try self.collectTypeRefDeps(p.type_ref);
            }
            for (iface.statics) |*op| {
                if (op.return_type) |rt| try self.collectTypeRefDeps(rt);
                for (op.params) |p| try self.collectTypeRefDeps(p.type_ref);
            }
        }
        var cb_i: usize = 0;
        while (cb_i < self.callbacks.items.len) : (cb_i += 1) {
            const cb = self.callbacks.items[cb_i];
            var ops = std.ArrayListUnmanaged(*const ir.Operation).empty;
            defer ops.deinit(self.alloc);
            try collectAllInterfaceOps(self.alloc, cb, &ops);
            for (ops.items) |op| {
                for (op.params) |p| try self.collectTypeRefDeps(p.type_ref);
            }
        }

        try self.emitPreamble();
        try self.emitRuntimeCore();
        try self.emitStructForwardDecls();
        try self.emitSeqForwardDecls();
        try self.emitFamilyResolvers();
        try self.emitStructMarshalers();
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
        for (self.spec.imports) |imp| {
            const stem = try interface.includeStemForImport(self.alloc, imp);
            defer self.alloc.free(stem);
            try self.print("#include \"{s}.h\"\n", .{stem});
        }
        if (self.opts.python_c_api_cdr_allocator) {
            try self.write("#include \"zidl_allocator.h\"\n");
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
            \\    int r = zidl_py_atomic_load(&h->retired) || h->ptr == NULL;
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("    if (!r && {s}(h->ptr)) r = 1;\n", .{self.opts.handle_retire_query});
        }
        try self.write(
            \\    return PyBool_FromLong(r);
            \\}
            \\
            \\static PyObject *_zidl_py_handle_raw_ptr(PyObject *self_obj, PyObject *args) {
            \\    (void)args;
            \\    ZidlPyHandle *h = (ZidlPyHandle *)self_obj;
            \\    if (zidl_py_atomic_load(&h->retired) || h->ptr == NULL) return PyLong_FromUnsignedLongLong(0);
            \\    return PyLong_FromUnsignedLongLong((unsigned long long)(uintptr_t)h->ptr);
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
            \\    if (zidl_py_atomic_load(&h->retired) || h->ptr == NULL) {
            \\        if (is_retired_out) *is_retired_out = 1;
            \\        return NULL;
            \\    }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print("    if ({s}(h->ptr)) {{ if (is_retired_out) *is_retired_out = 1; return NULL; }}\n", .{self.opts.handle_retire_query});
        }
        try self.write(
            \\    return h->ptr;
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
        try self.write("}\n#endif /* ZIDL_PY_IMPORT_RUNTIME */\n\n");
    }

    fn emitStructForwardDecls(self: *CGen) !void {
        for (self.structs.items) |s| {
            const cn = try self.cName(s.qualified_name);
            defer self.alloc.free(cn);
            try self.print("ZIDL_PY_UNUSED static int _zidl_py_to_{s}(PyObject *py, {s} *out);\n", .{ cn, cn });
            try self.print("ZIDL_PY_UNUSED static int _zidl_py_from_{s}(const {s} *in, PyObject *py);\n", .{ cn, cn });
            try self.print("ZIDL_PY_UNUSED static void _zidl_py_cleanup_{s}({s} *v);\n", .{ cn, cn });
        }
        try self.write("\n");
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
            var opt_idx: usize = 0;
            for (fields) |f| {
                const m = f.member.*;
                const c_path = try cMemberAccess(self.alloc, f, "out->");
                defer self.alloc.free(c_path);
                const py_attr = try pyIdent(self.alloc, m.name);
                defer self.alloc.free(py_attr);
                try self.print("    {{\n        PyObject *_attr = PyObject_GetAttrString(py, \"{s}\");\n", .{py_attr});
                try self.write("        if (!_attr) return -1;\n");
                if (m.annotations.is_optional) {
                    const pres_path = try cPresentAccess(self.alloc, f, "out->");
                    defer self.alloc.free(pres_path);
                    try self.write("        if (_attr != Py_None) {\n");
                    try self.print("            {s} |= (1ULL << {d});\n", .{ pres_path, opt_idx });
                    try self.emitPyToField(m.type_ref, m.dimensions, "_attr", c_path, "            ");
                    try self.write("        }\n");
                    opt_idx += 1;
                } else {
                    try self.emitPyToField(m.type_ref, m.dimensions, "_attr", c_path, "        ");
                }
                try self.write("        Py_DECREF(_attr);\n    }\n");
            }
            try self.write("    return 0;\n}\n\n");

            // from_C
            try self.print("static int _zidl_py_from_{s}(const {s} *in, PyObject *py) {{\n", .{ cn, cn });
            try self.write("    (void)in; (void)py;\n");
            try self.write("    if (!py || py == Py_None) return 0;\n");
            var fopt_idx: usize = 0;
            for (fields) |f| {
                const m = f.member.*;
                const c_path = try cMemberAccess(self.alloc, f, "in->");
                defer self.alloc.free(c_path);
                const py_attr = try pyIdent(self.alloc, m.name);
                defer self.alloc.free(py_attr);
                try self.write("    {\n        PyObject *_val = NULL;\n");
                if (m.annotations.is_optional) {
                    const pres_path = try cPresentAccess(self.alloc, f, "in->");
                    defer self.alloc.free(pres_path);
                    try self.print("        if (({s} & (1ULL << {d})) == 0) {{\n", .{ pres_path, fopt_idx });
                    try self.write("            Py_INCREF(Py_None); _val = Py_None;\n");
                    try self.write("        } else {\n");
                    try self.emitFieldToPy(m.type_ref, m.dimensions, c_path, "_val", "            ");
                    try self.write("        }\n");
                    fopt_idx += 1;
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
                try self.emitCleanupField(m.type_ref, m.dimensions, c_path, "    ");
            }
            try self.write("}\n\n");
        }
    }

    fn emitSeqMarshalers(self: *CGen) !void {
        for (self.seq_typedefs.items) |t| {
            const cn = try self.cName(t.qualified_name);
            defer self.alloc.free(cn);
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
                try self.emitPyToValue(elem, "_it", "out->_buffer[_i]", "            ");
                try self.write("            Py_DECREF(_it);\n");
                try self.write("            out->_length = (uint32_t)(_i + 1);\n");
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
        if (dims.len == 1 and cdr_skip.arrayTypedefOf(tr) == null) {
            const elem_r = cdr_skip.resolveAlias(tr);
            if (elem_r == .base and elem_r.base == .octet) {
                try self.print("{s}if (PyBytes_Check({s}) && PyBytes_Size({s}) == {d}) memcpy({s}, PyBytes_AsString({s}), {d});\n", .{ pad, py_expr, py_expr, dims[0], c_target, py_expr, dims[0] });
                return;
            }
            try self.print("{s}{{\n{s}    PyObject *_aseq = PySequence_Fast({s}, \"expected array\");\n", .{ pad, pad, py_expr });
            try self.print("{s}    if (!_aseq) return -1;\n", .{pad});
            try self.print("{s}    Py_ssize_t _an = PySequence_Size(_aseq);\n", .{pad});
            try self.print("{s}    for (Py_ssize_t _ai = 0; _ai < _an && _ai < {d}; _ai++) {{\n", .{ pad, dims[0] });
            try self.print("{s}        PyObject *_ael = PySequence_GetItem(_aseq, _ai);\n", .{pad});
            try self.print("{s}        if (!_ael) {{ Py_DECREF(_aseq); return -1; }}\n", .{pad});
            const elem_target = try std.fmt.allocPrint(self.alloc, "{s}[_ai]", .{c_target});
            defer self.alloc.free(elem_target);
            const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
            defer self.alloc.free(sub_pad);
            try self.emitPyToValue(tr, "_ael", elem_target, sub_pad);
            try self.print("{s}        Py_DECREF(_ael);\n", .{pad});
            try self.print("{s}    }}\n{s}    Py_DECREF(_aseq);\n{s}}}\n", .{ pad, pad, pad });
            return;
        }
        if (dims.len > 1) return; // multi-dim arrays not present in DCPS/zzdds structs
        try self.emitPyToValue(tr, py_expr, c_target, pad);
    }

    fn emitPyToBase(self: *CGen, b: ast.BaseTypeSpec, py_expr: []const u8, c_target: []const u8, pad: []const u8, err_ret: []const u8) !void {
        switch (b) {
            .boolean => try self.print("{s}{s} = PyObject_IsTrue({s}) ? true : false;\n", .{ pad, c_target, py_expr }),
            .int8 => try self.print("{s}{s} = (int8_t)PyLong_AsLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .octet, .uint8 => try self.print("{s}{s} = (uint8_t)PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .char => try self.print("{s}{{ Py_ssize_t _clen = 0; const char *_cs = PyUnicode_AsUTF8AndSize({s}, &_clen); if (!_cs) return {s}; {s} = _clen > 0 ? _cs[0] : '\\0'; }}\n", .{ pad, py_expr, err_ret, c_target }),
            .wchar => try self.print("{s}{s} = (uint16_t)PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .short, .int16 => try self.print("{s}{s} = (int16_t)PyLong_AsLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .unsigned_short, .uint16 => try self.print("{s}{s} = (uint16_t)PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .long, .int32 => try self.print("{s}{s} = (int32_t)PyLong_AsLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .unsigned_long, .uint32 => try self.print("{s}{s} = (uint32_t)PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .long_long, .int64 => try self.print("{s}{s} = (int64_t)PyLong_AsLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .unsigned_long_long, .uint64 => try self.print("{s}{s} = (uint64_t)PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .float => try self.print("{s}{s} = (float)PyFloat_AsDouble({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            .double, .long_double => try self.print("{s}{s} = PyFloat_AsDouble({s}); if (PyErr_Occurred()) return {s};\n", .{ pad, c_target, py_expr, err_ret }),
            else => {},
        }
    }

    fn emitPyToValue(self: *CGen, tr: ir.TypeRef, py_expr: []const u8, c_target: []const u8, pad: []const u8) anyerror!void {
        // Check named sequence typedef before resolving alias away.
        if (tr == .named and tr.named == .typedef and tr.named.typedef.type_ref == .sequence and tr.named.typedef.dimensions.len == 0) {
            const cn = try self.cName(tr.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            try self.print("{s}if (_zidl_py_to_{s}({s}, &({s})) < 0) return -1;\n", .{ pad, cn, py_expr, c_target });
            return;
        }
        const r = cdr_skip.resolveAlias(tr);
        switch (r) {
            .base => |b| try self.emitPyToBase(b, py_expr, c_target, pad, "-1"),
            .string => |bound| {
                if (bound) |n| {
                    try self.print("{s}{{\n{s}    Py_ssize_t _slen = 0; const char *_s = PyUnicode_AsUTF8AndSize({s}, &_slen);\n{s}    if (!_s) return -1;\n{s}    size_t _cp = (size_t)_slen < {d} ? (size_t)_slen : {d};\n{s}    if (_cp) memcpy({s}, _s, _cp); {s}[_cp] = '\\0';\n{s}}}\n", .{ pad, pad, py_expr, pad, pad, n, n, pad, c_target, c_target, pad });
                } else {
                    try self.print("{s}{{\n{s}    Py_ssize_t _slen = 0; const char *_s = PyUnicode_AsUTF8AndSize({s}, &_slen);\n{s}    if (!_s) return -1;\n{s}    {s} = _zidl_py_strdup(_s, (size_t)_slen);\n{s}    if (!({s})) {{ PyErr_NoMemory(); return -1; }}\n{s}}}\n", .{ pad, pad, py_expr, pad, pad, c_target, pad, c_target, pad });
                }
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const cn = try self.cName(e.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = ({s})PyLong_AsLongLong({s}); if (PyErr_Occurred()) return -1;\n", .{ pad, c_target, cn, py_expr });
                },
                .bitmask => |bm| {
                    const cn = try self.cName(bm.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = ({s})PyLong_AsUnsignedLongLong({s}); if (PyErr_Occurred()) return -1;\n", .{ pad, c_target, cn, py_expr });
                },
                .struct_ => |s| {
                    const cn = try self.cName(s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}if (_zidl_py_to_{s}({s}, &({s})) < 0) return -1;\n", .{ pad, cn, py_expr, c_target });
                },
                .interface => |iface| {
                    const cn = try self.cName(iface.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = ({s})_zidl_py_handle_ptr({s}, NULL);\n", .{ pad, c_target, cn, py_expr });
                },
                .typedef => |t| {
                    if (t.dimensions.len == 1) {
                        try self.emitPyToField(t.type_ref, t.dimensions, py_expr, c_target, pad);
                    }
                },
                else => {},
            },
            .sequence => |seq| {
                // Inline anonymous sequence inside a struct (e.g. `sequence<QosPolicyCount> policies;` in dcps.idl)
                const elem = seq.element.*;
                const elem_r = cdr_skip.resolveAlias(elem);
                const c_elem = try self.cTypeName(elem);
                defer self.alloc.free(c_elem);
                if (elem_r == .base and elem_r.base == .octet) {
                    try self.print(
                        \\{s}if (PyBytes_Check({s})) {{
                        \\{s}    Py_ssize_t _sn = PyBytes_Size({s});
                        \\{s}    if (_sn > 0) {{
                        \\{s}        ({s})._buffer = (uint8_t *)_zidl_py_alloc((size_t)_sn);
                        \\{s}        if (!({s})._buffer) {{ PyErr_NoMemory(); return -1; }}
                        \\{s}        memcpy(({s})._buffer, PyBytes_AsString({s}), (size_t)_sn);
                        \\{s}        ({s})._length = (uint32_t)_sn; ({s})._maximum = (uint32_t)_sn; ({s})._release = true;
                        \\{s}    }}
                        \\{s}}}
                        \\
                    , .{ pad, py_expr, pad, py_expr, pad, pad, c_target, pad, c_target, pad, c_target, py_expr, pad, c_target, c_target, c_target, pad, pad });
                } else {
                    try self.print("{s}{{\n{s}    PyObject *_iseq = PySequence_Fast({s}, \"expected sequence\");\n{s}    if (!_iseq) return -1;\n{s}    Py_ssize_t _in = PySequence_Size(_iseq);\n{s}    if (_in > 0) {{\n", .{ pad, pad, py_expr, pad, pad, pad });
                    try self.print("{s}        ({s})._buffer = ({s} *)_zidl_py_alloc((size_t)_in * sizeof({s}));\n", .{ pad, c_target, c_elem, c_elem });
                    try self.print("{s}        if (!({s})._buffer) {{ Py_DECREF(_iseq); PyErr_NoMemory(); return -1; }}\n", .{ pad, c_target });
                    try self.print("{s}        memset(({s})._buffer, 0, (size_t)_in * sizeof({s}));\n", .{ pad, c_target, c_elem });
                    try self.print("{s}        ({s})._maximum = (uint32_t)_in; ({s})._release = true;\n", .{ pad, c_target, c_target });
                    try self.print("{s}        for (Py_ssize_t _ii = 0; _ii < _in; _ii++) {{\n{s}            PyObject *_iel = PySequence_GetItem(_iseq, _ii);\n{s}            if (!_iel) {{ ({s})._length = (uint32_t)_ii; Py_DECREF(_iseq); return -1; }}\n", .{ pad, pad, pad, c_target });
                    const elem_tgt = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ii]", .{c_target});
                    defer self.alloc.free(elem_tgt);
                    const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}            ", .{pad});
                    defer self.alloc.free(sub_pad);
                    try self.emitPyToValue(elem, "_iel", elem_tgt, sub_pad);
                    try self.print("{s}            Py_DECREF(_iel);\n{s}            ({s})._length = (uint32_t)(_ii + 1);\n{s}        }}\n{s}    }}\n{s}    Py_DECREF(_iseq);\n{s}}}\n", .{ pad, pad, c_target, pad, pad, pad, pad });
                }
            },
            else => {},
        }
    }

    fn emitFieldToPy(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, py_out: []const u8, pad: []const u8) anyerror!void {
        if (dims.len == 1 and cdr_skip.arrayTypedefOf(tr) == null) {
            const elem_r = cdr_skip.resolveAlias(tr);
            if (elem_r == .base and elem_r.base == .octet) {
                try self.print("{s}{s} = PyBytes_FromStringAndSize((const char *)({s}), {d});\n", .{ pad, py_out, c_expr, dims[0] });
                return;
            }
            try self.print("{s}{s} = PyList_New({d});\n{s}if ({s}) {{\n{s}    for (size_t _ai = 0; _ai < {d}; _ai++) {{\n{s}        PyObject *_ael = NULL;\n", .{ pad, py_out, dims[0], pad, py_out, pad, dims[0], pad });
            const elem_expr = try std.fmt.allocPrint(self.alloc, "({s})[_ai]", .{c_expr});
            defer self.alloc.free(elem_expr);
            const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
            defer self.alloc.free(sub_pad);
            try self.emitValueToPy(tr, elem_expr, "_ael", sub_pad);
            try self.print("{s}        if (!_ael) {{ Py_DECREF({s}); {s} = NULL; break; }}\n{s}        PyList_SetItem({s}, (Py_ssize_t)_ai, _ael);\n{s}    }}\n{s}}}\n", .{ pad, py_out, py_out, pad, py_out, pad, pad });
            return;
        }
        if (dims.len > 1) {
            try self.print("{s}{s} = PyList_New(0);\n", .{ pad, py_out });
            return;
        }
        try self.emitValueToPy(tr, c_expr, py_out, pad);
    }

    fn emitValueToPy(self: *CGen, tr: ir.TypeRef, c_expr: []const u8, py_out: []const u8, pad: []const u8) anyerror!void {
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
                .octet, .uint8, .unsigned_short, .uint16, .unsigned_long, .uint32, .unsigned_long_long, .uint64, .wchar => try self.print("{s}{s} = PyLong_FromUnsignedLongLong((unsigned long long)({s}));\n", .{ pad, py_out, c_expr }),
                .char => try self.print("{s}{{ char _cb[2] = {{ (char)({s}), '\\0' }}; {s} = PyUnicode_FromStringAndSize(_cb, 1); }}\n", .{ pad, c_expr, py_out }),
                .float, .double, .long_double => try self.print("{s}{s} = PyFloat_FromDouble((double)({s}));\n", .{ pad, py_out, c_expr }),
                else => try self.print("{s}Py_INCREF(Py_None); {s} = Py_None;\n", .{ pad, py_out }),
            },
            .string => try self.print("{s}{s} = PyUnicode_FromString(({s}) ? ({s}) : \"\");\n", .{ pad, py_out, c_expr, c_expr }),
            .named => |td| switch (td) {
                .enum_ => |e| try self.print("{s}{s} = _zidl_py_wrap_enum(\"{s}\", (long long)({s}));\n", .{ pad, py_out, e.qualified_name, c_expr }),
                .bitmask => |bm| try self.print("{s}{s} = _zidl_py_wrap_enum(\"{s}\", (long long)({s}));\n", .{ pad, py_out, bm.qualified_name, c_expr }),
                .struct_ => |s| {
                    const cn = try self.cName(s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = _zidl_py_new_struct(\"{s}\");\n{s}if ({s} && _zidl_py_from_{s}(&({s}), {s}) < 0) {{ Py_DECREF({s}); {s} = NULL; }}\n", .{ pad, py_out, s.qualified_name, pad, py_out, cn, c_expr, py_out, py_out, py_out });
                },
                .interface => |iface| {
                    const tag = try self.emitResolveTagExpr(iface, c_expr);
                    defer self.alloc.free(tag);
                    try self.print("{s}{s} = _zidl_py_box_in_callback((void *)({s}), {s});\n", .{ pad, py_out, c_expr, tag });
                },
                .typedef => |t| {
                    if (t.dimensions.len == 1) {
                        try self.emitFieldToPy(t.type_ref, t.dimensions, c_expr, py_out, pad);
                    } else {
                        try self.print("{s}Py_INCREF(Py_None); {s} = Py_None;\n", .{ pad, py_out });
                    }
                },
                else => try self.print("{s}Py_INCREF(Py_None); {s} = Py_None;\n", .{ pad, py_out }),
            },
            .sequence => |seq| {
                const elem = seq.element.*;
                const elem_r = cdr_skip.resolveAlias(elem);
                if (elem_r == .base and elem_r.base == .octet) {
                    try self.print("{s}{s} = PyBytes_FromStringAndSize(({s})._buffer ? (const char *)({s})._buffer : \"\", (Py_ssize_t)({s})._length);\n", .{ pad, py_out, c_expr, c_expr, c_expr });
                } else {
                    try self.print("{s}{s} = PyList_New((Py_ssize_t)({s})._length);\n{s}if ({s}) {{\n{s}    for (uint32_t _si = 0; _si < ({s})._length; _si++) {{\n{s}        PyObject *_sel = NULL;\n", .{ pad, py_out, c_expr, pad, py_out, pad, c_expr, pad });
                    const elem_expr = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_si]", .{c_expr});
                    defer self.alloc.free(elem_expr);
                    const sub_pad = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                    defer self.alloc.free(sub_pad);
                    try self.emitValueToPy(elem, elem_expr, "_sel", sub_pad);
                    try self.print("{s}        if (!_sel) {{ Py_DECREF({s}); {s} = NULL; break; }}\n{s}        PyList_SetItem({s}, (Py_ssize_t)_si, _sel);\n{s}    }}\n{s}}}\n", .{ pad, py_out, py_out, pad, py_out, pad, pad });
                }
            },
            else => try self.print("{s}Py_INCREF(Py_None); {s} = Py_None;\n", .{ pad, py_out }),
        }
    }

    fn emitCleanupField(self: *CGen, tr: ir.TypeRef, dims: []const u64, c_expr: []const u8, pad: []const u8) anyerror!void {
        if (dims.len > 0) return;
        if (tr == .named and tr.named == .typedef and tr.named.typedef.type_ref == .sequence and tr.named.typedef.dimensions.len == 0) {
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
            .named => |td| switch (td) {
                .struct_ => |s| {
                    const cn = try self.cName(s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}_zidl_py_cleanup_{s}(&({s}));\n", .{ pad, cn, c_expr });
                },
                else => {},
            },
            .sequence => |seq| {
                const c_elem = try self.cTypeName(seq.element.*);
                defer self.alloc.free(c_elem);
                try self.print("{s}if (({s})._buffer && ({s})._release) {{\n", .{ pad, c_expr, c_expr });
                if (elemNeedsCleanup(seq.element.*)) {
                    try self.print("{s}    for (uint32_t _ci = 0; _ci < ({s})._length; _ci++) {{\n", .{ pad, c_expr });
                    const el = try std.fmt.allocPrint(self.alloc, "({s})._buffer[_ci]", .{c_expr});
                    defer self.alloc.free(el);
                    const sp = try std.fmt.allocPrint(self.alloc, "{s}        ", .{pad});
                    defer self.alloc.free(sp);
                    try self.emitCleanupField(seq.element.*, &.{}, el, sp);
                    try self.print("{s}    }}\n", .{pad});
                }
                try self.print("{s}    _zidl_py_free(({s})._buffer, (size_t)({s})._maximum * sizeof({s}));\n", .{ pad, c_expr, c_expr, c_elem });
                try self.print("{s}}}\n{s}({s})._buffer = NULL; ({s})._length = 0; ({s})._maximum = 0; ({s})._release = false;\n", .{ pad, pad, c_expr, c_expr, c_expr, c_expr });
            },
            else => {},
        }
    }

    fn elemNeedsCleanup(tr: ir.TypeRef) bool {
        if (tr == .named and tr.named == .typedef and tr.named.typedef.type_ref == .sequence) return true;
        const r = cdr_skip.resolveAlias(tr);
        return switch (r) {
            .string => |b| b == null,
            .sequence => true,
            .named => |td| td == .struct_,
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
                    const ct = try self.cCallbackParamType(p.type_ref);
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
                    const pexpr = if (isStructTypeRef(p.type_ref))
                        try std.fmt.allocPrint(self.alloc, "*p{d}", .{idx})
                    else
                        try std.fmt.allocPrint(self.alloc, "p{d}", .{idx});
                    defer self.alloc.free(pexpr);
                    try self.emitValueToPy(p.type_ref, pexpr, "_pv", "        ");
                    try self.write("        if (!_pv) {\n");
                    if (self.opts.listener_failure_report.len > 0) {
                        try self.write("            PyErr_Clear(); _zidl_py_report_listener_failure(2);\n");
                    } else {
                        try self.write("            PyErr_Print();\n");
                    }
                    try self.write("            Py_DECREF(_args); Py_DECREF(_fn); PyGILState_Release(_gstate); return;\n        }\n");
                    if (isEntityTypeRef(p.type_ref)) {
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

        // Declare & marshal C parameters.
        var has_cleanup = false;
        for (op.params, 0..) |p, idx| {
            try self.emitParamPrep(p, idx, &has_cleanup);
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

    fn emitParamPrep(self: *CGen, p: ir.Parameter, idx: usize, has_cleanup: *bool) !void {
        const is_mut = (p.mode == .out or p.mode == .inout);
        if (isCallbackTypeRef(p.type_ref)) {
            const cb_cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cb_cn);
            try self.print("    {s} _c_p{d}; zidl_py_listener_ctx *_cb_ctx_{d} = NULL;\n", .{ cb_cn, idx, idx });
            try self.print("    if (_zidl_py_fill_cb_{s}(_py_p{d}, &_c_p{d}, &_cb_ctx_{d}) < 0) return NULL;\n", .{ cb_cn, idx, idx, idx });
            return;
        }
        if (isSeqTypedef(p.type_ref)) {
            const cn = try self.cName(p.type_ref.named.typedef.qualified_name);
            defer self.alloc.free(cn);
            has_cleanup.* = true;
            try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d}));\n", .{ cn, idx, idx, idx });
            if (p.mode != .out) {
                try self.print("    if (_zidl_py_to_{s}(_py_p{d}, &_c_p{d}) < 0) {{ _zidl_py_cleanup_{s}(&_c_p{d}); return NULL; }}\n", .{ cn, idx, idx, cn, idx });
            }
            return;
        }
        if (isStructTypeRef(p.type_ref)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(p.type_ref).named));
            defer self.alloc.free(cn);
            has_cleanup.* = true;
            try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d}));\n", .{ cn, idx, idx, idx });
            try self.print("    int _p{d}_is_none = (_py_p{d} == Py_None);\n", .{ idx, idx });
            if (p.mode != .out) {
                try self.print("    if (!_p{d}_is_none && _zidl_py_to_{s}(_py_p{d}, &_c_p{d}) < 0) {{ _zidl_py_cleanup_{s}(&_c_p{d}); return NULL; }}\n", .{ idx, cn, idx, idx, cn, idx });
            }
            return;
        }
        const r = cdr_skip.resolveAlias(p.type_ref);
        switch (r) {
            .string => {
                if (is_mut) {
                    has_cleanup.* = true;
                    try self.print("    char *_c_p{d} = NULL;\n", .{idx});
                    if (p.mode == .inout) {
                        try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
                        try self.print("        PyObject *_h0 = PyList_GetItem(_py_p{d}, 0);\n", .{idx});
                        try self.print("        if (_h0 != Py_None) {{ Py_ssize_t _sl{d} = 0; const char *_s{d} = PyUnicode_AsUTF8AndSize(_h0, &_sl{d}); if (!_s{d}) return NULL; _c_p{d} = _zidl_py_strdup(_s{d}, (size_t)_sl{d}); if (!_c_p{d}) {{ PyErr_NoMemory(); return NULL; }} }}\n", .{ idx, idx, idx, idx, idx, idx, idx, idx });
                        try self.write("    }\n");
                    }
                } else {
                    try self.print("    const char *_c_p{d} = NULL;\n", .{idx});
                    try self.print("    if (_py_p{d} != Py_None) {{ Py_ssize_t _sl{d} = 0; _c_p{d} = PyUnicode_AsUTF8AndSize(_py_p{d}, &_sl{d}); if (!_c_p{d}) return NULL; }}\n", .{ idx, idx, idx, idx, idx, idx });
                }
            },
            .named => |td| switch (td) {
                .interface => |iface| {
                    const cn = try self.cName(iface.qualified_name);
                    defer self.alloc.free(cn);
                    if (is_mut) {
                        try self.print("    {s} _c_p{d} = NULL;\n", .{ cn, idx });
                        if (p.mode == .inout) {
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) _c_p{d} = ({s})_zidl_py_handle_ptr(PyList_GetItem(_py_p{d}, 0), NULL);\n", .{ idx, idx, idx, cn, idx });
                        }
                    } else {
                        try self.print("    {s} _c_p{d} = ({s})_zidl_py_handle_ptr(_py_p{d}, NULL);\n", .{ cn, idx, cn, idx });
                    }
                },
                .enum_ => |e| {
                    const cn = try self.cName(e.qualified_name);
                    defer self.alloc.free(cn);
                    if (is_mut) {
                        try self.print("    {s} _c_p{d} = ({s})0;\n", .{ cn, idx, cn });
                        if (p.mode == .inout) {
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{ _c_p{d} = ({s})PyLong_AsLongLong(PyList_GetItem(_py_p{d}, 0)); if (PyErr_Occurred()) return NULL; }}\n", .{ idx, idx, idx, cn, idx });
                        }
                    } else {
                        try self.print("    {s} _c_p{d} = ({s})PyLong_AsLongLong(_py_p{d}); if (PyErr_Occurred()) return NULL;\n", .{ cn, idx, cn, idx });
                    }
                },
                .bitmask => |bm| {
                    const cn = try self.cName(bm.qualified_name);
                    defer self.alloc.free(cn);
                    if (is_mut) {
                        try self.print("    {s} _c_p{d} = ({s})0;\n", .{ cn, idx, cn });
                        if (p.mode == .inout) {
                            try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{ _c_p{d} = ({s})PyLong_AsUnsignedLongLong(PyList_GetItem(_py_p{d}, 0)); if (PyErr_Occurred()) return NULL; }}\n", .{ idx, idx, idx, cn, idx });
                        }
                    } else {
                        try self.print("    {s} _c_p{d} = ({s})PyLong_AsUnsignedLongLong(_py_p{d}); if (PyErr_Occurred()) return NULL;\n", .{ cn, idx, cn, idx });
                    }
                },
                else => {
                    const ct = try self.cTypeName(p.type_ref);
                    defer self.alloc.free(ct);
                    try self.print("    {s} _c_p{d} = 0;\n", .{ ct, idx });
                },
            },
            .base => |b| {
                const ct = try self.cTypeName(p.type_ref);
                defer self.alloc.free(ct);
                if (is_mut) {
                    try self.print("    {s} _c_p{d} = 0;\n", .{ ct, idx });
                    if (p.mode == .inout) {
                        try self.print("    if (PyList_Check(_py_p{d}) && PyList_Size(_py_p{d}) > 0) {{\n", .{ idx, idx });
                        try self.print("        PyObject *_h0 = PyList_GetItem(_py_p{d}, 0);\n", .{idx});
                        const tgt = try std.fmt.allocPrint(self.alloc, "_c_p{d}", .{idx});
                        defer self.alloc.free(tgt);
                        try self.emitPyToBase(b, "_h0", tgt, "        ", "NULL");
                        try self.write("    }\n");
                    }
                } else {
                    try self.print("    {s} _c_p{d};\n", .{ ct, idx });
                    const tgt = try std.fmt.allocPrint(self.alloc, "_c_p{d}", .{idx});
                    defer self.alloc.free(tgt);
                    const pexpr = try std.fmt.allocPrint(self.alloc, "_py_p{d}", .{idx});
                    defer self.alloc.free(pexpr);
                    try self.emitPyToBase(b, pexpr, tgt, "    ", "NULL");
                }
            },
            else => {
                const ct = try self.cTypeName(p.type_ref);
                defer self.alloc.free(ct);
                try self.print("    {s} _c_p{d}; memset(&_c_p{d}, 0, sizeof(_c_p{d}));\n", .{ ct, idx, idx, idx });
            },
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
        if (r == .base or r == .string or (r == .named and (r.named == .enum_ or r.named == .bitmask or r.named == .interface))) {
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
        if (isStructTypeRef(rt)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(r.named));
            defer self.alloc.free(cn);
            try self.print("    _zidl_py_cleanup_{s}(&_ret);\n", .{cn});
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

    fn cTypeName(self: *CGen, tr: ir.TypeRef) ![]u8 {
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
                .long_double => "long double",
                else => "void *",
            }),
            .string => self.alloc.dupe(u8, "char *"),
            .wstring => self.alloc.dupe(u8, "uint16_t *"),
            .named => |td| self.cName(ir.typeDeclQualifiedName(td)),
            else => self.alloc.dupe(u8, "void *"),
        };
    }

    fn cCallbackParamType(self: *CGen, tr: ir.TypeRef) ![]u8 {
        if (isStructTypeRef(tr)) {
            const cn = try self.cName(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(tr).named));
            defer self.alloc.free(cn);
            return std.fmt.allocPrint(self.alloc, "const {s} *", .{cn});
        }
        if (cdr_skip.resolveAlias(tr) == .string) {
            return self.alloc.dupe(u8, "const char *");
        }
        return self.cTypeName(tr);
    }
};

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

fn isStructTypeRef(tr: ir.TypeRef) bool {
    const r = cdr_skip.resolveAlias(tr);
    return r == .named and r.named == .struct_;
}

fn isSeqTypedef(tr: ir.TypeRef) bool {
    return tr == .named and tr.named == .typedef and tr.named.typedef.type_ref == .sequence and tr.named.typedef.dimensions.len == 0;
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
