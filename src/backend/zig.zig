//! Zig language mapping backend — type definitions (phase 3).
//!
//! Generates a single `<stem>.zig` source file per IDL spec containing:
//!   - Module    → `pub const Foo = struct { … };` (nested namespace struct)
//!   - Struct    → `pub const Foo = struct { field: Type = default, … };`
//!   - Union     → `pub const Foo = struct { _d: Disc = …, _u: union { … } = undefined };`
//!   - Enum      → `pub const Foo = enum(u32) { A = 0, … , _ };` (non-exhaustive)
//!   - Bitmask   → `pub const Foo = u32; pub const Foo_BIT: QName = 1 << N;`
//!   - Bitset    → `pub const Foo = packed struct { f: uN = 0, … };`
//!   - Typedef   → `pub const Foo = Bar;` or `pub const Foo = [N]Bar;`
//!   - Native    → `pub const Foo = opaque{};`
//!   - Exception → `pub const Foo = struct { … };`
//!   - Interface → comment placeholder (vtable requires `--generate-interfaces`)
//!   - Const     → `pub const NAME: Type = value;`
//!
//! ## Primitive type mapping
//!
//!   IDL short / long / long long       → i16 / i32 / i64
//!   IDL unsigned short / long / …      → u16 / u32 / u64
//!   IDL float / double / long double   → f32 / f64 / f128
//!   IDL char / wchar                   → u8 / u16
//!   IDL boolean / octet                → bool / u8
//!   IDL int8 … uint64                  → i8 … u64
//!   IDL string                         → []const u8
//!   IDL string<N>                      → zidl_cdr.BoundedArray(u8, N)
//!   IDL wstring                        → []const u16
//!   IDL wstring<N>                     → zidl_cdr.BoundedArray(u16, N)
//!   IDL sequence<T>                    → std.ArrayListUnmanaged(T)
//!   IDL sequence<T, N>                 → zidl_cdr.BoundedArray(T, N)
//!   IDL T[N1][N2]                      → [N1][N2]T
//!   IDL @optional T                    → ?T  (null default)
//!   IDL any / object / value_base      → *anyopaque
//!   IDL fixed<D,S>                     → f64  (approximate)
//!   IDL map<K,V>                       → std.ArrayHashMapUnmanaged(K, V, …)

const std = @import("std");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const memo = @import("memo.zig");
const interface = @import("interface.zig");
const zig_to = @import("zig_typeobject.zig");
const xtypes_mod = @import("../xtypes/root.zig");
const canonical = @import("canonical_key.zig");
const cdr_skip = @import("cdr_skip.zig");

// ── Public backend struct ─────────────────────────────────────────────────────

pub const ZigBackend = struct {
    alloc: std.mem.Allocator,

    pub fn create(alloc: std.mem.Allocator) !*ZigBackend {
        const self = try alloc.create(ZigBackend);
        self.* = .{ .alloc = alloc };
        return self;
    }

    pub fn backend(self: *ZigBackend) interface.Backend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = interface.Backend.Vtable{
        .language_id = "zig",
        .generate = vtableGenerate,
        .deinit = vtableDeinit,
    };

    fn vtableGenerate(
        ctx: *anyopaque,
        spec: *const ir.Spec,
        opts: interface.Options,
    ) anyerror!void {
        const self: *ZigBackend = @ptrCast(@alignCast(ctx));
        try validateCodecMapping(self.alloc, spec, opts);
        try @import("typesupport_library.zig").validateOptions(opts);
        const io = std.Io.Threaded.global_single_threaded.io();

        if (opts.split_files) {
            try generateSplitFiles(self.alloc, io, spec, opts);
            return;
        }

        var library_content = std.ArrayList(u8).empty;
        defer library_content.deinit(self.alloc);
        if (opts.zig_typesupport_library)
            try @import("typesupport_library.zig").generate(self.alloc, spec, &library_content);

        var content = std.ArrayList(u8).empty;
        defer content.deinit(self.alloc);
        try generateFile(self.alloc, spec, opts, &content);

        const filename = try std.fmt.allocPrint(self.alloc, "{s}.zig", .{opts.input_stem});
        defer self.alloc.free(filename);
        try writeOutputFile(self.alloc, io, opts, filename, content.items);
        if (opts.zig_typesupport_library) {
            const library_filename = try std.fmt.allocPrint(self.alloc, "{s}_typesupport.zig", .{opts.input_stem});
            defer self.alloc.free(library_filename);
            try writeOutputFile(self.alloc, io, opts, library_filename, library_content.items);
        }
    }

    fn vtableDeinit(ctx: *anyopaque) void {
        const self: *ZigBackend = @ptrCast(@alignCast(ctx));
        self.alloc.destroy(self);
    }
};

// ── Public entry points (testable) ───────────────────────────────────────────

/// Generate Zig source content into `out`.
///
/// Exposed for unit testing without touching the filesystem.
pub fn generateFile(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    try validateCodecMapping(alloc, spec, opts);
    var gen = Generator{ .alloc = alloc, .opts = opts, .out = out };
    defer gen.deinit();
    try gen.emitFile(spec);
}

// ── File writing helper ───────────────────────────────────────────────────────

fn writeOutputFile(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: interface.Options,
    filename: []const u8,
    content: []const u8,
) !void {
    const path = if (opts.output_dir.len > 0)
        try std.fs.path.join(alloc, &.{ opts.output_dir, filename })
    else
        try alloc.dupe(u8, filename);
    defer alloc.free(path);
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var write_buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(f, io, &write_buf);
    // Ensure exactly one trailing newline (zig fmt convention).
    const trimmed = std.mem.trimEnd(u8, content, "\n");
    try fw.interface.writeAll(trimmed);
    try fw.interface.writeAll("\n");
    try fw.interface.flush();
    if (opts.emitted_files) |ef| try ef.record(filename);
}

// ── Split-file mode ───────────────────────────────────────────────────────────

// Use the host's usual filename comparison for ASCII IDL names. In
// particular, app.zig and App.zig normally alias on Windows and macOS.
fn sameOutputName(a: []const u8, b: []const u8) bool {
    return switch (@import("builtin").os.tag) {
        .windows, .macos => std.ascii.eqlIgnoreCase(a, b),
        else => std.mem.eql(u8, a, b),
    };
}

fn checkSplitRoot(opts: interface.Options, name: []const u8) !void {
    if (!sameOutputName(opts.input_stem, name)) return;
    if (opts.diagnostic) |writer| try writer.print(
        "Zig: split root '{s}.zig' conflicts with module file '{s}.zig'. Rename the input file or use --single-file.",
        .{ opts.input_stem, name },
    );
    return error.SplitOutputNameCollision;
}

/// Split mode: one `.zig` file per top-level IDL module, plus `<stem>.zig`
/// as a root that re-exports each module file.
///
/// Items not inside any top-level module are emitted inline in the root file.
/// Nested modules within a top-level module are handled by the existing
/// recursive `emitModule` logic within that module's file.
pub fn generateSplitFiles(
    alloc: std.mem.Allocator,
    io: std.Io,
    spec: *const ir.Spec,
    opts: interface.Options,
) !void {
    try validateCodecMapping(alloc, spec, opts);
    // The root re-exports imported files too. It must never replace one.
    for (spec.imports) |name| try checkSplitRoot(opts, name);
    for (spec.items) |item| {
        if (item == .module and item.module.items.len != 0) try checkSplitRoot(opts, item.module.name);
    }
    // Finish generation before touching any output. A later module or the
    // root can still report a declaration collision.
    var sources: std.ArrayList([]u8) = .empty;
    defer {
        for (sources.items) |source| alloc.free(source);
        sources.deinit(alloc);
    }
    var module_names = std.ArrayListUnmanaged([]const u8).empty;
    defer module_names.deinit(alloc);

    for (spec.items) |item| {
        const m = switch (item) {
            .module => |m| m,
            else => continue,
        };
        if (m.items.len == 0) continue;
        try module_names.append(alloc, m.name);

        // Build the module file: standard header + module items at depth 0.
        var content = std.ArrayList(u8).empty;
        defer content.deinit(alloc);
        var gen = Generator{ .alloc = alloc, .opts = opts, .out = &content };
        defer gen.deinit();
        try gen.collectCallbackStructs(spec.items);
        try gen.print(
            "// Generated by zidl from {s}.idl — DO NOT EDIT\n\n",
            .{opts.input_stem},
        );
        try gen.write("const std = @import(\"std\");\n");
        if (!opts.no_typesupport or opts.pl_cdr or opts.zig_generate_authoring or opts.zig_generate_c_api or opts.zig_provider_module.len > 0 or itemsHaveCallbackInterfaceOperations(m.items) or gen.itemsNeedLifecycleRuntime(m.items)) {
            try gen.emitCdrImports();
        }
        // Import each module imported by the IDL source file so that
        // cross-module type references (e.g. `DDS.SomeType`) resolve.
        for (spec.imports) |imp_name| {
            try gen.print("const {s} = @import(\"{s}.zig\");\n", .{ imp_name, imp_name });
        }
        // Self-reference alias: allows Module.SomeType syntax within this file.
        try gen.print("// Self-reference alias: allows {s}.SomeType syntax within this file.\n", .{m.name});
        try gen.print("const {s} = @This();\n", .{m.name});
        try gen.write("\n");
        try gen.emitCApiMirrorPreamble();
        try gen.emitItems(m.items);
        try gen.emitAnonMapMirrors();

        try sources.ensureUnusedCapacity(alloc, 1);
        sources.appendAssumeCapacity(try content.toOwnedSlice(alloc));
    }

    // Build the root stem file: re-exports + any non-module items.
    var root = std.ArrayList(u8).empty;
    defer root.deinit(alloc);
    var gen = Generator{ .alloc = alloc, .opts = opts, .out = &root };
    defer gen.deinit();
    try gen.collectCallbackStructs(spec.items);

    try gen.print(
        "// Generated by zidl from {s}.idl — DO NOT EDIT\n\n",
        .{opts.input_stem},
    );

    // Re-export imported module files (their .zig was generated separately).
    for (spec.imports) |name| {
        try gen.print("pub const {s} = @import(\"{s}.zig\");\n", .{ name, name });
    }
    // Re-export each local module file.
    for (module_names.items) |name| {
        try gen.print("pub const {s} = @import(\"{s}.zig\");\n", .{ name, name });
    }

    // Collect non-module items.
    var non_module: std.ArrayListUnmanaged(ir.ModuleItem) = .empty;
    defer non_module.deinit(alloc);
    for (spec.items) |item| {
        switch (item) {
            .module => {},
            else => try non_module.append(alloc, item),
        }
    }

    if (non_module.items.len > 0) {
        if (module_names.items.len > 0) try gen.write("\n");
        try gen.write("const std = @import(\"std\");\n");
        if (!opts.no_typesupport or opts.pl_cdr or opts.zig_generate_authoring or opts.zig_generate_c_api or opts.zig_provider_module.len > 0 or itemsHaveCallbackInterfaceOperations(non_module.items) or gen.itemsNeedLifecycleRuntime(non_module.items)) {
            try gen.emitCdrImports();
        }
        try gen.write("\n");
        try gen.emitCApiMirrorPreamble();
        try gen.emitItems(non_module.items);
        try gen.emitAnonMapMirrors();
    } else if (module_names.items.len > 0) {
        try gen.write("\n");
    } else {
        // No modules and no items: emit standard header anyway.
        try gen.write("const std = @import(\"std\");\n");
        if (!opts.no_typesupport or opts.pl_cdr or opts.zig_generate_authoring) {
            try gen.emitCdrImports();
        }
        try gen.write("\n");
    }

    for (module_names.items, sources.items) |name, source| {
        const filename = try std.fmt.allocPrint(alloc, "{s}.zig", .{name});
        defer alloc.free(filename);
        try writeOutputFile(alloc, io, opts, filename, source);
    }
    const stem_filename = try std.fmt.allocPrint(alloc, "{s}.zig", .{opts.input_stem});
    defer alloc.free(stem_filename);
    try writeOutputFile(alloc, io, opts, stem_filename, root.items);
}

// ── Generator (private implementation) ───────────────────────────────────────

const KeyCollection = struct { type_ref: ir.TypeRef, dimensions: []const u64 };

const Generator = struct {
    /// The provider a mirror converter's `FromCAbi` turns a NULL interface
    /// handle into the nil of: its own `P` parameter, or the export
    /// layer's `_Provider` (see `cApiHoldsInterface`).
    cabi_provider: []const u8 = "P",
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// Current nesting depth: 0 = file level, 1 = inside one module struct, …
    depth: usize = 0,
    /// Structs a `@callback` operation takes, directly or as a member of
    /// one (through typedefs), found before emission by
    /// `collectCallbackStructs`. A callback's C signature takes the C
    /// layout, so one of these needing a C-ABI mirror gets the mirror even
    /// without --zig-generate-c-api: the Zig callback struct, which zzdds
    /// stores and calls in every build, uses it.
    callback_structs: std.AutoHashMapUnmanaged(*const ir.Struct, void) = .{},
    callback_unions: std.AutoHashMapUnmanaged(*const ir.Union, void) = .{},
    /// Recursion guard for `aggregateNeedsCleanup` (see there).
    cleanup_depth: u8 = 0,
    /// Times that guard cut a walk short: a result computed meanwhile isn't
    /// remembered in `cleanup_memo`.
    cleanup_guard_hits: usize = 0,
    /// `structNeedsCleanup` and `unionNeedsCleanup` by declaration. Each
    /// asks the same of a member's type more than once, so without it the
    /// walk is exponential in nesting depth.
    cleanup_memo: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    /// Anonymous map types that cross the C ABI, by Zig type: each gets a
    /// mirror `ZidlMap{index}CAbi` at the end of the file
    /// (`emitAnonMapMirrors`).
    anon_maps: std.ArrayListUnmanaged(struct { zig: []u8, map: ir.TypeRef }) = .empty,
    /// Nesting depth of the collection (sequence/array/map) whose element code
    /// is being emitted; suffixes loop locals so nested loops never shadow.
    coll_depth: u8 = 0,
    reader_window_id: usize = 0,
    canonical_key: bool = false,
    key_collections: ?*std.ArrayList(KeyCollection) = null,
    key_collection_body: bool = false,
    wire_key: bool = false,
    /// Serializing a builder type: members are written as the builder has
    /// them (`emitStructMemberWrite`).
    builder_owner: bool = false,
    /// With --zig-generate-c-api: the `_exportCAbi_*` helper of each
    /// interface `emitItems` has emitted in the current module scope, which
    /// that scope's `exportCAbi` calls (see `emitModuleCApiExport`).
    cabi_helpers: std.ArrayListUnmanaged([]u8) = .empty,
    /// TypeObjects computed so far; created on first use.
    xtypes: ?xtypes_mod.Registry = null,
    /// The next string, sequence or map read is `@try_construct(TRIM)`:
    /// it keeps what fits its bound (`emitContainedRead`).
    tc_trim: bool = false,
    /// Functions reading `@try_construct(USE_DEFAULT)` values, for the type
    /// being emitted to declare (`flushTryConstructReads`), and their count.
    tc_reads: std.ArrayList(u8) = .empty,
    tc_count: usize = 0,

    fn deinit(self: *Generator) void {
        self.tc_reads.deinit(self.alloc);
        if (self.xtypes) |*reg| reg.deinit();
        self.callback_structs.deinit(self.alloc);
        self.callback_unions.deinit(self.alloc);
        self.cleanup_memo.deinit(self.alloc);
        for (self.anon_maps.items) |m| self.alloc.free(m.zig);
        self.anon_maps.deinit(self.alloc);
        for (self.cabi_helpers.items) |h| self.alloc.free(h);
        self.cabi_helpers.deinit(self.alloc);
    }

    // ── Low-level output helpers ──────────────────────────────────────────────

    fn write(self: *Generator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *Generator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    /// Emit `depth * 4` spaces.
    fn ind(self: *Generator) !void {
        var i: usize = 0;
        while (i < self.depth) : (i += 1) try self.write("    ");
    }

    /// Fills `callback_structs` from every `@callback` operation in `items`.
    fn collectCallbackStructs(self: *Generator, items: []const ir.ModuleItem) !void {
        for (items) |item| switch (item) {
            .module => |m| try self.collectCallbackStructs(m.items),
            .type_decl => |td| switch (td) {
                .interface => |iface| if (isCallbackInterface(iface)) try self.collectCallbackOps(iface),
                else => {},
            },
            else => {},
        };
    }

    fn collectCallbackOps(self: *Generator, iface: *const ir.Interface) !void {
        for (iface.operations) |op| {
            for (op.params) |p| try self.collectCallbackStruct(p.type_ref);
        }
        for (iface.bases) |base| {
            if (base == .interface) try self.collectCallbackOps(base.interface);
        }
    }

    /// Adds the struct or union `tr` names, through typedefs and sequences,
    /// and those its members, cases and base name the same way: those its
    /// mirror's fields use.
    fn collectCallbackStruct(self: *Generator, tr: ir.TypeRef) !void {
        switch (tr) {
            .sequence => |seq| return self.collectCallbackStruct(seq.element.*),
            .named => |td| switch (td) {
                .struct_ => |s| {
                    if ((try self.callback_structs.getOrPut(self.alloc, s)).found_existing) return;
                    if (s.base) |b| try self.collectCallbackStruct(.{ .named = b });
                    // An array member's type is its element's.
                    for (s.members) |m| try self.collectCallbackStruct(m.type_ref);
                },
                .union_ => |u| {
                    if ((try self.callback_unions.getOrPut(self.alloc, u)).found_existing) return;
                    for (u.cases) |cas| try self.collectCallbackStruct(cas.type_ref);
                },
                .typedef => |t| try self.collectCallbackStruct(t.type_ref),
                else => {},
            },
            else => {},
        }
    }

    fn itemsNeedLifecycleRuntime(self: *Generator, items: []const ir.ModuleItem) bool {
        for (items) |item| switch (item) {
            .module => |m| if (self.itemsNeedLifecycleRuntime(m.items)) return true,
            .type_decl => |td| switch (td) {
                .struct_ => |v| if (self.structNeedsCleanup(v)) return true,
                .union_ => |v| if (self.unionNeedsCleanup(v)) return true,
                .typedef => |v| if (self.typeOwnsHeap(v.type_ref)) return true,
                else => {},
            },
            else => {},
        };
        return false;
    }

    // ── Top-level file emission ───────────────────────────────────────────────

    /// The CDR runtime imports, and the encodings with fast CDR instances
    /// (--cdr-fast), for every file and split-file preamble.
    fn emitCdrImports(self: *Generator) !void {
        try self.write("const zidl_cdr = @import(\"zidl_cdr\");\nconst zidl_bindings = @import(\"zidl_bindings\");\n");
        try self.print("const _cdr_fast: zidl_cdr.FastSet = .{{ .xcdr1_le = {}, .xcdr2_le = {} }};\n", .{ self.opts.cdr_fast_xcdr1, self.opts.cdr_fast_xcdr2 });
    }

    fn emitFile(self: *Generator, spec: *const ir.Spec) !void {
        try self.collectCallbackStructs(spec.items);
        try self.print(
            "// Generated by zidl from {s}.idl — DO NOT EDIT\n\n",
            .{self.opts.input_stem},
        );
        try self.write("const std = @import(\"std\");\n");
        if (!self.opts.no_typesupport or self.opts.pl_cdr or self.opts.zig_generate_authoring or self.opts.zig_generate_c_api or self.opts.zig_provider_module.len > 0 or itemsHaveCallbackInterfaceOperations(spec.items) or self.itemsNeedLifecycleRuntime(spec.items)) {
            try self.emitCdrImports();
        }
        // Emit @import for each module imported via `import "file.idl";`.
        for (spec.imports) |name| {
            try self.print("const {s} = @import(\"{s}.zig\");\n", .{ name, name });
        }
        try self.write("\n");
        try self.emitCApiMirrorPreamble();
        try self.emitItems(spec.items);
        try self.emitAnonMapMirrors();
    }

    /// Shared by every `{Struct}CAbi` mirror this file emits (see
    /// `structCApiLayoutDiffers`) -- routed through `zidlCAbiFreeAllocator()`
    /// (defined right below), the same process-wide-or-default resolver
    /// every other C-ABI-facing allocation in this boundary now uses (e.g.
    /// `emitStructCApiFree`'s own `v.deinit(zidlCAbiFreeAllocator())`).
    /// Previously hardcoded `std.heap.c_allocator` directly -- reworked so a
    /// caller-registered `zidl_cdr_set_allocator()` allocator is honored for
    /// mirror-struct string fields too, not just plain value structs/
    /// sequences. Every allocate site for a mirror field (here, and
    /// `emitCApiMirrorFromCAbiField`/`ToCAbi` below) and its corresponding
    /// free site route through this same resolver, so they stay matched --
    /// see zzdds/docs/design/generated-class-lifecycle-design.md, Decisions
    /// log item 3 (structural elimination) for the audit that found this.
    /// Harmless if unused (a struct-less file, or one where nothing
    /// actually needs a mirror) -- Zig doesn't warn on an unused top-level
    /// `fn`. Called from all three top-level emission entry points
    /// (`emitFile`'s single-file path, and both halves of `--split-files`'
    /// per-module-file / root-stem-file paths) -- each is a separate output
    /// file with its own preamble, so each needs its own copy of these two
    /// tiny helpers (confirmed by a real "use of undeclared identifier"
    /// build error the first time this only lived in `emitFile`, never
    /// reached by dcps.idl's own `--split-files` generation).
    /// Whether a struct a callback takes needs a C-ABI mirror
    /// (`structCApiLayoutDiffers`, decided before its `emitStruct`), so the
    /// mirror helpers must be emitted without --zig-generate-c-api too.
    fn callbackMirrorsNeeded(self: *Generator) bool {
        if (self.callback_unions.count() != 0) return true;
        var it = self.callback_structs.keyIterator();
        while (it.next()) |s| {
            if (structCApiLayoutDiffers(s.*)) return true;
        }
        return false;
    }

    fn emitCApiMirrorPreamble(self: *Generator) !void {
        if (!self.opts.zig_generate_c_api and !self.callbackMirrorsNeeded()) return;
        try self.write(
            \\fn zidlCAbiDupeCStr(s: []const u8) ?[*:0]const u8 {
            \\    const buf = zidlCAbiFreeAllocator().allocSentinel(u8, s.len, 0) catch return null;
            \\    @memcpy(buf, s);
            \\    return buf.ptr;
            \\}
            \\fn zidlCAbiFreeCStr(p: ?[*:0]const u8) void {
            \\    const ptr = p orelse return;
            \\    zidlCAbiFreeAllocator().free(std.mem.span(ptr));
            \\}
            \\fn zidlCAbiDupeWStr(s: []const u16) ?[*:0]const u16 {
            \\    const buf = zidlCAbiFreeAllocator().allocSentinel(u16, s.len, 0) catch return null;
            \\    @memcpy(buf, s);
            \\    return buf.ptr;
            \\}
            \\fn zidlCAbiFreeWStr(p: ?[*:0]const u16) void {
            \\    const ptr = p orelse return;
            \\    zidlCAbiFreeAllocator().free(std.mem.span(ptr));
            \\}
            \\/// A sequence of mirrors (`src`) as a sequence of `Native`'s elements.
            \\fn zidlCAbiSeqFrom(comptime Native: type, src: anytype, comptime from: anytype) Native {
            \\    var out: Native = .{};
            \\    const buf = src._buffer orelse return out;
            \\    if (src._length == 0) return out;
            \\    const E = @typeInfo(@typeInfo(@FieldType(Native, "_buffer")).optional.child).pointer.child;
            \\    const elems = zidlCAbiFreeAllocator().alloc(E, src._length) catch return out;
            \\    for (elems, buf[0..src._length]) |*o, *i| o.* = from(i);
            \\    out = .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\    return out;
            \\}
            \\/// A sequence (`src`) as a `Mirror` sequence of its elements' mirrors.
            \\fn zidlCAbiSeqTo(comptime Mirror: type, src: anytype, comptime to: anytype) Mirror {
            \\    var out: Mirror = .{};
            \\    const buf = src._buffer orelse return out;
            \\    if (src._length == 0) return out;
            \\    const E = @typeInfo(@typeInfo(@FieldType(Mirror, "_buffer")).optional.child).pointer.child;
            \\    const elems = zidlCAbiFreeAllocator().alloc(E, src._length) catch return out;
            \\    for (elems, buf[0..src._length]) |*o, *i| {
            \\        o.* = .{};
            \\        to(i, o);
            \\    }
            \\    out = .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\    return out;
            \\}
            \\/// The native value of interface handle `h`: provider `P`'s nil for
            \\/// NULL, as for a NULL parameter.
            \\fn zidlCAbiUnbox(comptime P: type, comptime I: type, h: ?*anyopaque) I {
            \\    const handle = h orelse return P.nil(I);
            \\    if (@hasDecl(I, "CAbiViews")) return zidl_bindings.unboxAsView(I, handle);
            \\    return zidl_bindings.unboxAs(I, handle);
            \\}
            \\/// The C handle of interface value `v`: NULL for the provider's nil.
            \\fn zidlCAbiHandle(v: anytype) ?*anyopaque {
            \\    if (v.ptr == zidl_bindings.NIL_PTR) return null;
            \\    return v.vtable.get_c_abi_handle(v.ptr);
            \\}
            \\/// A sequence of C handles (`src`) as native sequence `Native`.
            \\fn zidlCAbiHandleSeqFrom(comptime Native: type, src: anytype, comptime P: type) Native {
            \\    var out: Native = .{};
            \\    const buf = src._buffer orelse return out;
            \\    if (src._length == 0) return out;
            \\    const I = @typeInfo(@typeInfo(@FieldType(Native, "_buffer")).optional.child).pointer.child;
            \\    const elems = zidlCAbiFreeAllocator().alloc(I, src._length) catch return out;
            \\    for (elems, buf[0..src._length]) |*o, h| o.* = zidlCAbiUnbox(P, I, h);
            \\    out = .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\    return out;
            \\}
            \\/// A native sequence of interfaces (`src`) as `Mirror`, a sequence of
            \\/// their C handles.
            \\fn zidlCAbiHandleSeqTo(comptime Mirror: type, src: anytype) Mirror {
            \\    var out: Mirror = .{};
            \\    const buf = src._buffer orelse return out;
            \\    if (src._length == 0) return out;
            \\    const elems = zidlCAbiFreeAllocator().alloc(?*anyopaque, src._length) catch return out;
            \\    for (elems, buf[0..src._length]) |*o, v| o.* = zidlCAbiHandle(v);
            \\    out = .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\    return out;
            \\}
            \\/// `zidlCAbiSeqFrom` for elements whose converter takes the provider.
            \\fn zidlCAbiSeqFromP(comptime Native: type, src: anytype, comptime P: type, comptime from: anytype) Native {
            \\    var out: Native = .{};
            \\    const buf = src._buffer orelse return out;
            \\    if (src._length == 0) return out;
            \\    const E = @typeInfo(@typeInfo(@FieldType(Native, "_buffer")).optional.child).pointer.child;
            \\    const elems = zidlCAbiFreeAllocator().alloc(E, src._length) catch return out;
            \\    for (elems, buf[0..src._length]) |*o, *i| o.* = from(P, i);
            \\    out = .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\    return out;
            \\}
            \\/// `zidlCAbiBoundedSeqFrom` for elements whose converter takes the
            \\/// provider.
            \\fn zidlCAbiBoundedSeqFromP(comptime Native: type, src: anytype, comptime P: type, comptime from: anytype) Native {
            \\    var out: Native = .{};
            \\    const buf = src._buffer orelse return out;
            \\    const n = @min(src._length, out.buf.len);
            \\    for (out.buf[0..n], buf[0..n]) |*o, *i| o.* = from(P, i);
            \\    out.len = n;
            \\    return out;
            \\}
            \\/// A deep copy of sequence `src` as a `Dst`, whose elements have
            \\/// `src`'s element type: an anonymous sequence is a type of its own on
            \\/// each side. Empty when memory runs out.
            \\fn zidlCAbiSeqClone(comptime Dst: type, src: anytype) Dst {
            \\    return zidlCAbiSeqTryClone(Dst, src) catch .{};
            \\}
            \\fn zidlCAbiSeqTryClone(comptime Dst: type, src: anytype) error{OutOfMemory}!Dst {
            \\    const buf = src._buffer orelse return .{};
            \\    if (src._length == 0) return .{};
            \\    const E = @typeInfo(@typeInfo(@FieldType(Dst, "_buffer")).optional.child).pointer.child;
            \\    const elems = try zidlCAbiCloneSlice(E, buf[0..src._length]);
            \\    return .{ ._maximum = src._length, ._length = src._length, ._buffer = elems.ptr, ._release = true };
            \\}
            \\/// A deep copy of `src`'s elements in a new buffer of `E`s; on failure,
            \\/// nothing is left allocated.
            \\fn zidlCAbiCloneSlice(comptime E: type, src: anytype) error{OutOfMemory}![]E {
            \\    const elems = try zidlCAbiFreeAllocator().alloc(E, src.len);
            \\    for (elems, src, 0..) |*o, *i, k| o.* = zidlCAbiCloneAs(E, i) catch |err| {
            \\        for (elems[0..k]) |*e| zidlCAbiDeinitValue(E, e);
            \\        zidlCAbiFreeAllocator().free(elems);
            \\        return err;
            \\    };
            \\    return elems;
            \\}
            \\/// A deep copy of `v` as a `D`: its own type, or, for an anonymous
            \\/// sequence, another holding the same elements.
            \\fn zidlCAbiCloneAs(comptime D: type, v: anytype) error{OutOfMemory}!D {
            \\    if (@TypeOf(v.*) == D) return zidlCAbiCloneValue(D, v);
            \\    return zidlCAbiSeqTryClone(D, v);
            \\}
            \\fn zidlCAbiCloneValue(comptime E: type, v: *const E) error{OutOfMemory}!E {
            \\    if (E == [*:0]const u8) return (try zidlCAbiFreeAllocator().dupeSentinel(u8, std.mem.span(v.*), 0)).ptr;
            \\    if (E == [*:0]const u16) return (try zidlCAbiFreeAllocator().dupeSentinel(u16, std.mem.span(v.*), 0)).ptr;
            \\    switch (@typeInfo(E)) {
            \\        .@"struct" => {
            \\            if (@hasDecl(E, "clone")) return v.clone(zidlCAbiFreeAllocator()) catch error.OutOfMemory;
            \\            if (@hasField(E, "_buffer") and @hasField(E, "_release")) return zidlCAbiSeqTryClone(E, v);
            \\            return v.*;
            \\        },
            \\        .array => |a| {
            \\            var out: E = undefined;
            \\            for (&out, v, 0..) |*o, *i, k| o.* = zidlCAbiCloneValue(a.child, i) catch |err| {
            \\                for (out[0..k]) |*e| zidlCAbiDeinitValue(a.child, e);
            \\                return err;
            \\            };
            \\            return out;
            \\        },
            \\        else => return v.*,
            \\    }
            \\}
            \\/// A bounded sequence's C value (`src`) as native `BoundedArray`
            \\/// `Native`, each element converted by `from` (null: copied). C holding
            \\/// more than the bound is invalid; the excess is dropped. Empty when
            \\/// memory runs out.
            \\fn zidlCAbiBoundedSeqFrom(comptime Native: type, src: anytype, comptime from: anytype) Native {
            \\    var out: Native = .{};
            \\    const buf = src._buffer orelse return out;
            \\    const n = @min(src._length, out.buf.len);
            \\    for (out.buf[0..n], buf[0..n], 0..) |*o, *i, k| {
            \\        if (@TypeOf(from) == @TypeOf(null)) {
            \\            o.* = zidlCAbiCloneAs(@TypeOf(o.*), i) catch {
            \\                for (out.buf[0..k]) |*e| zidlCAbiDeinitValue(@TypeOf(e.*), e);
            \\                return .{};
            \\            };
            \\        } else o.* = from(i);
            \\    }
            \\    out.len = n;
            \\    return out;
            \\}
            \\/// Native `BoundedArray` `src` as a C sequence `Mirror`, each element
            \\/// converted by `to` (null: copied). Empty when memory runs out.
            \\fn zidlCAbiBoundedSeqTo(comptime Mirror: type, src: anytype, comptime to: anytype) Mirror {
            \\    const E = @typeInfo(@typeInfo(@FieldType(Mirror, "_buffer")).optional.child).pointer.child;
            \\    if (src.len == 0) return .{};
            \\    const items = src.buf[0..src.len];
            \\    const elems = if (@TypeOf(to) == @TypeOf(null))
            \\        zidlCAbiCloneSlice(E, items) catch return .{}
            \\    else blk: {
            \\        const e = zidlCAbiFreeAllocator().alloc(E, items.len) catch return .{};
            \\        for (e, items) |*o, *i| {
            \\            o.* = .{};
            \\            to(i, o);
            \\        }
            \\        break :blk e;
            \\    };
            \\    const n: u32 = @intCast(items.len);
            \\    return .{ ._maximum = n, ._length = n, ._buffer = elems.ptr, ._release = true };
            \\}
            \\/// A bounded string's C value, `char[N + 1]` (or a wide one's,
            \\/// `uint16_t[N + 1]`), as native `BoundedArray` `Native`: up to its
            \\/// NUL, and at most the bound.
            \\fn zidlCAbiBoundedStrFrom(comptime Native: type, src: anytype) Native {
            \\    var out: Native = .{};
            \\    const n = std.mem.indexOfScalar(@TypeOf(src[0]), src[0..out.buf.len], 0) orelse out.buf.len;
            \\    @memcpy(out.buf[0..n], src[0..n]);
            \\    out.len = n;
            \\    return out;
            \\}
            \\/// Native bounded string `src` as C's NUL-terminated `char[N + 1]`.
            \\fn zidlCAbiBoundedStrTo(dst: anytype, src: anytype) void {
            \\    dst.* = @splat(0);
            \\    @memcpy(dst[0..src.len], src.buf[0..src.len]);
            \\}
            \\/// Frees what sequence `seq` owns, as `zidlCAbiSeqClone` made it.
            \\fn zidlCAbiSeqDeinit(seq: anytype) void {
            \\    if (seq._release) if (seq._buffer) |buf| {
            \\        for (buf[0..seq._length]) |*e| zidlCAbiDeinitValue(@TypeOf(e.*), e);
            \\        zidlCAbiFreeAllocator().free(buf[0..seq._maximum]);
            \\    };
            \\    seq.* = .{};
            \\}
            \\fn zidlCAbiDeinitValue(comptime E: type, v: *E) void {
            \\    if (E == [*:0]const u8) return zidlCAbiFreeAllocator().free(std.mem.span(v.*));
            \\    if (E == [*:0]const u16) return zidlCAbiFreeAllocator().free(std.mem.span(v.*));
            \\    switch (@typeInfo(E)) {
            \\        .@"struct" => if (@hasDecl(E, "keys") and @hasDecl(E, "values")) zidl_bindings.deinitOwned(v, zidlCAbiFreeAllocator()) else if (@hasDecl(E, "deinit")) v.deinit(zidlCAbiFreeAllocator()) else if (@hasField(E, "_buffer") and @hasField(E, "_release")) zidlCAbiSeqDeinit(v),
            \\        .array => for (v) |*e| zidlCAbiDeinitValue(@TypeOf(e.*), e),
            \\        else => {},
            \\    }
            \\}
            \\/// Frees a sequence of mirrors that owns its buffer.
            \\fn zidlCAbiSeqFree(seq: anytype, comptime free: anytype) void {
            \\    if (seq._release) if (seq._buffer) |buf| {
            \\        for (buf[0..seq._length]) |*e| free(e);
            \\        zidlCAbiFreeAllocator().free(buf[0..seq._maximum]);
            \\    };
            \\    seq.* = .{};
            \\}
            \\
        );
        // CDR-backed frees share its registered allocator and require libzidl_cdr.
        // Keep that native link dependency opt-in for generated C API consumers.
        if (self.opts.zig_generate_c_api_cdr_allocator) {
            try self.write(
                \\extern fn zidl_cdr_get_allocator() callconv(.c) ?*const zidl_bindings.ZidlAllocator;
                \\fn zidlCAbiFreeAllocator() std.mem.Allocator {
                \\    if (zidl_cdr_get_allocator()) |za| return zidl_bindings.toAllocator(za);
                \\    return std.heap.c_allocator;
                \\}
                \\
                \\
            );
        } else {
            try self.write(
                \\fn zidlCAbiFreeAllocator() std.mem.Allocator {
                \\    return std.heap.c_allocator;
                \\}
                \\
                \\
            );
        }
    }

    // ── Item / declaration emission ───────────────────────────────────────────

    fn emitItems(self: *Generator, items: []const ir.ModuleItem) anyerror!void {
        // Each module scope collects its own interfaces' C-API helpers; a
        // nested module's are its own, exported by its own `exportCAbi`.
        const outer = self.cabi_helpers;
        self.cabi_helpers = .empty;
        defer {
            for (self.cabi_helpers.items) |h| self.alloc.free(h);
            self.cabi_helpers.deinit(self.alloc);
            self.cabi_helpers = outer;
        }
        for (items) |item| {
            switch (item) {
                .module => |m| try self.emitModule(m),
                .type_decl => |td| try self.emitTypeDecl(td),
                .const_ => |c| try self.emitConst(c),
            }
        }
        try self.emitModuleCApiExport();
    }

    /// With --zig-generate-c-api: a module scope's `exportCAbi`, which
    /// exports the C functions of every interface declared directly in it.
    /// The provider calls it once per module, from a `comptime` block, with
    /// a type supplying what only the provider knows (see
    /// docs/design/c-abi-provider.md):
    ///   - `pub fn nil(comptime I: type) I`: its nil value of each interface
    ///     type these functions take or return, whose `.ptr` is
    ///     `zidl_bindings.NIL_PTR`. A NULL handle coming in becomes that nil,
    ///     and a nil going out becomes NULL.
    ///   - `pub fn constructors(comptime I: type) type`, when the module has
    ///     a `@standalone` interface with `@constructor`s: a type declaring
    ///     each as `pub fn <name>(alloc: std.mem.Allocator, ...) !I`.
    ///   - `pub fn statics(comptime I: type) type`, when the module has an
    ///     interface with `@static` operations: a type declaring each as
    ///     `pub fn <name>(...) R`, with the operation's own parameters and
    ///     result (see docs/design/static-operations.md).
    fn emitModuleCApiExport(self: *Generator) anyerror!void {
        if (self.cabi_helpers.items.len == 0) return;
        try self.ind();
        try self.write("/// Exports this module's C API. Call once, from a `comptime` block, with a\n");
        try self.ind();
        try self.write("/// type declaring `pub fn nil(comptime I: type) I` (the provider's nil value of\n");
        try self.ind();
        try self.write("/// each interface type: NULL handles coming in become it, and it goes out as\n");
        try self.ind();
        try self.write("/// NULL) and, for `@standalone` interfaces, `pub fn constructors(comptime I:\n");
        try self.ind();
        try self.write("/// type) type` (each `@constructor` as `pub fn <name>(alloc: std.mem.Allocator,\n");
        try self.ind();
        try self.write("/// ...) !I`), and for interfaces with `@static` operations, `pub fn\n");
        try self.ind();
        try self.write("/// statics(comptime I: type) type` (each as `pub fn <name>(...) R`). See zidl's\n");
        try self.ind();
        try self.write("/// docs/design/c-abi-provider.md.\n");
        try self.ind();
        try self.write("pub fn exportCAbi(comptime _Provider: type) void {\n");
        try self.ind();
        try self.write("    if (!@hasDecl(_Provider, \"nil\")) @compileError(\"exportCAbi: the provider must declare `pub fn nil(comptime I: type) I`\");\n");
        for (self.cabi_helpers.items) |h| {
            try self.ind();
            try self.print("    {s}(_Provider);\n", .{h});
        }
        try self.ind();
        try self.write("}\n");
    }

    fn emitModule(self: *Generator, m: *const ir.Module) anyerror!void {
        if (m.items.len == 0) return;
        try self.ind();
        try self.print("pub const {s} = struct {{\n", .{m.name});
        self.depth += 1;
        try self.emitItems(m.items);
        self.depth -= 1;
        try self.ind();
        try self.print("}}; // {s}\n\n", .{m.name});
    }

    fn emitTypeDecl(self: *Generator, td: ir.TypeDecl) anyerror!void {
        switch (td) {
            .struct_ => |s| try self.emitStruct(s),
            .union_ => |u| try self.emitUnion(u),
            .enum_ => |e| try self.emitEnum(e),
            .typedef => |t| try self.emitTypedef(t),
            .bitmask => |bm| try self.emitBitmask(bm),
            .bitset => |bs| try self.emitBitset(bs),
            .native => |n| try self.emitNative(n),
            .exception => |e| try self.emitException(e),
            .interface => |iface| try self.emitInterface(iface),
        }
    }

    // ── Struct ────────────────────────────────────────────────────────────────

    fn checkAbiLayout(self: *Generator, root: ir.TypeDecl) !void {
        @import("codec_validation.zig").validateZigAbiLayout(self.alloc, root) catch |err| {
            if (err == error.UnsupportedZigCAbiBitset) {
                if (self.opts.diagnostic) |writer| try writer.print(
                    "Zig: '{s}' exposes a bitset through the C ABI. Use an explicitly sized integer at this boundary.",
                    .{ir.typeDeclQualifiedName(root)},
                );
            }
            return err;
        };
    }

    fn checkNames(self: *Generator, s: *const ir.Struct, names: []const []const u8, kind: []const u8) !void {
        try self.opts.checkMemberNames("Zig", s, names, kind, error.GeneratedNameCollision);
    }

    fn emitStruct(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{"default"}, "initializer");
        try self.checkExternalSupport(s.qualified_name, s.members);
        if (s.base != null) try self.checkNames(s, &.{"_base"}, "base field");
        if (self.opts.zig_generate_authoring) {
            try self.opts.checkMemberNames("Zig", s, &.{ "toml_fields", "tomlSpec", "decodeToml", "decodeTomlFrom" }, "TOML declaration", error.TomlGeneratedNameCollision);
        }
        const pfx = self.opts.type_prefix;
        const type_start = self.out.items.len;
        try self.ind();
        const kw: []const u8 = if (structIsCExternCompatible(s)) "extern struct" else "struct";
        try self.print("pub const {s}{s} = {s} {{\n", .{ pfx, s.name, kw });
        if (s.base) |base| {
            // Zig has no struct inheritance — embed the base as a named field.
            const base_zig = try self.qualNameToZig(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_zig);
            try self.ind();
            try self.print("    _base: {s} = .{{}},\n", .{base_zig});
        }
        for (s.members, 0..) |m, index| {
            if (memberHasBorrowedStringDefault(m)) {
                try self.emitBorrowedDefaultField(s, m, index);
            } else if (m.annotations.is_external) {
                try self.emitExternalField(m);
            } else try self.emitField(m.name, m.type_ref, m.dimensions, m.annotations.is_optional, memberDefault(m));
        }
        if (self.plRetainsUnknown(s)) {
            try self.opts.checkMemberNames("Zig", s, &.{"unknown_params"}, "retained parameter field", error.PlRetainUnknownFieldCollision);
            try self.ind();
            try self.write("    /// PL_CDR parameters with no member here, kept verbatim by\n");
            try self.ind();
            try self.write("    /// `deserializeFromPlCdr` and replayed by `serializePlCdr` (@pl_retain_unknown).\n");
            try self.ind();
            try self.write("    /// Owned; freed by `deinit`.\n");
            try self.ind();
            try self.write("    unknown_params: []zidl_cdr.RawParam = &.{},\n");
        }
        // A stable named literal distinguishes untouched borrowed defaults from
        // allocated decoded/cloned strings without changing the value layout.
        for (s.members, 0..) |m, index| {
            if (!memberHasBorrowedStringDefault(m)) continue;
            const name = try self.defaultLiteralName(s, index);
            defer self.alloc.free(name);
            const mapped = try self.typeRefToZig(m.type_ref);
            defer self.alloc.free(mapped);
            const initial = try self.formatDefaultValueZig(memberDefault(m).?, m.type_ref);
            defer self.alloc.free(initial);
            try self.ind();
            try self.print("    const {s}: {s} = {s};\n", .{ name, mapped, initial });
        }
        // default() is always emitted; it relies only on field defaults, not CDR support.
        try self.ind();
        try self.print("\n    pub fn default() @This() {{\n", .{});
        try self.ind();
        try self.print("        return .{{}};\n", .{});
        try self.ind();
        try self.print("    }}\n", .{});
        // Emit serialize fns when full typesupport is requested, or when
        // --zig-pl-cdr is set (PL_CDR fns are part of the struct, not TypeSupport).
        if (!self.opts.no_typesupport or self.opts.pl_cdr) {
            try self.emitStructSerializeFns(s);
            if (self.viewsEnabledZig()) {
                try self.emitStructView(s);
                try self.emitStructBuilder(s);
            }
        } else if (self.structNeedsCleanup(s)) {
            // deinit/clone are lifecycle operations, not CDR typesupport — a
            // struct with heap-owning sequence (or, under
            // --zig-generate-toml-config, string) fields needs them regardless
            // of whether wire (de)serialization was also requested.
            try self.write("\n");
            try self.emitStructDeinitFn(s);
            try self.write("\n");
            try self.emitStructCloneFn(s);
        }
        if (!self.opts.no_typeobject_support) {
            try self.emitStructTypeObjectConsts(s);
        }
        if (self.opts.zig_generate_toml_config) {
            try self.write("\n");
            try self.emitStructApplyTomlFn(s);
        }
        if (self.opts.zig_generate_authoring) {
            try self.emitStructStrictToml(s);
        }
        try self.flushTryConstructReads();
        try self.ind();
        for (s.members) |m| if (m.annotations.is_external) break try self.explicitErrorSets(type_start);
        try self.print("}}; // {s}{s}\n\n", .{ pfx, s.name });
        const export_free = self.opts.zig_generate_c_api and (self.structNeedsCleanup(s) or structHasBinary128Sequence(s));
        const mirror = (self.opts.zig_generate_c_api or self.callback_structs.contains(s)) and structCApiLayoutDiffers(s);
        if (export_free or mirror) try self.checkAbiLayout(.{ .struct_ = @constCast(s) });
        if (export_free) {
            try self.emitStructCApiFree(s);
        }
        if (mirror) {
            try self.emitStructCApiMirror(s);
        }
    }

    // ── Union ─────────────────────────────────────────────────────────────────

    fn emitUnion(self: *Generator, u: *const ir.Union) !void {
        try self.checkExternalSupport(u.qualified_name, u.cases);
        const disc_zig = try self.typeRefToZig(u.discriminant);
        defer self.alloc.free(disc_zig);
        const disc_default = try self.defaultForTypeRef(u.discriminant);
        defer self.alloc.free(disc_default);

        const pfx = self.opts.type_prefix;
        const type_start = self.out.items.len;
        try self.ind();
        try self.print("pub const {s}{s} = struct {{\n", .{ pfx, u.name });

        // Discriminant field.
        try self.ind();
        try self.print("    _d: {s} = {s},\n", .{ disc_zig, disc_default });

        // Anonymous union field.  Access is undefined unless discriminant is set.
        try self.ind();
        try self.write("    _u: union {\n");
        for (u.cases) |cas| {
            if (cas.annotations.is_external) {
                const pointee = try self.externalPointee(cas.type_ref, cas.dimensions);
                defer self.alloc.free(pointee);
                try self.ind();
                try self.print("        {s}: ?*{s},\n", .{ cas.name, pointee });
                continue;
            }
            const case_zig = try self.typeRefToZig(cas.type_ref);
            defer self.alloc.free(case_zig);
            try self.ind();
            if (cas.dimensions.len > 0) {
                const arr_type = try self.makeArrayType(case_zig, cas.dimensions);
                defer self.alloc.free(arr_type);
                try self.print("        {s}: {s},\n", .{ cas.name, arr_type });
            } else {
                try self.print("        {s}: {s},\n", .{ cas.name, case_zig });
            }
        }
        try self.ind();
        try self.print("    }} = switch (@as({s}, {s})) {{\n", .{ disc_zig, disc_default });
        var has_default = false;
        for (u.cases) |cas| {
            if (isDefaultUnionCase(cas)) {
                has_default = true;
                try self.write("        else");
            } else {
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "        ");
            }
            const initial = if (cas.annotations.is_external) try self.alloc.dupe(u8, "null") else try self.defaultForArrayRef(cas.type_ref, cas.dimensions);
            defer self.alloc.free(initial);
            try self.print(" => .{{ .{s} = {s} }},\n", .{ cas.name, initial });
        }
        if (!has_default and !unionLabelsExhaustive(u)) try self.write("        else => undefined,\n");
        try self.write("    },\n");

        if (!self.opts.no_typesupport) {
            try self.emitUnionCdr(u);
        }
        if (self.unionNeedsCleanup(u)) {
            // Lifecycle operations, not CDR typesupport -- generated
            // regardless of whether wire (de)serialization was also
            // requested, matching emitStruct's structNeedsCleanup gating.
            try self.write("\n");
            try self.emitUnionDeinitFn(u);
            try self.write("\n");
            try self.emitUnionCloneFn(u);
        }

        try self.flushTryConstructReads();
        try self.ind();
        for (u.cases) |cas| if (cas.annotations.is_external) break try self.explicitErrorSets(type_start);
        try self.print("}}; // {s}{s}\n\n", .{ pfx, u.name });
        // No Zig union has C's layout: every one crossing the C ABI does so
        // as a mirror.
        if (self.opts.zig_generate_c_api or self.callback_unions.contains(u)) {
            try self.checkAbiLayout(.{ .union_ = @constCast(u) });
            try self.emitUnionCApiMirror(u);
        }
    }

    /// Read a union case's value into a fresh local, then adopt it via a
    /// whole-union-literal assignment (`out._u = .{ .case = _tmp };`) rather
    /// than a direct field write (`out._u.case = ...;`).
    ///
    /// Zig's plain (non-`enum`-tagged) union still carries a hidden active-
    /// field tag in safety-checked builds, and a direct `place.field = v;`
    /// assignment asserts the write is *to the field already active* rather
    /// than switching to it -- it panics ("invalid enum value" while
    /// formatting the mismatch, since `out._u` starts `undefined`, i.e. its
    /// hidden tag is poisoned, not just wrong) the moment `deserializeInto`
    /// writes a case that doesn't already happen to be the union's zero-value
    /// default. Reassigning the whole union via a `.{ .case = value }`
    /// literal is what actually switches the active field safely. This
    /// affects every generated Zig union, not just ones with owning cases --
    /// discovered here only because a real deserialize was finally run
    /// against one (no prior test did).
    fn emitUnionCaseDeserializeAssign(self: *Generator, out_expr: []const u8, cas: ir.UnionCase, extra: []const u8) anyerror!void {
        if (cas.annotations.is_external) {
            // Read into an allocation the case takes once the read succeeds.
            const case_type = try std.fmt.allocPrint(self.alloc, "@FieldType(@TypeOf({s}._u), \"{s}\")", .{ out_expr, cas.name });
            defer self.alloc.free(case_type);
            const pointee = try self.externalPointeeOf(case_type);
            defer self.alloc.free(pointee);
            const initial = try self.defaultForArrayRef(cas.type_ref, cas.dimensions);
            defer self.alloc.free(initial);
            // A block of its own: the cleanups below end once `out` owns
            // `_tmp`, so a later failure frees it only through `out`.
            try self.ind();
            try self.print("{s}{{\n", .{extra});
            try self.ind();
            try self.print("{s}const _tmp = try allocator.create({s});\n", .{ extra, pointee });
            try self.ind();
            try self.print("{s}errdefer allocator.destroy(_tmp);\n", .{extra});
            try self.ind();
            try self.print("{s}_tmp.* = {s};\n", .{ extra, initial });
            if (self.typeOwnsHeap(cas.type_ref)) {
                try self.ind();
                try self.print("{s}errdefer zidl_bindings.deinitOwned(_tmp, allocator);\n", .{extra});
            }
            try self.emitContainedRead(cas.type_ref, cas.dimensions, "_tmp.*", extra, cas.annotations.try_construct, .{ .default = initial });
            try self.ind();
            try self.print("{s}{s}._u = .{{ .{s} = _tmp }};\n", .{ extra, out_expr, cas.name });
            try self.ind();
            try self.print("{s}}}\n", .{extra});
            return;
        }
        // An anonymous sequence or map is spelled as a struct literal, and
        // each spelling is a type of its own: the local takes the case's.
        const tmp_type = switch (cas.type_ref) {
            .sequence, .map => try std.fmt.allocPrint(self.alloc, "@FieldType(@TypeOf({s}._u), \"{s}\")", .{ out_expr, cas.name }),
            else => blk: {
                const case_zig = try self.typeRefToZig(cas.type_ref);
                defer self.alloc.free(case_zig);
                break :blk if (cas.dimensions.len > 0)
                    try self.makeArrayType(case_zig, cas.dimensions)
                else
                    try self.alloc.dupe(u8, case_zig);
            },
        };
        defer self.alloc.free(tmp_type);
        // A case that owns memory starts at its default: a struct case frees
        // what it holds when its own decode fails.
        const initial = if (self.typeOwnsHeap(cas.type_ref)) try self.defaultForArrayRef(cas.type_ref, cas.dimensions) else try self.alloc.dupe(u8, "undefined");
        defer self.alloc.free(initial);
        try self.ind();
        try self.print("{s}var _tmp: {s} = {s};\n", .{ extra, tmp_type, initial });
        const case_default = try self.defaultForArrayRef(cas.type_ref, cas.dimensions);
        defer self.alloc.free(case_default);
        try self.emitContainedRead(cas.type_ref, cas.dimensions, "_tmp", extra, cas.annotations.try_construct, .{ .default = case_default });
        try self.ind();
        try self.print("{s}{s}._u = .{{ .{s} = _tmp }};\n", .{ extra, out_expr, cas.name });
    }

    /// Exact-extent admission is opt-in; ordinary DDS evolution decoding keeps
    /// its omitted-member defaults. A local reader preserves caller state on error.
    fn emitValidatedRead(self: *Generator, owns: bool) !void {
        try self.write("    pub fn deserializeValidated(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {\n        var _reader = reader.*;\n        _reader.strict_validation = true;\n        try @This().deserializeInto(out, &_reader, allocator);\n");
        if (owns) try self.write("        errdefer out.deinit(allocator);\n");
        try self.write("        if (_reader.pos != _reader.data.len) return error.TrailingBytes;\n        _reader.strict_validation = reader.strict_validation;\n        reader.* = _reader;\n    }\n");
    }

    /// The selected case of a mutable union, as its member.
    fn emitMutableUnionCaseWrite(self: *Generator, cas: ir.UnionCase, member_id: u32, access: []const u8) anyerror!void {
        try self.ind();
        try self.print("                const _em_case = try writer.beginMember({d}, false, {s});\n", .{ member_id, lcLiteral(lcForTypeRef(cas.type_ref, cas.dimensions)) });
        if (cas.dimensions.len > 0) {
            try self.emitWriteArray(cas.type_ref, access, cas.dimensions, "                ", 0);
        } else {
            try self.emitWriteForTypeRef(cas.type_ref, access, "                ");
        }
        try self.ind();
        try self.write("                try writer.finishMember(_em_case);\n");
    }

    fn emitUnionCdr(self: *Generator, u: *const ir.Union) anyerror!void {
        const ext = u.annotations.extensibility;
        const mutable = ext == .mutable;
        const appendable = ext == .appendable; // strictly @appendable only

        const needs_alloc = blk: {
            for (u.cases) |cas| {
                if (memberNeedsAllocator(cas)) break :blk true;
            }
            break :blk false;
        };

        // has_key constant (discriminant is implicit key but not annotated, so false by default)
        try self.write("\n");
        try self.ind();
        try self.write("    pub const has_key = false;\n");

        // Preserve the declaration index for the unresolved-IR fallback too;
        // a default label has the same member identity rules as any other arm.
        const default_case_index: ?usize = blk: {
            for (u.cases, 0..) |cas, idx| {
                if (isDefaultUnionCase(cas)) break :blk idx;
            }
            break :blk null;
        };
        const default_case: ?ir.UnionCase = if (default_case_index) |idx| u.cases[idx] else null;

        try self.emitCanonicalUnion(u, default_case);
        try self.emitValidatedRead(self.unionNeedsCleanup(u));

        // ── serialize ────────────────────────────────────────────────────────
        try self.write("\n");
        try self.ind();
        try self.write("    pub fn serialize(writer: anytype, value: @This()) !void {\n");

        if (mutable) {
            // @mutable union: the discriminator as member 0, then the selected
            // case (XTypes 1.3 §7.4.3.5.3 rules 27 and 28).
            try self.ind();
            try self.write("        const _mutable = try writer.beginMutable();\n");
            try self.ind();
            try self.print("        const _em_disc = try writer.beginMember(0, true, {s});\n", .{lcLiteral(lcForTypeRef(u.discriminant, &.{}))});
            try self.emitDiscWriteZig(u.discriminant, "value._d", "        ");
            try self.ind();
            try self.write("        try writer.finishMember(_em_disc);\n");
            // Case value uses the normalized IR member identity.
            try self.ind();
            try self.write("        switch (value._d) {\n");
            for (u.cases, 0..) |cas, cas_idx| {
                if (isDefaultUnionCase(cas)) continue;
                const case_member_id: u32 = cas.annotations.memberId(@intCast(cas_idx + 1));
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
                try self.write(" => {\n");
                const access = try self.caseValueAccess(cas);
                defer self.alloc.free(access);
                try self.emitMutableUnionCaseWrite(cas, case_member_id, access);
                try self.ind();
                try self.write("            },\n");
            }
            if (default_case) |dc| {
                const dc_member_id: u32 = dc.annotations.memberId(@intCast(default_case_index.? + 1));
                const dc_access = try self.caseValueAccess(dc);
                defer self.alloc.free(dc_access);
                try self.ind();
                try self.write("            else => {\n");
                try self.emitMutableUnionCaseWrite(dc, dc_member_id, dc_access);
                try self.ind();
                try self.write("            },\n");
            } else if (!unionLabelsExhaustive(u)) {
                try self.ind();
                try self.write("            else => {},\n");
            }
            try self.ind();
            try self.write("        }\n");
            try self.ind();
            try self.write("        try writer.finishMutable(_mutable);\n");
        } else {
            if (appendable) {
                try self.ind();
                try self.write("        const _dh = try writer.reserveDheaderMaybe();\n");
            }
            // Write discriminant
            try self.emitDiscWriteZig(u.discriminant, "value._d", "        ");
            // Switch on discriminant
            try self.ind();
            try self.write("        switch (value._d) {\n");
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) continue; // emit as else arm
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
                try self.write(" => {\n");
                if (cas.dimensions.len > 0) {
                    const access = try self.caseValueAccess(cas);
                    defer self.alloc.free(access);
                    try self.emitWriteArray(cas.type_ref, access, cas.dimensions, "            ", 0);
                } else {
                    const access = try self.caseValueAccess(cas);
                    defer self.alloc.free(access);
                    try self.emitWriteForTypeRef(cas.type_ref, access, "            ");
                }
                try self.ind();
                try self.write("            },\n");
            }
            if (default_case) |dc| {
                try self.ind();
                try self.write("            else => {\n");
                if (dc.dimensions.len > 0) {
                    const access = try self.caseValueAccess(dc);
                    defer self.alloc.free(access);
                    try self.emitWriteArray(dc.type_ref, access, dc.dimensions, "                ", 0);
                } else {
                    const access = try self.caseValueAccess(dc);
                    defer self.alloc.free(access);
                    try self.emitWriteForTypeRef(dc.type_ref, access, "                ");
                }
                try self.ind();
                try self.write("            },\n");
            } else if (!unionLabelsExhaustive(u)) {
                try self.ind();
                try self.write("            else => {},\n");
            }
            try self.ind();
            try self.write("        }\n");
            if (appendable) {
                try self.ind();
                try self.write("        try writer.patchDheaderMaybeChecked(_dh);\n");
            }
        }
        try self.ind();
        try self.write("    }\n");

        // ── deserializeInto ──────────────────────────────────────────────────
        const union_has_deinit = self.unionNeedsCleanup(u);
        try self.write("\n");
        try self.ind();
        try self.write("    pub fn deserializeInto(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {\n");
        if (union_has_deinit) {
            // A plain unconditional `errdefer out.deinit(allocator)` (as the
            // struct backend uses) is unsafe here in TWO ways specific to
            // unions, both caught on review:
            //
            // 1. A union's payload storage (`_u`) has no per-field safe
            //    default the way struct members do -- see `emitUnion`'s
            //    `_u: union {...} = undefined`. If `out._d`'s own *default*
            //    happens to select a heap-owning case (e.g. `union U
            //    switch(long) { case 0: string s; ... }`, whose default
            //    discriminant 0 IS the owning case), an unconditional
            //    errdefer fires on ANY early failure -- reading the
            //    DHEADER, the discriminant itself, or a case's own payload
            //    -- none of which published anything to `out` -- and
            //    `deinit()` would free that undefined memory.
            // 2. For the `@mutable` EMHEADER loop, `errdefer` is
            //    block-scoped: one registered inside a loop iteration does
            //    NOT carry over to protect a *later* iteration once the
            //    current one exits normally (verified against upstream Zig
            //    semantics) -- so per-case-arm registration inside the loop
            //    would silently stop protecting a payload published in an
            //    earlier iteration against a later, unrelated iteration's
            //    failure.
            //
            // Fix for both: register ONE `errdefer` at function scope (so it
            // stays armed across every loop iteration, per point 2), guarded
            // by a `_published` flag that starts false and is set true only
            // once a case arm has actually committed both `out._u` and
            // `out._d` together (per point 1) -- so it is a no-op until
            // there is a real, fully-consistent payload for it to protect,
            // and (via `deinit()`'s own idempotency, see the struct
            // backend's matching fix) safe to leave armed across every
            // subsequent iteration once that happens.
            try self.ind();
            try self.write("        var _published = false;\n");
            try self.ind();
            try self.write("        errdefer if (_published) out.deinit(allocator);\n");
        } else if (!needs_alloc) {
            try self.ind();
            try self.write("        _ = allocator;\n");
        }

        // The discriminant itself is decoded into a local `_d` rather than
        // via `emitDiscReadZig(..., "out._d", ...)` directly, and `out._d`
        // is committed to `_d` ONLY in the same statement group that
        // assigns `out._u` (immediately followed by `_published = true`,
        // above): a heap-owning case's payload is decoded into a local
        // `_tmp` and only assigned to `out._u` on success, so writing the
        // new discriminant (or flipping `_published`) any earlier would let
        // a mid-case decode failure publish a discriminant with no matching
        // payload behind it.
        const disc_zig = try self.typeRefToZig(u.discriminant);
        defer self.alloc.free(disc_zig);

        if (mutable) {
            // A mutable union's discriminator precedes its selected payload
            // (XTypes 1.3 section 7.4.1.2.3). Dispatch payloads by member ID;
            // unknown parameters are never interpreted as the selected arm.
            const disc_default = try self.defaultForTypeRef(u.discriminant);
            defer self.alloc.free(disc_default);
            try self.ind();
            try self.print("        var _d: {s} = {s};\n", .{ disc_zig, disc_default });
            try self.write("        var _saw_disc = false;\n        var _saw_case = false;\n");
            try self.emitMutableReadOpen();
            try self.emitMutableMemberLoop();
            try self.ind();
            try self.write("            switch (_emh.member_id) {\n                0 => {\n                    if (_saw_disc) return error.DuplicateMember;\n");
            try self.emitDiscReadZig(u.discriminant, "_d", "                    ", u.discriminant_try_construct);
            try self.write("                    _saw_disc = true;\n                    if (!reader.memberFullyRead()) return error.InvalidMemberLength;\n                },\n");
            for (u.cases, 0..) |cas, cas_idx| {
                try self.ind();
                try self.print("                {d} => {{\n", .{cas.annotations.memberId(@intCast(cas_idx + 1))});
                try self.write("                    if (!_saw_disc) return error.InvalidUnionOrder;\n                    if (_saw_case) return error.DuplicateMember;\n                    switch (_d) {\n");
                if (isDefaultUnionCase(cas)) {
                    // Explicit discriminant labels cannot select the default.
                    for (u.cases) |other| {
                        if (isDefaultUnionCase(other)) continue;
                        try self.emitZigUnionCaseArmPattern(u.discriminant, other, "                        ");
                        try self.write(" => return error.InvalidUnionMember,\n");
                    }
                    try self.write("                        else => {},\n");
                } else {
                    try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "                        ");
                    try self.write(" => {},\n");
                    if (!booleanLabelsExhaustive(u.discriminant, &.{cas})) try self.write("                        else => return error.InvalidUnionMember,\n");
                }
                try self.write("                    }\n");
                try self.emitUnionCaseDeserializeAssign("out", cas, "                    ");
                try self.ind();
                try self.write("                    out._d = _d;\n                    _saw_case = true;\n");
                if (union_has_deinit) {
                    try self.ind();
                    try self.write("                    _published = true;\n");
                }
                try self.write("                    if (!reader.memberFullyRead()) return error.InvalidMemberLength;\n                },\n");
            }
            try self.ind();
            try self.write("                else => {\n                    if (_emh.must_understand) return error.UnknownMustUnderstand;\n                },\n            }\n        }\n        if (!_saw_disc) return error.MissingDiscriminator;\n        if (!_saw_case) {\n            switch (_d) {\n");
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) continue;
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "                ");
                try self.write(" => {\n                    if (reader.strict_validation) return error.MissingUnionMember;\n");
                const initial = try self.caseDefaultValue(cas);
                defer self.alloc.free(initial);
                try self.print("                    out._u = .{{ .{s} = {s} }}; out._d = _d;\n                }},\n", .{ cas.name, initial });
            }
            if (default_case) |cas| {
                const initial = try self.caseDefaultValue(cas);
                defer self.alloc.free(initial);
                try self.print("                else => {{ if (reader.strict_validation) return error.MissingUnionMember; out._u = .{{ .{s} = {s} }}; out._d = _d; }},\n", .{ cas.name, initial });
            } else if (!unionLabelsExhaustive(u)) {
                try self.write("                else => out._d = _d,\n");
            }
            try self.write("            }\n        }\n");
        } else {
            if (appendable) {
                try self.emitReaderWindow("        ", "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
            }
            // Read discriminant into a local -- unconditionally overwritten
            // (or the function returns on error) before ever being read, so
            // `undefined` is fine here (unlike the @mutable loop above).
            try self.ind();
            try self.print("        var _d: {s} = undefined;\n", .{disc_zig});
            try self.emitDiscReadZig(u.discriminant, "_d", "        ", u.discriminant_try_construct);
            // Switch on discriminant
            try self.ind();
            try self.write("        switch (_d) {\n");
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) continue; // handled as else
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
                try self.write(" => {\n");
                try self.emitUnionCaseDeserializeAssign("out", cas, "                ");
                if (union_has_deinit) {
                    try self.ind();
                    try self.write("                _published = true;\n");
                }
                try self.ind();
                try self.write("            },\n");
            }
            if (default_case) |dc| {
                try self.ind();
                try self.write("            else => {\n");
                try self.emitUnionCaseDeserializeAssign("out", dc, "                ");
                if (union_has_deinit) {
                    try self.ind();
                    try self.write("                _published = true;\n");
                }
                try self.ind();
                try self.write("            },\n");
            } else if (!unionLabelsExhaustive(u)) {
                try self.ind();
                try self.write("            else => {},\n");
            }
            try self.ind();
            try self.write("        }\n");
            try self.ind();
            try self.write("        out._d = _d;\n");
        }
        try self.ind();
        try self.write("    }\n");

        // ── skip ──────────────────────────────────────────────────────────────
        try self.write("\n");
        try self.ind();
        try self.write("    /// Structural traversal only; success is not sample admission.\n    pub fn skip(reader: anytype) !void {\n");
        if (mutable) {
            try self.ind();
            try self.write("        try reader.skipMutable();\n");
        } else {
            if (appendable) {
                try self.ind();
                try self.write("        if (reader.isXcdr2()) {\n");
                try self.ind();
                try self.write("            const _size = try reader.readDheader();\n");
                try self.ind();
                try self.write("            try reader.skip(_size);\n");
                try self.ind();
                try self.write("            return;\n");
                try self.ind();
                try self.write("        }\n");
            }
            try self.ind();
            try self.print("        var _d: {s} = undefined;\n", .{disc_zig});
            try self.emitDiscReadZig(u.discriminant, "_d", "        ", u.discriminant_try_construct);
            try self.ind();
            try self.write("        switch (_d) {\n");
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) continue;
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
                try self.write(" => {\n");
                if (cas.dimensions.len > 0) {
                    try self.emitSkipArray(cas.type_ref, cas.dimensions, "                ", 0);
                } else {
                    try self.emitSkipForTypeRef(cas.type_ref, "                ");
                }
                try self.ind();
                try self.write("            },\n");
            }
            if (default_case) |dc| {
                try self.ind();
                try self.write("            else => {\n");
                if (dc.dimensions.len > 0) {
                    try self.emitSkipArray(dc.type_ref, dc.dimensions, "                ", 0);
                } else {
                    try self.emitSkipForTypeRef(dc.type_ref, "                ");
                }
                try self.ind();
                try self.write("            },\n");
            } else if (!unionLabelsExhaustive(u)) {
                try self.ind();
                try self.write("            else => {},\n");
            }
            try self.ind();
            try self.write("        }\n");
        }
        try self.ind();
        try self.write("    }\n");
    }

    /// Emit the discriminant write statement for Zig.
    fn emitDiscWriteZig(self: *Generator, disc: ir.TypeRef, access: []const u8, extra: []const u8) anyerror!void {
        switch (resolveAlias(disc)) {
            .base => |b| {
                const method = baseWriteMethod(b);
                try self.ind();
                try self.print("{s}try writer.{s}({s});\n", .{ extra, method, access });
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "writeU8",
                            '1' => "writeU16",
                            '3' => "writeU32",
                            '6' => "writeU64",
                            else => "writeU32",
                        },
                        else => "writeU32",
                    };
                    try self.ind();
                    try self.print("{s}try writer.{s}(@backingInt({s}));\n", .{ extra, method, access });
                },
                else => {
                    try self.ind();
                    try self.print("{s}// TODO: unsupported discriminant write\n", .{extra});
                },
            },
            else => {
                try self.ind();
                try self.print("{s}// TODO: unsupported discriminant write\n", .{extra});
            },
        }
    }

    /// Emit the discriminant read statement for Zig. With USE_DEFAULT, an
    /// enumerator the reader's enum doesn't name takes its default, whose arm
    /// then reads the writer's (XTypes 1.3 §7.3.1.2.1.12.5, Table 19).
    fn emitDiscReadZig(self: *Generator, disc: ir.TypeRef, out_expr: []const u8, extra: []const u8, kind: ir.TryConstruct) anyerror!void {
        switch (resolveAlias(disc)) {
            .base => |b| {
                const method = baseReadMethod(b);
                try self.ind();
                try self.print("{s}{s} = try reader.{s}();\n", .{ extra, out_expr, method });
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    const enum_type = try self.qualNameToZig(e.qualified_name);
                    defer self.alloc.free(enum_type);
                    try self.ind();
                    if (kind == .use_default) {
                        const dflt = try self.defaultForTypeRef(resolveAlias(disc));
                        defer self.alloc.free(dflt);
                        try self.print("{s}{s} = zidl_cdr.knownEnumerator({s}, try reader.{s}()) catch {s};\n", .{ extra, out_expr, enum_type, method, dflt });
                    } else {
                        try self.print("{s}{s} = try zidl_cdr.knownEnumerator({s}, try reader.{s}());\n", .{ extra, out_expr, enum_type, method });
                    }
                },
                else => {
                    try self.ind();
                    try self.print("{s}// TODO: unsupported discriminant read\n", .{extra});
                },
            },
            else => {
                try self.ind();
                try self.print("{s}// TODO: unsupported discriminant read\n", .{extra});
            },
        }
    }

    /// Emit the Zig switch arm pattern (labels) for a union case.
    /// Writes the comma-separated pattern, then the caller appends ` => {`.
    fn emitZigUnionCaseArmPattern(self: *Generator, disc: ir.TypeRef, cas: ir.UnionCase, extra: []const u8) anyerror!void {
        try self.ind();
        try self.print("{s}", .{extra});
        var first = true;
        for (cas.labels) |lbl| {
            if (lbl == .default) continue; // skip — handled as else
            if (!first) try self.write(", ");
            first = false;
            switch (lbl) {
                .integer => |v| try self.print("{d}", .{v}),
                .boolean => |b| try self.write(if (b) "true" else "false"),
                .enumerator => |name| {
                    if (self.opts.zig_idiomatic_enums) {
                        const tag = try self.idiomaticEnumTag(name);
                        defer self.alloc.free(tag);
                        try self.print(".{s}", .{tag});
                    } else {
                        try self.print(".{s}", .{name});
                    }
                },
                .default => {},
            }
        }
        _ = disc;
    }

    /// Emit `pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void` for
    /// a union with at least one owning case (`unionNeedsCleanup`). Every
    /// non-default case gets its own switch arm regardless of whether it
    /// itself owns anything (empty body if not) -- skipping a non-owning
    /// case's arm would let its discriminant value fall through to `else`
    /// whenever the default case *is* owning, wrongly running the default
    /// case's cleanup on that case's (non-pointer) payload. Same hazard, and
    /// same fix, as the C backend's generated union `_free()`.
    fn emitUnionDeinitFn(self: *Generator, u: *const ir.Union) !void {
        try self.ind();
        try self.write("    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {\n");
        try self.ind();
        try self.write("        switch (self._d) {\n");
        var default_case: ?ir.UnionCase = null;
        for (u.cases) |cas| {
            if (isDefaultUnionCase(cas)) {
                default_case = cas;
                continue;
            }
            try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
            try self.write(" => {\n");
            if (self.caseNeedsCleanup(cas)) {
                const field_name = try std.fmt.allocPrint(self.alloc, "_u.{s}", .{cas.name});
                defer self.alloc.free(field_name);
                try self.emitCaseDeinit(field_name, cas, "                ");
            }
            try self.ind();
            try self.write("            },\n");
        }
        if (default_case != null or !unionLabelsExhaustive(u)) {
            try self.ind();
            try self.write("            else => {\n");
            if (default_case) |dc| {
                if (self.caseNeedsCleanup(dc)) {
                    const field_name = try std.fmt.allocPrint(self.alloc, "_u.{s}", .{dc.name});
                    defer self.alloc.free(field_name);
                    try self.emitCaseDeinit(field_name, dc, "                ");
                }
            }
            try self.ind();
            try self.write("            },\n");
        }
        try self.ind();
        try self.write("        }\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// The value a case missing from the wire takes: its default, which an
    /// external case holds in an allocation of its own (it is never null).
    fn caseDefaultValue(self: *Generator, cas: ir.UnionCase) ![]u8 {
        const initial = try self.defaultForArrayRef(cas.type_ref, cas.dimensions);
        if (!cas.annotations.is_external) return initial;
        defer self.alloc.free(initial);
        const case_type = try std.fmt.allocPrint(self.alloc, "@FieldType(@TypeOf(out._u), \"{s}\")", .{cas.name});
        defer self.alloc.free(case_type);
        const pointee = try self.externalPointeeOf(case_type);
        defer self.alloc.free(pointee);
        return std.fmt.allocPrint(self.alloc, "blk: {{ const _p = try allocator.create({s}); _p.* = {s}; break :blk _p; }}", .{ pointee, initial });
    }

    /// Releases the active case `field_name` (`_u.<case>`) of `self`.
    fn emitCaseDeinit(self: *Generator, field_name: []const u8, cas: ir.UnionCase, indent: []const u8) !void {
        if (!cas.annotations.is_external) return self.emitFieldSeqDeinit(field_name, cas.type_ref, cas.dimensions, indent);
        try self.ind();
        try self.print("{s}zidl_bindings.deinitExternal(&self.{s}, alloc);\n", .{ indent, field_name });
    }

    /// Replaces `result`'s shallow copy of the active case `field_name` with
    /// a deep one.
    fn emitCaseClone(self: *Generator, field_name: []const u8, cas: ir.UnionCase, indent: []const u8) !void {
        if (!cas.annotations.is_external) {
            try self.emitFieldSeqCloneStmt(field_name, cas.type_ref, cas.dimensions, indent);
            return self.emitFieldSeqCloneErrdefer(field_name, cas.type_ref, cas.dimensions, indent);
        }
        try self.ind();
        try self.print("{s}result.{s} = try zidl_bindings.cloneExternal(self.{s}, alloc);\n", .{ indent, field_name, field_name });
    }

    /// Emit `pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This()`
    /// for a union with at least one owning case. `var result = self;` below
    /// already shallow-copies whichever case is active; the switch below
    /// replaces that shallow copy with an independent deep copy only for the
    /// currently-active case (mutually exclusive with every other case by
    /// construction, unlike a struct's independent fields -- so at most one
    /// clone statement ever runs). See `emitUnionDeinitFn` for why every
    /// case still needs its own arm.
    fn emitUnionCloneFn(self: *Generator, u: *const ir.Union) !void {
        try self.ind();
        try self.write("    pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {\n");
        try self.ind();
        try self.write("        var result = self;\n");
        try self.ind();
        try self.write("        switch (self._d) {\n");
        var default_case: ?ir.UnionCase = null;
        for (u.cases) |cas| {
            if (isDefaultUnionCase(cas)) {
                default_case = cas;
                continue;
            }
            try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
            try self.write(" => {\n");
            if (self.caseNeedsCleanup(cas)) {
                const field_name = try std.fmt.allocPrint(self.alloc, "_u.{s}", .{cas.name});
                defer self.alloc.free(field_name);
                try self.emitCaseClone(field_name, cas, "                ");
            }
            try self.ind();
            try self.write("            },\n");
        }
        if (default_case != null or !unionLabelsExhaustive(u)) {
            try self.ind();
            try self.write("            else => {\n");
            if (default_case) |dc| {
                if (self.caseNeedsCleanup(dc)) {
                    const field_name = try std.fmt.allocPrint(self.alloc, "_u.{s}", .{dc.name});
                    defer self.alloc.free(field_name);
                    try self.emitCaseClone(field_name, dc, "                ");
                }
            }
            try self.ind();
            try self.write("            },\n");
        }
        try self.ind();
        try self.write("        }\n");
        try self.ind();
        try self.write("        return result;\n");
        try self.ind();
        try self.write("    }\n");
    }

    // ── Enum ──────────────────────────────────────────────────────────────────

    /// Allocate a Zig-idiomatic tag name for `idl_name`: lowercase the whole
    /// string, then append `_` if the result is a Zig keyword.
    fn idiomaticEnumTag(self: *Generator, idl_name: []const u8) ![]u8 {
        const lower = try std.ascii.allocLowerString(self.alloc, idl_name);
        if (zig_keywords.has(lower)) {
            defer self.alloc.free(lower);
            return std.mem.concat(self.alloc, u8, &.{ lower, "_" });
        }
        return lower;
    }

    fn emitEnum(self: *Generator, e: *const ir.Enum) !void {
        const pfx = self.opts.type_prefix;
        const storage = enumStorageType(e.annotations);
        try self.ind();
        try self.print("pub const {s}{s} = enum({s}) {{\n", .{ pfx, e.name, storage });
        for (e.enumerators) |en| {
            try self.ind();
            if (self.opts.zig_idiomatic_enums) {
                const tag = try self.idiomaticEnumTag(en.name);
                defer self.alloc.free(tag);
                try self.print("    {s} = {d},\n", .{ tag, en.value });
            } else {
                try self.print("    {s} = {d},\n", .{ en.name, en.value });
            }
        }
        // Non-exhaustive: allows unknown enumerator values (DDS wire evolution).
        try self.ind();
        try self.write("    _,\n");
        try self.ind();
        try self.print("}}; // {s}{s}\n\n", .{ pfx, e.name });
        try self.emitEnumStringConverters(e);
    }

    /// Emit `FooEnum_fromString` and `FooEnum_toString` helpers for `e`.
    ///
    /// These are emitted as free functions at the same declaration depth as the
    /// enum itself (i.e. inside the enclosing module struct when depth > 0, or
    /// at file level when depth == 0).  Using the enumerator name directly as the
    /// round-trip string key keeps the mapping unambiguous and machine-readable.
    ///
    /// `fromString` returns `null` on no match; `toString` returns `null` for
    /// unknown integer values (the non-exhaustive `_` catch-all).
    fn emitEnumStringConverters(self: *Generator, e: *const ir.Enum) !void {
        const pfx = self.opts.type_prefix;

        // --- fromString ---
        try self.ind();
        try self.print(
            "pub fn {s}{s}_fromString(s: []const u8) ?{s}{s} {{\n",
            .{ pfx, e.name, pfx, e.name },
        );
        for (e.enumerators) |en| {
            try self.ind();
            if (self.opts.zig_idiomatic_enums) {
                const tag = try self.idiomaticEnumTag(en.name);
                defer self.alloc.free(tag);
                // String key stays as the IDL name for language-agnostic round-trips.
                try self.print(
                    "    if (std.ascii.eqlIgnoreCase(s, \"{s}\")) return .{s};\n",
                    .{ en.name, tag },
                );
            } else {
                try self.print(
                    "    if (std.ascii.eqlIgnoreCase(s, \"{s}\")) return .{s};\n",
                    .{ en.name, en.name },
                );
            }
        }
        try self.ind();
        try self.write("    return null;\n");
        try self.ind();
        try self.write("}\n\n");

        // --- toString ---
        try self.ind();
        try self.print(
            "pub fn {s}{s}_toString(v: {s}{s}) ?[]const u8 {{\n",
            .{ pfx, e.name, pfx, e.name },
        );
        try self.ind();
        try self.write("    return switch (v) {\n");
        for (e.enumerators) |en| {
            try self.ind();
            if (self.opts.zig_idiomatic_enums) {
                const tag = try self.idiomaticEnumTag(en.name);
                defer self.alloc.free(tag);
                // toString returns the IDL name so diagnostics/config are language-agnostic.
                try self.print("        .{s} => \"{s}\",\n", .{ tag, en.name });
            } else {
                try self.print("        .{s} => \"{s}\",\n", .{ en.name, en.name });
            }
        }
        try self.ind();
        try self.write("        _ => null,\n");
        try self.ind();
        try self.write("    };\n");
        try self.ind();
        try self.write("}\n\n");
    }

    // ── Bitmask ───────────────────────────────────────────────────────────────

    fn emitBitmask(self: *Generator, bm: *const ir.Bitmask) !void {
        const pfx = self.opts.type_prefix;
        const storage = bitmaskStorageType(bm.annotations);
        // Use the fully-qualified Zig name for the bit-constant type annotations
        // so they remain valid if the bitmask is inside a module struct.
        // qualNameToZig already applies the prefix to the last segment.
        const zig_qname = try self.qualNameToZig(bm.qualified_name);
        defer self.alloc.free(zig_qname);

        try self.ind();
        try self.print("pub const {s}{s} = {s};\n", .{ pfx, bm.name, storage });
        for (bm.bits) |bit| {
            try self.ind();
            try self.print(
                "pub const {s}{s}_{s}: {s} = 1 << {d};\n",
                .{ pfx, bm.name, bit.name, zig_qname, bit.position },
            );
        }
        try self.write("\n");
    }

    // ── Bitset ────────────────────────────────────────────────────────────────

    fn emitBitset(self: *Generator, bs: *const ir.Bitset) !void {
        const pfx = self.opts.type_prefix;
        try self.ind();
        try self.print("pub const {s}{s} = packed struct {{\n", .{ pfx, bs.name });
        var padding_index: usize = 0;
        // A base's fields come first, in the same holder.
        const slots = try bs.slots(self.alloc);
        defer self.alloc.free(slots);
        for (slots) |slot| {
            const fname = slot.name orelse {
                // Preserve reserved bits on decode. Fresh values have zero
                // padding. Skip user names even if declared later.
                var buf: [48]u8 = undefined;
                const name = next: while (true) {
                    const candidate = try std.fmt.bufPrint(&buf, "zidl_padding_{d}", .{padding_index});
                    padding_index += 1;
                    for (slots) |other| {
                        if (other.name) |user_name| if (std.mem.eql(u8, candidate, user_name)) continue :next;
                    }
                    break :next candidate;
                };
                try self.ind();
                try self.print("    {s}: u{d} = 0, // unnamed padding\n", .{ name, slot.bits });
                continue;
            };
            // Use u<N> for the bitfield width regardless of declared destination
            // type; Zig packed structs support arbitrary unsigned integer sizes.
            try self.ind();
            try self.print("    {s}: u{d} = 0,\n", .{ fname, slot.bits });
        }

        if (!self.opts.no_typesupport) {
            const total = bs.totalBits();
            if (total > 0) {
                const write_m: []const u8 = if (total <= 8) "writeU8" else if (total <= 16) "writeU16" else if (total <= 32) "writeU32" else "writeU64";
                const read_m: []const u8 = if (total <= 8) "readU8" else if (total <= 16) "readU16" else if (total <= 32) "readU32" else "readU64";
                try self.write("\n");
                try self.ind();
                try self.write("    pub fn serialize(writer: anytype, value: @This()) !void {\n");
                try self.ind();
                try self.print("        const _bs: u{d} = @bitCast(value);\n", .{total});
                try self.ind();
                try self.print("        try writer.{s}(@intCast(_bs));\n", .{write_m});
                try self.ind();
                try self.write("    }\n");
                try self.write("\n");
                try self.ind();
                try self.write("    pub fn deserializeInto(out: *@This(), reader: anytype, _: std.mem.Allocator) !void {\n");
                try self.ind();
                try self.print("        out.* = @bitCast(@as(u{d}, @truncate(try reader.{s}())));\n", .{ total, read_m });
                try self.ind();
                try self.write("    }\n");
                try self.write("\n");
                try self.ind();
                try self.write("    /// Structural traversal only; success is not sample admission.\n    pub fn skip(reader: anytype) !void {\n");
                try self.ind();
                try self.print("        _ = try reader.{s}();\n", .{read_m});
                try self.ind();
                try self.write("    }\n");
            }
        }

        try self.ind();
        try self.print("}}; // {s}{s}\n\n", .{ pfx, bs.name });
    }

    // ── Typedef ───────────────────────────────────────────────────────────────

    fn emitTypedef(self: *Generator, t: *const ir.Typedef) !void {
        const pfx = self.opts.type_prefix;

        // Unbounded sequence typedefs get a proper named extern struct with a `deinit`
        // method rather than a single-line type alias, so callers can clean up
        // allocations made by `deserializeInto` without knowing the element type.
        const is_unbounded_seq = t.dimensions.len == 0 and switch (t.type_ref) {
            .sequence => |seq| seq.bound == null,
            else => false,
        };
        if (is_unbounded_seq) {
            const seq = t.type_ref.sequence;
            const buf_elem = try self.seqBufElemZig(seq.element.*);
            defer self.alloc.free(buf_elem);
            // Nested sequence elements are anonymous `extern struct`s that
            // can't be spelled a second time; clone derives the element type.
            const elem_ty: []const u8 = if (std.mem.indexOf(u8, buf_elem, "extern struct") != null) "zidl_bindings.SeqElem(@This())" else buf_elem;
            const generic = self.elemUsesGenericOwnership(seq.element.*, false);
            try self.ind();
            try self.print("pub const {s}{s} = extern struct {{\n", .{ pfx, t.name });
            try self.ind();
            try self.write("    _maximum: u32 = 0,\n");
            try self.ind();
            try self.write("    _length: u32 = 0,\n");
            try self.ind();
            try self.print("    _buffer: ?[*]{s} = null,\n", .{buf_elem});
            try self.ind();
            try self.write("    _release: bool = false,\n");
            try self.write("\n");
            try self.ind();
            try self.write("    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {\n");
            try self.ind();
            try self.write("        if (!self._release) return;\n");
            try self.ind();
            try self.write("        if (self._buffer) |_buf| {\n");
            // An owned buffer also owns its heap-owning elements' contents.
            if (generic) {
                try self.ind();
                try self.write("            for (_buf[0..self._length]) |*_e| zidl_bindings.deinitOwned(_e, alloc);\n");
            } else if (self.aggregateNeedsCleanup(seq.element.*)) {
                try self.ind();
                try self.write("            for (_buf[0..self._length]) |*_e| _e.deinit(alloc);\n");
            }
            // String elements were allocated with dupeZ → free len+1 bytes per element.
            if (isUnboundedString(seq.element.*)) {
                try self.ind();
                try self.write("            for (_buf[0..self._length]) |_s| {\n");
                try self.ind();
                try self.write("                const _sl = std.mem.span(_s);\n");
                try self.ind();
                try self.write("                alloc.free(_sl.ptr[0.._sl.len + 1]);\n");
                try self.ind();
                try self.write("            }\n");
            }
            try self.ind();
            try self.write("            alloc.free(_buf[0..self._maximum]);\n");
            try self.ind();
            try self.write("        }\n");
            try self.ind();
            try self.write("        self.* = .{};\n");
            try self.ind();
            try self.write("    }\n");
            try self.write("\n");
            // clone — symmetric counterpart to deinit.
            try self.ind();
            try self.write("    pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {\n");
            try self.ind();
            try self.write("        if (self._length == 0) return self;\n");
            if (generic) {
                try self.ind();
                try self.print("        const _buf = try alloc.alloc({s}, self._length);\n", .{elem_ty});
                try self.ind();
                try self.write("        var _n: u32 = 0;\n");
                try self.ind();
                try self.write("        errdefer {\n");
                try self.ind();
                try self.write("            for (_buf[0.._n]) |*_e| zidl_bindings.deinitOwned(_e, alloc);\n");
                try self.ind();
                try self.write("            alloc.free(_buf);\n");
                try self.ind();
                try self.write("        }\n");
                try self.ind();
                try self.write("        if (self._buffer) |_sb| {\n");
                try self.ind();
                try self.write("            for (_sb[0..self._length]) |_src| {\n");
                try self.ind();
                try self.write("                _buf[_n] = try zidl_bindings.cloneOwned(_src, alloc);\n");
                try self.ind();
                try self.write("                _n += 1;\n");
                try self.ind();
                try self.write("            }\n");
                try self.ind();
                try self.write("        }\n");
            } else if (isUnboundedString(seq.element.*)) {
                try self.ind();
                try self.print("        const _buf = try alloc.alloc({s}, self._length);\n", .{buf_elem});
                try self.ind();
                try self.write("        var _n: u32 = 0;\n");
                try self.ind();
                try self.write("        errdefer {\n");
                try self.ind();
                try self.write("            for (_buf[0.._n]) |_s| {\n");
                try self.ind();
                try self.write("                const _sl = std.mem.span(_s);\n");
                try self.ind();
                try self.write("                alloc.free(_sl.ptr[0.._sl.len + 1]);\n");
                try self.ind();
                try self.write("            }\n");
                try self.ind();
                try self.write("            alloc.free(_buf);\n");
                try self.ind();
                try self.write("        }\n");
                try self.ind();
                try self.write("        if (self._buffer) |_sb| {\n");
                try self.ind();
                try self.write("            for (_sb[0..self._length]) |_src| {\n");
                try self.ind();
                try self.write("                _buf[_n] = (try alloc.dupeSentinel(u8, std.mem.span(_src), 0)).ptr;\n");
                try self.ind();
                try self.write("                _n += 1;\n");
                try self.ind();
                try self.write("            }\n");
                try self.ind();
                try self.write("        }\n");
            } else if (self.aggregateNeedsCleanup(seq.element.*)) {
                // Deep-copy heap-owning elements; release partial clones on failure.
                try self.ind();
                try self.print("        const _buf = try alloc.alloc({s}, self._length);\n", .{buf_elem});
                try self.ind();
                try self.write("        var _n: u32 = 0;\n");
                try self.ind();
                try self.write("        errdefer {\n");
                try self.ind();
                try self.write("            for (_buf[0.._n]) |*_e| _e.deinit(alloc);\n");
                try self.ind();
                try self.write("            alloc.free(_buf);\n");
                try self.ind();
                try self.write("        }\n");
                try self.ind();
                try self.write("        if (self._buffer) |_sb| {\n");
                try self.ind();
                try self.write("            for (_sb[0..self._length]) |_src| {\n");
                try self.ind();
                try self.write("                _buf[_n] = try _src.clone(alloc);\n");
                try self.ind();
                try self.write("                _n += 1;\n");
                try self.ind();
                try self.write("            }\n");
                try self.ind();
                try self.write("        }\n");
            } else {
                try self.ind();
                try self.print("        const _buf = try alloc.alloc({s}, self._length);\n", .{elem_ty});
                try self.ind();
                try self.write("        if (self._buffer) |_sb| @memcpy(_buf, _sb[0..self._length]);\n");
            }
            try self.ind();
            try self.write("        return .{ ._buffer = _buf.ptr, ._length = self._length, ._maximum = self._length, ._release = true };\n");
            try self.ind();
            try self.write("    }\n");
            try self.ind();
            try self.print("}}; // {s}{s}\n\n", .{ pfx, t.name });
            if (self.opts.zig_generate_c_api) {
                try self.checkAbiLayout(.{ .typedef = @constCast(t) });
                const c_name = try self.cApiQualName(t.qualified_name, pfx);
                defer self.alloc.free(c_name);
                // A sequence<EntityInterface> typedef's C-ABI-facing free
                // function CANNOT reuse the plain .deinit() above: every
                // instance of this type a C/C++/Java caller actually holds
                // (e.g. WaitSet.wait()'s ConditionSeq out-param) was boxed to
                // one opaque pointer per element by emitCApiOp's own
                // adaptation before it ever crossed the C ABI (see
                // typeRefIsEntitySequence's other call sites) -- never the
                // native {ptr,vtable} fat-pointer element .deinit() assumes.
                // Calling .deinit() on that boxed buffer computes free()'s
                // size using the wrong (native, larger) element stride,
                // corrupting the heap. Confirmed via a real crash, not just
                // by inspection: valgrind reported an invalid heap write
                // inside a real WaitSetImpl::wait() C++ call, every single
                // invocation, not a rare race, tracing back to exactly this
                // function once WaitSet/GuardCondition gained a real C-ABI
                // constructor and a real example could exercise wait()
                // end-to-end for the first time. This body reinterprets the
                // buffer as what it actually is on this path -- one opaque
                // pointer per element -- and frees only the buffer itself;
                // it must NOT touch the individual boxed entity handles it
                // points to (those are independently cached/owned via each
                // entity's own get_c_abi_handle(), not something this
                // sequence's own free should release).
                const is_entity_seq = switch (seq.element.*) {
                    .named => |etd| switch (etd) {
                        .interface => |iface| !isCallbackInterface(iface),
                        else => false,
                    },
                    else => false,
                };
                if (isBinary128Scalar(seq.element.*)) {
                    try self.emitBinary128SequenceFree(c_name);
                } else if (is_entity_seq) {
                    try self.ind();
                    try self.print(
                        "pub export fn {s}_free(v: *{s}{s}) callconv(.c) void {{ if (v._release) {{ if (v._buffer) |_b| zidlCAbiFreeAllocator().free(@as([*]?*anyopaque, @ptrCast(_b))[0..v._maximum]); }} v.* = .{{}}; }}\n\n",
                        .{ c_name, pfx, t.name },
                    );
                } else if (try self.cApiMirrorSequenceElement(.{ .named = .{ .typedef = @constCast(t) } })) |elem| {
                    // The C caller's elements are in C's layout: mirrors.
                    defer self.alloc.free(elem);
                    const mirror = try self.cApiMirrorFieldType(.{ .named = .{ .typedef = @constCast(t) } });
                    defer self.alloc.free(mirror);
                    try self.ind();
                    try self.print("pub const {s}{s}CAbi = {s};\n\n", .{ pfx, t.name, mirror });
                    try self.ind();
                    try self.print("pub export fn {s}_free(v: *{s}{s}CAbi) callconv(.c) void {{ zidlCAbiSeqFree(v, {s}CAbiFree); }}\n\n", .{ c_name, pfx, t.name, cApiMirrorConvName(elem) });
                } else {
                    try self.ind();
                    try self.print(
                        "pub export fn {s}_free(v: *{s}{s}) callconv(.c) void {{ v.deinit(zidlCAbiFreeAllocator()); }}\n\n",
                        .{ c_name, pfx, t.name },
                    );
                }
            }
            return;
        }

        const zig_type = try self.typeRefToZig(t.type_ref);
        defer self.alloc.free(zig_type);

        try self.ind();
        if (t.dimensions.len == 0) {
            try self.print("pub const {s}{s} = {s};\n\n", .{ pfx, t.name, zig_type });
        } else {
            // Array typedef: `typedef long Matrix[2][4]` → `pub const Matrix = [2][4]i32;`
            const arr_type = try self.makeArrayType(zig_type, t.dimensions);
            defer self.alloc.free(arr_type);
            try self.print("pub const {s}{s} = {s};\n\n", .{ pfx, t.name, arr_type });
        }

        // A callback's struct can hold one without --zig-generate-c-api.
        if ((self.opts.zig_generate_c_api or self.callback_structs.count() != 0 or self.callback_unions.count() != 0) and t.dimensions.len == 0 and t.type_ref == .map) {
            try self.emitMapCApiMirror(t);
        }

        if (self.opts.zig_generate_c_api and t.dimensions.len == 0 and
            t.type_ref == .sequence and isBinary128Scalar(t.type_ref.sequence.element.*))
        {
            const c_name = try self.cApiQualName(t.qualified_name, pfx);
            defer self.alloc.free(c_name);
            try self.emitBinary128SequenceFree(c_name);
        }
    }

    /// `{Map}CAbi`, a map typedef as C lays it out: a sequence of key/value
    /// entries (`{Map}_zidlEntryCAbi`, the mirror of a native entry struct
    /// emitted for it), with the converters a struct's mirror has and the
    /// `_free` export the C header declares. A key the C entries repeat keeps
    /// its first value. As in the other converters, allocation failure drops
    /// what it couldn't copy.
    fn emitMapCApiMirror(self: *Generator, t: *const ir.Typedef) !void {
        const name = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.opts.type_prefix, t.name });
        defer self.alloc.free(name);
        try self.emitMapMirror(name, t.name, t.qualified_name, t.type_ref, "");
        if (!self.opts.zig_generate_c_api) return;
        const c_name = try self.cApiQualName(t.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(c_name);
        try self.ind();
        try self.print("pub export fn {s}_free(v: *{s}CAbi) callconv(.c) void {{ {s}CAbiFree(v); }}\n\n", .{ c_name, name, name });
    }

    /// The mirror name of anonymous map type `tr`, registering it for
    /// `emitAnonMapMirrors` (caller owns the name).
    fn anonMapMirrorName(self: *Generator, tr: ir.TypeRef) ![]u8 {
        const zig = try self.typeRefToZig(tr);
        for (self.anon_maps.items, 0..) |m, i| if (std.mem.eql(u8, m.zig, zig)) {
            self.alloc.free(zig);
            return std.fmt.allocPrint(self.alloc, "ZidlMap{d}CAbi", .{i});
        };
        errdefer self.alloc.free(zig);
        try self.anon_maps.append(self.alloc, .{ .zig = zig, .map = tr });
        return std.fmt.allocPrint(self.alloc, "ZidlMap{d}CAbi", .{self.anon_maps.items.len - 1});
    }

    /// Each anonymous map's mirror, at the file's top level (Zig resolves
    /// names in any order); emitting one can register another, nested in it.
    fn emitAnonMapMirrors(self: *Generator) !void {
        var i: usize = 0;
        while (i < self.anon_maps.items.len) : (i += 1) {
            const name = try std.fmt.allocPrint(self.alloc, "ZidlMap{d}", .{i});
            defer self.alloc.free(name);
            const native = try self.alloc.dupe(u8, self.anon_maps.items[i].zig);
            defer self.alloc.free(native);
            try self.emitMapMirror(name, name, name, self.anon_maps.items[i].map, native);
        }
    }

    /// `{name}CAbi` and its converters for map type `tr` (see
    /// `emitMapCApiMirror`). The native type is `name` itself, or `native`
    /// when given (an anonymous map's Zig type).
    fn emitMapMirror(self: *Generator, name: []const u8, base: []const u8, qualified: []const u8, tr: ir.TypeRef, native_override: []const u8) !void {
        const map = tr.map;
        const pfx = self.opts.type_prefix;
        const native = if (native_override.len != 0) native_override else name;
        const entry_base = try std.fmt.allocPrint(self.alloc, "{s}_zidlEntry", .{base});
        defer self.alloc.free(entry_base);
        const entry_qual = try std.fmt.allocPrint(self.alloc, "{s}_zidlEntry", .{qualified});
        defer self.alloc.free(entry_qual);
        const span: ast.Span = undefined;
        const members = [_]ir.StructMember{
            .{ .name = "key", .span = span, .type_ref = map.key.*, .dimensions = &.{}, .annotations = .{} },
            .{ .name = "value", .span = span, .type_ref = map.value.*, .dimensions = &.{}, .annotations = .{} },
        };
        const entry: ir.Struct = .{ .name = entry_base, .qualified_name = entry_qual, .span = span, .members = &members, .annotations = .{} };

        // The native entry: plain fields, moved into and out of the map.
        try self.ind();
        try self.print("pub const {s}{s} = struct {{\n", .{ pfx, entry_base });
        for (members) |m| {
            const zt = try self.typeRefToZig(m.type_ref);
            defer self.alloc.free(zt);
            const dv = try self.defaultForTypeRef(m.type_ref);
            defer self.alloc.free(dv);
            try self.ind();
            try self.print("    {s}: {s} = {s},\n", .{ m.name, zt, dv });
        }
        try self.ind();
        try self.write("};\n\n");
        try self.emitStructCApiMirror(&entry);

        const e = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ pfx, entry_base });
        defer self.alloc.free(e);
        try self.ind();
        try self.print("pub const {s}CAbi = extern struct {{\n", .{name});
        try self.ind();
        try self.write("    _maximum: u32 = 0,\n");
        try self.ind();
        try self.write("    _length: u32 = 0,\n");
        try self.ind();
        try self.print("    _buffer: ?[*]{s}CAbi = null,\n", .{e});
        try self.ind();
        try self.write("    _release: bool = false,\n");
        try self.ind();
        try self.write("};\n\n");

        const holds = cApiHoldsInterface(tr);
        const lines_from = [_][]const u8{
            if (holds) "pub fn {0s}FromCAbi(comptime P: type, c: *const {0s}CAbi) {2s} {{" else "pub fn {0s}FromCAbi(c: *const {0s}CAbi) {2s} {{",
            "    const _a = zidlCAbiFreeAllocator();",
            "    var out: {2s} = .{{}};",
            "    const _b = c._buffer orelse return out;",
            "    for (_b[0..c._length]) |*_c| {{",
            if (holds) "        var _e = {1s}FromCAbi(P, _c);" else "        var _e = {1s}FromCAbi(_c);",
            "        const _slot = out.getOrPut(_a, _e.key) catch null;",
            "        if (_slot == null or _slot.?.found_existing) {{",
            "            zidl_bindings.deinitOwned(&_e.key, _a);",
            "            zidl_bindings.deinitOwned(&_e.value, _a);",
            "            continue;",
            "        }}",
            "        _slot.?.value_ptr.* = _e.value;",
            "    }}",
            "    return out;",
            "}}",
            "",
            "pub fn {0s}ToCAbi(v: *const {2s}, out: *{0s}CAbi) void {{",
            "    {0s}CAbiFree(out);",
            "    if (v.count() == 0) return;",
            "    const _b = zidlCAbiFreeAllocator().alloc({1s}CAbi, v.count()) catch return;",
            "    for (v.keys(), v.values(), _b) |_k, _v, *_c| {{",
            "        _c.* = .{{}};",
            "        const _e: {1s} = .{{ .key = _k, .value = _v }};",
            "        {1s}ToCAbi(&_e, _c);",
            "    }}",
            "    out.* = .{{ ._maximum = @intCast(_b.len), ._length = @intCast(_b.len), ._buffer = _b.ptr, ._release = true }};",
            "}}",
            "",
            "pub fn {0s}CAbiFree(out: *{0s}CAbi) void {{",
            "    zidlCAbiSeqFree(out, {1s}CAbiFree);",
            "}}",
            "",
        };
        for (lines_from) |line| {
            if (line.len != 0) try self.ind();
            try self.printRuntime(line, name, e, native);
            try self.write("\n");
        }
    }

    /// Writes `line` with `{0s}`, `{1s}` and `{2s}` replaced by `a`, `b`
    /// and `c`, and `{{` and `}}` by single braces.
    fn printRuntime(self: *Generator, line: []const u8, a: []const u8, b: []const u8, c: []const u8) !void {
        var i: usize = 0;
        while (i < line.len) {
            if (std.mem.startsWith(u8, line[i..], "{0s}")) {
                try self.write(a);
                i += 4;
            } else if (std.mem.startsWith(u8, line[i..], "{1s}")) {
                try self.write(b);
                i += 4;
            } else if (std.mem.startsWith(u8, line[i..], "{2s}")) {
                try self.write(c);
                i += 4;
            } else if (std.mem.startsWith(u8, line[i..], "{{") or std.mem.startsWith(u8, line[i..], "}}")) {
                try self.write(line[i .. i + 1]);
                i += 2;
            } else {
                try self.write(line[i .. i + 1]);
                i += 1;
            }
        }
    }

    fn emitBinary128SequenceFree(self: *Generator, c_name: []const u8) !void {
        try self.ind();
        try self.print("pub export fn {s}_free(v: *zidl_cdr.Float128Sequence) callconv(.c) void {{ v.deinit(zidlCAbiFreeAllocator()); }}\n\n", .{c_name});
    }

    /// Buffer element type for a C sequence struct's `_buffer` field.
    /// String elements become `[*:0]const u8` (C string pointer) instead of `[]const u8`.
    fn seqBufElemZig(self: *Generator, elem_tr: ir.TypeRef) ![]u8 {
        // Unbounded strings are C strings in a C-PSM buffer; bounded ones keep
        // their inline `BoundedArray` representation.
        return switch (elem_tr) {
            .string => |b| if (b == null) self.alloc.dupe(u8, "[*:0]const u8") else self.typeRefToZig(elem_tr),
            .wstring => |b| if (b == null) self.alloc.dupe(u8, "[*:0]const u16") else self.typeRefToZig(elem_tr),
            else => self.typeRefToZig(elem_tr),
        };
    }

    // ── Native ────────────────────────────────────────────────────────────────

    fn emitNative(self: *Generator, n: *const ir.Native) !void {
        try self.ind();
        try self.print("pub const {s}{s} = opaque{{}}; // @native\n\n", .{ self.opts.type_prefix, n.name });
    }

    // ── Exception ─────────────────────────────────────────────────────────────

    /// An exception is generated as a final struct with its members.
    fn emitException(self: *Generator, e: *const ir.Exception) !void {
        try self.ind();
        try self.write("// IDL exception\n");
        try self.emitStruct(e.as_struct);
    }

    // ── Interface ─────────────────────────────────────────────────────────────

    fn emitInterface(self: *Generator, iface: *const ir.Interface) anyerror!void {
        const pfx = self.opts.type_prefix;

        if (isCallbackInterface(iface) or (self.opts.generate_interfaces and self.opts.zig_generate_c_api)) {
            try self.checkAbiLayout(.{ .interface = @constCast(iface) });
        }
        // @callback interfaces: C callback struct + noop constant only.
        // No fat-pointer vtable entity — the C struct IS the type.
        // Always emitted regardless of generate_interfaces (it's a type, not a vtable wrapper).
        if (isCallbackInterface(iface)) {
            var ops = std.ArrayListUnmanaged(ir.Operation).empty;
            defer ops.deinit(self.alloc);
            var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
            defer attrs.deinit(self.alloc);
            try self.collectInterfaceMembers(iface, &ops, &attrs);
            // attrs: @callback interfaces currently have no attribute operations
            try self.emitCListenerStruct(pfx, iface.name, ops.items);
            try self.emitNoopListener(pfx, iface.name);
            if (ops.items.len > 0) {
                try self.emitZigListenerHelpers(pfx, iface.name, ops.items);
            }
            return;
        }

        if (!self.opts.generate_interfaces) {
            try self.ind();
            try self.print(
                "// IDL interface {s}{s} — vtable struct emitted with --generate-interfaces\n\n",
                .{ pfx, iface.name },
            );
            return;
        }

        // Collect all inherited operations and attributes (flattened, in
        // declaration order: base first, then derived).  We walk the base
        // chain recursively so that multiple-level inheritance is handled.
        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectInterfaceMembers(iface, &ops, &attrs);

        // ── Outer struct ──────────────────────────────────────────────────
        // extern struct makes the two-pointer {ptr, vtable} layout the
        // idiomatic Zig-native shape for runtime polymorphism (matching
        // std.mem.Allocator) — this is how Zig-to-Zig callers (including
        // nil-object sentinels and test doubles) get real dispatch, and it
        // never changes. --zig-generate-c-api never passes this fat struct
        // across callconv(.c) directly: every entity crossing that boundary
        // is boxed into a single opaque pointer (see `zidl_bindings.boxEntity` /
        // `unboxAs`), matching the C backend's single-pointer opaque handle
        // uniformly for every non-listener interface, leaf or base alike.
        try self.ind();
        try self.print("pub const {s}{s} = extern struct {{\n", .{ pfx, iface.name });

        try self.ind();
        try self.write("    ptr: *anyopaque,\n");
        try self.ind();
        try self.write("    vtable: *const Vtable,\n\n");

        // ── Vtable ────────────────────────────────────────────────────────
        // Vtable slots use C-ABI types throughout: sentinel strings, nullable
        // callback struct pointers, and struct pointers instead of by-value structs.
        try self.ind();
        try self.write("    pub const Vtable = struct {\n");

        for (ops.items) |op| {
            try self.ind();
            try self.write("        ");
            try self.print("{s}: *const fn (*anyopaque", .{op.name});
            for (op.params) |p| {
                const pt = try self.cApiTypeRef(p.type_ref, p.mode);
                defer self.alloc.free(pt);
                try self.print(", {f}: {s}", .{ zigId(p.name), pt });
            }
            const ret = try self.cApiOptRetType(op.return_type);
            defer self.alloc.free(ret);
            try self.print(") {s},\n", .{ret});
        }

        for (attrs.items) |attr| {
            const at = try self.cApiRetType(attr.type_ref);
            defer self.alloc.free(at);
            // getter
            try self.ind();
            try self.print("        get_{s}: *const fn (*anyopaque) {s},\n", .{ attr.name, at });
            // setter (writable attributes only)
            if (!attr.readonly) {
                try self.ind();
                const st = try self.cApiTypeRef(attr.type_ref, .in_);
                defer self.alloc.free(st);
                try self.print("        set_{s}: *const fn (*anyopaque, {s}) void,\n", .{ attr.name, st });
            }
        }

        try self.ind();
        try self.write("        deinit: *const fn (*anyopaque) void,\n");
        try self.ind();
        // Synthetic, like `deinit` above — not sourced from IDL-declared ops.
        // Returns an already-prepared opaque C-ABI handle for this value (see
        // `zidl_bindings.EntityBox`) — the generic --zig-generate-c-api export layer
        // never allocates or looks up an allocator itself; it just calls this.
        // How the handle is produced (a fresh box vs. one cached and reused
        // across calls) is entirely the concrete implementation's own choice,
        // which is what lets it preserve handle identity and avoid leaking a
        // box on every accessor call, without zidl needing to know or care.
        try self.write("        get_c_abi_handle: *const fn (*anyopaque) *anyopaque,\n");
        try self.ind();
        // Synthetic, like `get_c_abi_handle` above — not sourced from IDL-
        // declared ops. Returns the allocator this specific instance was
        // constructed with (`self.alloc`, universally present per
        // allocator-strategy.md). Exists so C-ABI free/boxing codegen that
        // has the *producing* entity in scope (e.g. `emitCApiOp`'s entity-
        // sequence boxing) can release a buffer through the same allocator
        // that produced it, instead of guessing at a process-wide default —
        // see zzdds/docs/design/generated-class-lifecycle-design.md, "Open
        // questions" item 5 (the per-entity allocator gap left by the
        // ConditionSeq fix).
        try self.write("        get_allocator: *const fn (*anyopaque) std.mem.Allocator,\n");

        // Synthetic `as_{Base}` slots, one per direct declared base interface
        // — lets a caller upcast to any IDL-declared base (Entity,
        // TopicDescription, Condition, ...) without needing to know which
        // concrete implementation it holds.  Returns the *native* fat-pointer
        // type (like `deinit`'s pattern, not boxed) — boxing happens only in
        // the generated C-ABI export wrapper, same as any other entity-
        // returning operation.  Deliberately a vtable slot rather than a raw
        // pointer reinterpretation: zidl flattens inherited ops bases-first,
        // so only a type's *first* base would ever land at a byte-exact
        // offset-0 prefix — reinterpreting a second-or-later base's Vtable
        // pointer this way would silently misread the wrong fields.
        for (iface.bases) |base| {
            if (base != .interface) continue;
            const base_zig_type = try self.typeRefToZig(.{ .named = base });
            defer self.alloc.free(base_zig_type);
            try self.ind();
            try self.print("        as_{s}: *const fn (*anyopaque) {s},\n", .{ base.interface.name, base_zig_type });
        }

        try self.ind();
        try self.write("    };\n\n");

        // ── CAbiViews (`@shared_c_abi_box` interfaces only) ─────────────────
        // A second, boxing-only indirection, orthogonal to `Vtable` above and
        // never used for ordinary dispatch. Nests the primary base's own
        // CAbiViews as the FIRST field, recursively — `extern struct`
        // guarantees first-field-at-offset-0, so this composes: reinterpreting
        // a leaf's CAbiViews pointer as any ancestor's CAbiViews type (as long
        // as every intermediate step was reached via the *first* declared
        // base) correctly recovers that ancestor's own `flat_vtable` field, no
        // matter how deep the real concrete type's chain is. This is what
        // lets a concrete impl share ONE C-ABI box across every interface
        // view it presents instead of one per view — see
        // zidl/docs/design/binding-c-abi-identity.md for the full rationale and
        // the Zig-layout spike that confirmed this composition. Deliberately not
        // generated for every interface: safe only for interfaces reachable
        // via a chain of *primary* (first-listed) bases — see
        // `hasSharedCAbiBox`'s own doc comment for why a secondary base must
        // never be annotated.
        if (hasSharedCAbiBox(iface)) {
            try self.ind();
            try self.write("    pub const CAbiViews = extern struct {\n");
            if (iface.bases.len > 0 and iface.bases[0] == .interface and hasSharedCAbiBox(iface.bases[0].interface)) {
                const base_zig_type = try self.typeRefToZig(.{ .named = iface.bases[0] });
                defer self.alloc.free(base_zig_type);
                try self.ind();
                try self.print("        base: {s}.CAbiViews,\n", .{base_zig_type});
            }
            try self.ind();
            try self.write("        flat_vtable: *const Vtable,\n");
            try self.ind();
            try self.write("    };\n\n");
        }

        // ── Forwarding methods (idiomatic Zig types) ─────────────────────
        // These wrap the C-ABI vtable slots with ergonomic Zig types:
        // `[]const u8` strings, by-value QoS structs, optional callback structs.
        for (ops.items) |op| {
            const ret = try self.idiomOptRetType(op.return_type);
            defer self.alloc.free(ret);
            const needs_span = idiomRetNeedsSpan(op.return_type);

            try self.ind();
            try self.write("    pub fn ");
            try self.print("{s}(self: @This()", .{op.name});
            for (op.params) |p| {
                const pt = try self.idiomParamType(p);
                defer self.alloc.free(pt);
                try self.print(", {f}: {s}", .{ zigId(p.name), pt });
            }
            try self.print(") {s} {{\n", .{ret});

            // Emit local vars for callback params (needed for taking pointer)
            for (op.params) |p| {
                if (idiomNeedsLocal(p)) {
                    try self.ind();
                    try self.print("        var _lv_{s} = {f};\n", .{ p.name, zigId(p.name) });
                }
            }

            // Emit vtable call with converted args
            try self.ind();
            if (needs_span) {
                try self.print("        return std.mem.span(self.vtable.{s}(self.ptr", .{op.name});
            } else {
                try self.print("        return self.vtable.{s}(self.ptr", .{op.name});
            }
            for (op.params) |p| {
                const lv: ?[]const u8 = if (idiomNeedsLocal(p))
                    try std.fmt.allocPrint(self.alloc, "_lv_{s}", .{p.name})
                else
                    null;
                defer if (lv) |s| self.alloc.free(s);
                const arg = try self.idiomCallArg(p, lv);
                defer self.alloc.free(arg);
                try self.print(", {s}", .{arg});
            }
            if (needs_span) {
                try self.write("));\n");
            } else {
                try self.write(");\n");
            }
            try self.ind();
            try self.write("    }\n\n");
        }

        for (attrs.items) |attr| {
            // getter: idiomatic return type
            const at = try self.idiomOptRetType(attr.type_ref);
            defer self.alloc.free(at);
            const getter_needs_span = idiomRetNeedsSpan(attr.type_ref);
            try self.ind();
            try self.print("    pub fn get_{s}(self: @This()) {s} {{\n", .{ attr.name, at });
            try self.ind();
            if (getter_needs_span) {
                try self.print("        return std.mem.span(self.vtable.get_{s}(self.ptr));\n", .{attr.name});
            } else {
                try self.print("        return self.vtable.get_{s}(self.ptr);\n", .{attr.name});
            }
            try self.ind();
            try self.write("    }\n\n");
            // setter: idiomatic param type
            if (!attr.readonly) {
                const sp: ir.Parameter = .{ .name = "value", .type_ref = attr.type_ref, .mode = .in_, .span = std.mem.zeroes(@TypeOf(@as(ir.Parameter, undefined).span)), .raw = &.{} };
                const st = try self.idiomParamType(sp);
                defer self.alloc.free(st);
                const sarg = try self.idiomCallArg(sp, null);
                defer self.alloc.free(sarg);
                try self.ind();
                try self.print("    pub fn set_{s}(self: @This(), value: {s}) void {{\n", .{ attr.name, st });
                try self.ind();
                try self.print("        self.vtable.set_{s}(self.ptr, {s});\n", .{ attr.name, sarg });
                try self.ind();
                try self.write("    }\n\n");
            }
        }

        try self.ind();
        try self.write("    pub fn deinit(self: @This()) void {\n");
        try self.ind();
        try self.write("        self.vtable.deinit(self.ptr);\n");
        try self.ind();
        try self.write("    }\n");

        // Ergonomic `as_{Base}` convenience methods, one per direct declared
        // base interface — mirrors the synthetic vtable slot emitted above
        // (see its own doc comment for why upcasting can't be a raw pointer
        // reinterpretation), giving pure Zig-native callers the same
        // ergonomic upcast every other backend (C/C++/Java) already generates
        // its own wrapper for. Previously missing: Zig-native code had to
        // spell out `.vtable.as_{Base}(.ptr)` by hand — decided in
        // zidl/docs/design/binding-c-abi-identity.md.
        // Blank-line separator goes *before* each method, not after: unlike
        // ops/attrs above (always followed by `deinit`, so a trailing blank
        // line is always just a separator from the next thing), this loop
        // can be the last content in the struct body before the closing
        // `};` (any interface with no nested type_decls/consts) -- ending
        // each method with a trailing blank line left one sitting directly
        // before `};` in that case, which `zig fmt` then strips on the next
        // format pass, fighting `regen-goldens`. Mirrors `deinit`'s own
        // single-newline close for exactly this reason.
        for (iface.bases) |base| {
            if (base != .interface) continue;
            const base_zig_type = try self.typeRefToZig(.{ .named = base });
            defer self.alloc.free(base_zig_type);
            try self.write("\n");
            try self.ind();
            try self.print("    pub fn as_{s}(self: @This()) {s} {{\n", .{ base.interface.name, base_zig_type });
            try self.ind();
            try self.print("        return self.vtable.as_{s}(self.ptr);\n", .{base.interface.name});
            try self.ind();
            try self.write("    }\n");
        }

        if (self.opts.zig_provider_module.len > 0) try self.emitZigProviderFns(iface, pfx);

        // Nested type decls and consts inside the interface body.
        if (iface.type_decls.len > 0 or iface.consts.len > 0) {
            try self.write("\n");
            self.depth += 1;
            for (iface.type_decls) |td| try self.emitTypeDecl(td);
            for (iface.consts) |*c| try self.emitConst(c);
            self.depth -= 1;
        }

        try self.ind();
        try self.print("}}; // {s}{s}\n\n", .{ pfx, iface.name });

        if (self.opts.zig_generate_c_api) {
            try self.emitCApiExports(iface, pfx, ops.items, attrs.items);
        }
    }

    /// With --zig-provider-module: an interface's `@static` operations and
    /// `@constructor`s as Zig functions of its struct, calling the provider
    /// module's `zidl_provider` (see docs/design/c-abi-provider.md). Their
    /// parameters take the idiomatic forms its methods do; a constructor
    /// takes the allocator first. A `comptime` block checks each provider
    /// function's signature when the interface type is first used, so a
    /// missing or mistyped one is a compile error even if nothing calls it.
    fn emitZigProviderFns(self: *Generator, iface: *const ir.Interface, pfx: []const u8) anyerror!void {
        if (iface.statics.len == 0 and iface.constructors.len == 0) return;
        for (iface.constructors) |*op| {
            for (op.params) |p| {
                if (typeRefIsEntitySequence(p.type_ref)) return error.UnsupportedConstructorParam;
            }
        }
        // The builder keeps these names apart from the IDL's own members;
        // the struct also declares members zidl adds.
        for (iface.statics) |*op| {
            if (zigInterfaceDeclaresName(iface, op.name)) return error.ZigProviderFunctionNameClash;
        }
        for (iface.constructors) |*op| {
            if (zigInterfaceDeclaresName(iface, op.name)) return error.ZigProviderFunctionNameClash;
        }
        try self.write("\n");
        try self.ind();
        try self.print("    const _zidl_provider = @import(\"{s}\").zidl_provider;\n\n", .{self.opts.zig_provider_module});
        try self.ind();
        try self.write("    comptime {\n");
        for (iface.statics) |*op| {
            try self.ind();
            try self.print("        zidl_bindings.checkProviderStatic(_zidl_provider, {s}{s}, \"{s}\", ", .{ pfx, iface.name, op.name });
            try self.emitProviderParamTypes(op);
            const ret = try self.cApiOptRetType(op.return_type);
            defer self.alloc.free(ret);
            try self.print(", {s});\n", .{ret});
        }
        for (iface.constructors) |*op| {
            try self.ind();
            try self.print("        zidl_bindings.checkProviderConstructor(_zidl_provider, {s}{s}, \"{s}\", ", .{ pfx, iface.name, op.name });
            try self.emitProviderParamTypes(op);
            try self.write(");\n");
        }
        try self.ind();
        try self.write("    }\n");
        for (iface.statics) |*op| try self.emitZigProviderFn(iface, pfx, op, .static);
        for (iface.constructors) |*op| try self.emitZigProviderFn(iface, pfx, op, .ctor);
    }

    /// Whether the generated struct of `iface` declares `name` itself,
    /// beside its IDL operations and attributes: its fields, `Vtable`,
    /// `CAbiViews`, `deinit`, `as_{Base}` upcasts, nested types and
    /// constants, and the provider alias.
    fn zigInterfaceDeclaresName(iface: *const ir.Interface, name: []const u8) bool {
        for ([_][]const u8{ "ptr", "vtable", "Vtable", "CAbiViews", "deinit", "_zidl_provider" }) |own| {
            if (std.mem.eql(u8, name, own)) return true;
        }
        if (std.mem.startsWith(u8, name, "as_")) {
            for (iface.bases) |base| {
                if (base == .interface and std.mem.eql(u8, name["as_".len..], base.interface.name)) return true;
            }
        }
        for (iface.type_decls) |td| {
            if (std.mem.eql(u8, name, ir.typeDeclName(td))) return true;
        }
        for (iface.consts) |*c| {
            if (std.mem.eql(u8, name, c.name)) return true;
        }
        return false;
    }

    /// A constructor's allocator parameter: `allocator`, or with trailing
    /// underscores until no IDL parameter has its name.
    fn ctorAllocatorName(self: *Generator, op: *const ir.Operation) ![]u8 {
        var name = try self.alloc.dupe(u8, "allocator");
        while (true) {
            const taken = for (op.params) |p| {
                if (std.mem.eql(u8, p.name, name)) break true;
            } else false;
            if (!taken) return name;
            const longer = try std.fmt.allocPrint(self.alloc, "{s}_", .{name});
            self.alloc.free(name);
            name = longer;
        }
    }

    /// `&.{ T1, T2 }`: the types a provider function takes for `op`'s
    /// parameters, the forms its vtable slot would take them in.
    fn emitProviderParamTypes(self: *Generator, op: *const ir.Operation) anyerror!void {
        // Spaced as `zig fmt` spaces them: none inside one element's braces.
        const pad: []const u8 = if (op.params.len > 1) " " else "";
        try self.print("&.{{{s}", .{pad});
        for (op.params, 0..) |p, i| {
            const pt = try self.cApiTypeRef(p.type_ref, p.mode);
            defer self.alloc.free(pt);
            try self.print("{s}{s}", .{ if (i == 0) "" else ", ", pt });
        }
        try self.print("{s}}}", .{pad});
    }

    /// One `@static` or `@constructor` as a Zig function (see
    /// `emitZigProviderFns`).
    fn emitZigProviderFn(self: *Generator, iface: *const ir.Interface, pfx: []const u8, op: *const ir.Operation, mode: enum { static, ctor }) anyerror!void {
        const ret = if (mode == .ctor)
            try std.fmt.allocPrint(self.alloc, "!{s}{s}", .{ pfx, iface.name })
        else
            try self.idiomOptRetType(op.return_type);
        defer self.alloc.free(ret);
        const allocator = try self.ctorAllocatorName(op);
        defer self.alloc.free(allocator);
        try self.write("\n");
        try self.ind();
        switch (mode) {
            .static => try self.print("    /// `@static`: the provider's `statics({s}{s}).{s}`.\n", .{ pfx, iface.name, op.name }),
            .ctor => try self.print("    /// `@constructor`: the provider's `constructors({s}{s}).{s}`, allocating through `{s}`.\n", .{ pfx, iface.name, op.name, allocator }),
        }
        try self.ind();
        try self.print("    pub fn {s}(", .{op.name});
        if (mode == .ctor) try self.print("{s}: std.mem.Allocator", .{allocator});
        for (op.params, 0..) |p, i| {
            const pt = try self.idiomParamType(p);
            defer self.alloc.free(pt);
            try self.print("{s}{f}: {s}", .{ if (i == 0 and mode == .static) "" else ", ", zigId(p.name), pt });
        }
        try self.print(") {s} {{\n", .{ret});
        for (op.params) |p| {
            if (idiomNeedsLocal(p)) {
                try self.ind();
                try self.print("        var _lv_{s} = {f};\n", .{ p.name, zigId(p.name) });
            }
        }
        try self.ind();
        try self.print("        return _zidl_provider.{s}({s}{s}).{s}(", .{ if (mode == .ctor) "constructors" else "statics", pfx, iface.name, op.name });
        if (mode == .ctor) try self.write(allocator);
        for (op.params, 0..) |p, i| {
            const lv: ?[]const u8 = if (idiomNeedsLocal(p))
                try std.fmt.allocPrint(self.alloc, "_lv_{s}", .{p.name})
            else
                null;
            defer if (lv) |s| self.alloc.free(s);
            const arg = try self.idiomCallArg(p, lv);
            defer self.alloc.free(arg);
            try self.print("{s}{s}", .{ if (i == 0 and mode == .static) "" else ", ", arg });
        }
        try self.write(");\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// A `@constructor`'s two exports, inside an interface's
    /// `_exportCAbi_*` helper (see `emitCApiExports`): `{C}_{op}`, which
    /// forwards to `{C}_{op}_with_allocator`, which calls the provider's
    /// `constructors(I).{op}(alloc, ...)`. See
    /// docs/design/standalone-construction.md.
    fn emitCApiConstructor(self: *Generator, qual_c_name: []const u8, pfx: []const u8, iface: *const ir.Interface, op: *const ir.Operation) anyerror!void {
        for (op.params) |p| {
            if (typeRefIsEntitySequence(p.type_ref)) return error.UnsupportedConstructorParam;
        }
        // The default-allocator form forwards to the `_with_allocator` one.
        try self.ind();
        try self.print("fn {s}_{s}(", .{ qual_c_name, op.name });
        for (op.params, 0..) |p, i| {
            const pt = try self.cApiExportParamType(p);
            defer self.alloc.free(pt);
            const nullable = std.mem.startsWith(u8, pt, "*const ") or typeRefIsEntityInterface(p.type_ref);
            try self.print("{s}{f}: {s}{s}", .{ if (i == 0) "" else ", ", zigId(p.name), if (nullable) "?" else "", pt });
        }
        try self.write(") callconv(.c) ?*anyopaque {\n");
        try self.ind();
        try self.print("    return {s}_{s}_with_allocator(null", .{ qual_c_name, op.name });
        for (op.params) |p| try self.print(", {f}", .{zigId(p.name)});
        try self.write(");\n");
        try self.ind();
        try self.write("}\n\n");
        try self.emitCApiOpOrCtor(qual_c_name, pfx, iface.name, "", op, .ctor);
    }

    // ── C-API exports (--zig-generate-c-api) ─────────────────────────────────

    // ── C-ABI mirror structs (--zig-generate-c-api + --zig-generate-toml-config,
    // or any plain struct with an unbounded string field crossing the C ABI) ──
    //
    // `pub export fn` parameter/return types for a plain (non-`extern`) struct
    // currently just reuse whatever Zig type this invocation happens to have
    // generated for it (see `cApiTypeRef`'s "other named types" branch) — the
    // *same* type internal Zig code and the native vtable slot use. Several things
    // can make that type's memory layout disagree with the independently
    // generated public C header (`-b c`, a separate zidl invocation over the
    // same IDL with no visibility into this one) for the exact same logical
    // struct (`structCApiLayoutDiffers`):
    //
    //   1. A plain unbounded `string` member is `[]const u8` (a 16-byte slice)
    //      here vs. `char *` (an 8-byte pointer) in the C header.
    //   2. An `@optional` member is `?T` here vs. the bare value gated by a
    //      `_present` bit in the C header.
    //   3. A scalar `long double` is native `f128` here and a byte-aligned
    //      `ZidlFloat128` struct in the C header.
    //   4. A union is a bare (non-`extern`) `{ _d, _u }` here, so every union
    //      crossing gets a mirror: `extern struct { _d, _u: extern union }`.
    //   5. A derived struct holds its base in `_base` here and in C; a base
    //      differing for any reason here makes the derived struct differ.
    //   6. A sequence whose elements differ: C's `_buffer` points at C-layout
    //      elements, so the mirror's sequence points at their mirrors.
    //
    // These apply recursively (`CLayoutWalk`): through members, bases, array
    // and sequence elements, union cases and typedefs, so a struct differs
    // when anything it holds by value does.
    //
    // Any one, alone, means a C/C++/Java caller building a value against
    // the public header and a `pub export fn` reading it as this type read
    // every field at the wrong offset. Confirmed as a real, live bug (not just
    // by inspection) via zzdds's own `create_participant_ex`/
    // `get_default_participant_config` and `DDS_TopicBuiltinTopicData_free`
    // (case 1) — see zzdds/CHANGELOG.md
    // (2026-08-20, C-ABI struct-layout bug).
    //
    // The fix: for any struct that needs one, generate a *separate*,
    // genuinely `extern struct` "C-ABI mirror" — laid out to match what the
    // `-b c` backend independently emits for the same struct (plain scalars/
    // enums unchanged, unbounded strings as `?[*:0]const u8`, `@optional`
    // scalars stored as their bare value gated by a `_present` bitmask field
    // — precisely mirroring `zzdds_UdpConfig`'s own `_present`/plain-field
    // shape, not a Zig-side invention — sequences of non-mirrored elements
    // unchanged, since those already use one canonical `extern struct` shape
    // everywhere, and sequences of mirrored ones re-typed over the mirror) — plus
    // conversion functions, and have `cApiExportTypeRef` use the mirror (not
    // the internal type) for any exported wrapper's own signature.
    // `emitCApiOp` converts at the call site: mirror-in for `in`/`inout`,
    // mirror-out for `inout`/`out` (see its own comment).

    /// Sequential index of `s.members[target_idx]` among `@optional` members
    /// only (0, 1, 2, …) — the bit position in the mirror's `_present` field.
    /// Mirrors the C backend's own `optBitIdxForMember` exactly (see
    /// `src/backend/c.zig`) so the two independently-generated layouts agree
    /// on which bit means what.
    fn cApiMirrorOptBitIdx(s: *const ir.Struct, target_idx: usize) u32 {
        var count: u32 = 0;
        for (s.members[0..target_idx]) |m| {
            if (cApiHasPresentBit(m)) count += 1;
        }
        return count;
    }

    fn structHasOptionalMember(s: *const ir.Struct) bool {
        for (s.members) |m| {
            if (cApiHasPresentBit(m)) return true;
        }
        return false;
    }

    /// As in C: an `@optional` member has a `_present` bit, unless it is
    /// `@external`, which C holds absent as NULL.
    fn cApiHasPresentBit(m: ir.StructMember) bool {
        return m.annotations.is_optional and !m.annotations.is_external;
    }

    /// If `tr` resolves (directly, or through any number of non-array
    /// typedefs) to a named struct needing a C-ABI mirror, returns that
    /// mirror's Zig type name (caller owns the returned slice) — e.g.
    /// `RtpsConfigCAbi`, resolvable exactly where `RtpsConfig` itself is
    /// (same enclosing module block; the mirror is emitted right next to the
    /// struct it mirrors, in `emitStruct`). Returns null for anything else
    /// (a mirror-safe struct, or a non-struct type).
    fn cApiMirrorTypeName(self: *Generator, tr: ir.TypeRef) !?[]u8 {
        switch (tr) {
            .named => |td| switch (td) {
                .struct_ => |st| if (!structCApiLayoutDiffers(st)) return null,
                // No Zig union has C's layout.
                .union_ => {},
                // A map typedef's mirror is its own (`emitMapCApiMirror`).
                .typedef => |t| if (t.dimensions.len != 0) return null else if (t.type_ref != .map) return self.cApiMirrorTypeName(t.type_ref),
                else => return null,
            },
            .map => return try self.anonMapMirrorName(tr),
            else => return null,
        }
        const base = try self.typeRefToZig(tr);
        defer self.alloc.free(base);
        return try std.fmt.allocPrint(self.alloc, "{s}CAbi", .{base});
    }

    /// Whether `tr` crosses the C ABI as a mirror (`cApiMirrorTypeName`).
    fn cApiMirrorWanted(self: *Generator, tr: ir.TypeRef) !bool {
        const name = try self.cApiMirrorTypeName(tr) orelse return false;
        self.alloc.free(name);
        return true;
    }

    /// The struct's name its mirror converters (`{name}FromCAbi`,
    /// `{name}ToCAbi`, `{name}CAbiFree`) are emitted under, from the name
    /// `cApiMirrorTypeName` returned: the struct's own, not a typedef's.
    fn cApiMirrorConvName(mirror_name: []const u8) []const u8 {
        return mirror_name[0 .. mirror_name.len - "CAbi".len];
    }

    /// True if the *internal* struct `tr` resolves to (the one a temporary
    /// `_mir_{name}` local in `emitCApiOp` is converted into) actually has a
    /// generated `.deinit()` to call — i.e. `structNeedsCleanup`, not
    /// `structCApiLayoutDiffers`: a struct can need a mirror purely for an
    /// `@optional` scalar while having nothing to free at all, in which case
    /// it never got a `.deinit()` generated for it in the first place —
    /// calling one would be a compile error, not a no-op.
    fn cApiMirrorInternalNeedsDeinit(self: *Generator, tr: ir.TypeRef) !bool {
        return switch (tr) {
            // The export builds a native map from the C entries.
            .map => true,
            .named => |td| switch (td) {
                .struct_ => |st| self.structNeedsCleanup(st),
                .union_ => |un| self.unionNeedsCleanup(un),
                .typedef => |t| if (t.dimensions.len == 0) t.type_ref == .map or try self.cApiMirrorInternalNeedsDeinit(t.type_ref) else false,
                else => false,
            },
            else => false,
        };
    }

    /// Frees native value `value` of type `tr` with `alloc`: a map's keys and
    /// values too (`zidl_bindings.deinitOwned`), not only its storage.
    fn nativeDeinitStmt(self: *Generator, tr: ir.TypeRef, value: []const u8, alloc: []const u8) ![]u8 {
        if (resolveAlias(tr) == .map) return std.fmt.allocPrint(self.alloc, "zidl_bindings.deinitOwned(&{s}, {s});", .{ value, alloc });
        return std.fmt.allocPrint(self.alloc, "{s}.deinit({s});", .{ value, alloc });
    }

    /// A bounded sequence's C element type (caller owns `elem`): its
    /// elements' mirror, or, for elements C lays out as Zig does, their own
    /// type. Null for any other type, and for `long double` elements, which
    /// `zidl_cdr.Float128Sequence` carries.
    fn cApiBoundedSequence(self: *Generator, tr: ir.TypeRef) !?struct { elem: []u8, mirror: bool } {
        const seq = resolvedSequence(tr) orelse return null;
        if (seq.bound == null or isBinary128Scalar(seq.element.*)) return null;
        if (try self.cApiMirrorTypeName(seq.element.*)) |name| return .{ .elem = name, .mirror = true };
        var walk: CLayoutWalk = .{};
        if (cApiStrChar(resolveAlias(seq.element.*)) != null or walk.elementDiffers(seq.element.*)) {
            const elem = try self.typeRefToZig(seq.element.*);
            defer self.alloc.free(elem);
            if (self.opts.diagnostic) |w| try w.print(
                "Zig: the C ABI does not hold a bounded sequence of {s} yet: its elements' layout differs from C's, and they have no mirror type.",
                .{elem},
            );
            return error.UnsupportedCAbiMirror;
        }
        return .{ .elem = try self.typeRefToZig(seq.element.*), .mirror = false };
    }

    /// For a sequence whose elements cross as mirrors (a struct or union
    /// whose layout differs), the elements' mirror type name (caller owns
    /// it); null for any other type. A sequence of such sequences, or of
    /// arrays of them, has no mirror yet: an error.
    fn cApiMirrorSequenceElement(self: *Generator, tr: ir.TypeRef) !?[]u8 {
        const seq = resolvedSequence(tr) orelse return null;
        if (isBinary128Scalar(seq.element.*)) return null;
        var walk: CLayoutWalk = .{};
        if (!walk.elementDiffers(seq.element.*)) return null;
        if (try self.cApiMirrorTypeName(seq.element.*)) |name| return name;
        // A sequence of sequences of mirrors: the inner one has no named
        // mirror type for the outer's buffer to point at.
        const elem = try self.typeRefToZig(seq.element.*);
        defer self.alloc.free(elem);
        if (self.opts.diagnostic) |w| try w.print(
            "Zig: the C ABI does not hold a sequence of {s} yet: its elements' layout differs from C's, and they have no mirror type.",
            .{elem},
        );
        return error.UnsupportedCAbiMirror;
    }

    /// The mirror's own field type for `tr` — `?[*:0]const u8` for an
    /// unbounded string, portable binary128 for `long double`, or a nested
    /// mirror for a struct that needs one. Other fields reuse their native type.
    fn cApiMirrorFieldType(self: *Generator, tr: ir.TypeRef) ![]u8 {
        if (isBinary128Scalar(tr)) return self.alloc.dupe(u8, "zidl_cdr.Float128");
        switch (resolveAlias(tr)) {
            .string => |bound| return if (bound) |n| std.fmt.allocPrint(self.alloc, "[{d}]u8", .{n + 1}) else self.alloc.dupe(u8, "?[*:0]const u8"),
            .wstring => |bound| return if (bound) |n| std.fmt.allocPrint(self.alloc, "[{d}]u16", .{n + 1}) else self.alloc.dupe(u8, "?[*:0]const u16"),
            else => {},
        }
        if (try self.cApiBoundedSequence(tr)) |bs| {
            defer self.alloc.free(bs.elem);
            return std.fmt.allocPrint(self.alloc, "extern struct {{ _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]{s} = null, _release: bool = false }}", .{bs.elem});
        }
        if (entityInterfaceOf(tr) != null) return self.alloc.dupe(u8, "?*anyopaque");
        if (handleSequence(tr)) return self.alloc.dupe(u8, "extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]?*anyopaque = null, _release: bool = false }");
        if (try self.cApiMirrorSequenceElement(tr)) |elem| {
            defer self.alloc.free(elem);
            return std.fmt.allocPrint(self.alloc, "extern struct {{ _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]{s} = null, _release: bool = false }}", .{elem});
        }
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| return mirror_name;
        return self.typeRefToZig(tr);
    }

    /// A mirror value of `tr` holding nothing: what an unset `@optional`
    /// member, or a fresh one, is.
    fn cApiMirrorZero(self: *Generator, tr: ir.TypeRef) ![]u8 {
        if (isBinary128Scalar(tr)) return self.alloc.dupe(u8, ".{}");
        if (isUnboundedCApiStr(resolveAlias(tr))) return self.alloc.dupe(u8, "null");
        if (isBoundedCApiStr(resolveAlias(tr))) return self.alloc.dupe(u8, "@splat(0)");
        if (entityInterfaceOf(tr) != null) return self.alloc.dupe(u8, "null");
        if (try self.cApiBoundedSequence(tr)) |bs| {
            self.alloc.free(bs.elem);
            return self.alloc.dupe(u8, ".{}");
        }
        if (handleSequence(tr)) return self.alloc.dupe(u8, ".{}");
        if (try self.cApiMirrorSequenceElement(tr)) |elem| {
            self.alloc.free(elem);
            return self.alloc.dupe(u8, ".{}");
        }
        if (try self.cApiMirrorWanted(tr)) return self.alloc.dupe(u8, ".{}");
        return self.defaultForTypeRef(tr);
    }

    /// `m` with the dimensions of the array typedefs its type names folded
    /// into its own, and their element as its type, when those elements'
    /// C layout differs: such an array is mirrored element by element, as
    /// one declared on the member is. Null otherwise (`long double` arrays
    /// fold in `cApiBinary128ArrayDimensions`). Caller frees `dimensions`.
    fn cApiFoldArrayTypedef(self: *Generator, m: ir.StructMember) !?ir.StructMember {
        var tr = m.type_ref;
        var folds = false;
        while (tr == .named and tr.named == .typedef) : (tr = tr.named.typedef.type_ref) {
            if (tr.named.typedef.dimensions.len != 0) folds = true;
        }
        if (!folds or isBinary128Scalar(tr) or !try self.cApiArrayElemDiffers(tr)) return null;
        var dims: std.ArrayList(u64) = .empty;
        errdefer dims.deinit(self.alloc);
        try dims.appendSlice(self.alloc, m.dimensions);
        tr = m.type_ref;
        while (tr == .named and tr.named == .typedef) : (tr = tr.named.typedef.type_ref) {
            try dims.appendSlice(self.alloc, tr.named.typedef.dimensions);
        }
        var out = m;
        out.type_ref = tr;
        out.dimensions = try dims.toOwnedSlice(self.alloc);
        return out;
    }

    fn cApiBinary128ArrayDimensions(self: *Generator, m: ir.StructMember) !?[]u64 {
        if (!@import("codec_validation.zig").isBinary128Array(m.type_ref, m.dimensions.len != 0)) return null;
        var dims: std.ArrayList(u64) = .empty;
        errdefer dims.deinit(self.alloc);
        try dims.appendSlice(self.alloc, m.dimensions);
        var tr = m.type_ref;
        while (tr == .named and tr.named == .typedef) {
            const td = tr.named.typedef;
            try dims.appendSlice(self.alloc, td.dimensions);
            tr = td.type_ref;
        }
        return try dims.toOwnedSlice(self.alloc);
    }

    /// One field declaration inside a `{Struct}CAbi extern struct`. See this
    /// section's own doc comment for the overall shape; mirrors `emitField`'s
    /// structure but substitutes the mirror's own field type/default
    /// conventions (unbounded string → nullable C string, `@optional` → bare
    /// value gated by `_present` instead of a Zig optional).
    fn emitCApiMirrorField(self: *Generator, m: ir.StructMember) !void {
        if (try self.cApiFoldArrayTypedef(m)) |flat| {
            defer self.alloc.free(flat.dimensions);
            return self.emitCApiMirrorField(flat);
        }
        if (m.annotations.is_external) {
            // C points at the C value; NULL is absent, `@optional` or not.
            const pointee = try self.cApiMirrorValueType(m);
            defer self.alloc.free(pointee);
            try self.ind();
            try self.print("    {s}: ?*{s} = null,\n", .{ m.name, pointee });
            return;
        }
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            const field_type = try self.makeArrayType("zidl_cdr.Float128", dims);
            defer self.alloc.free(field_type);
            try self.ind();
            try self.print("    {s}: {s} = ", .{ m.name, field_type });
            for (dims) |_| try self.write("@splat(");
            try self.write(".{}");
            for (dims) |_| try self.write(")");
            try self.write(",\n");
            return;
        }
        if (binary128Sequence(m.type_ref) != null) {
            try self.ind();
            try self.print("    {s}: zidl_cdr.Float128Sequence = .{{}},\n", .{m.name});
            return;
        }
        if (m.dimensions.len > 0) {
            if (!try self.cApiArrayElemDiffers(m.type_ref)) {
                // Elements already extern-compatible in the internal type
                // (including bounded strings): reuse it verbatim, an
                // `@optional` one as its bare value under `_present`.
                return self.emitField(m.name, m.type_ref, m.dimensions, false, m.annotations.default_value);
            }
            try self.ind();
            // Each element in its C layout: a C string, or its mirror; an
            // `@optional` array the same, under `_present`.
            const elem = try self.cApiMirrorFieldType(m.type_ref);
            defer self.alloc.free(elem);
            const elem_default = try self.cApiMirrorZero(m.type_ref);
            defer self.alloc.free(elem_default);
            try self.print("    {s}: ", .{m.name});
            for (m.dimensions) |d| try self.print("[{d}]", .{d});
            try self.print("{s} = ", .{elem});
            for (m.dimensions) |_| try self.write("@splat(");
            try self.write(elem_default);
            for (m.dimensions) |_| try self.write(")");
            try self.write(",\n");
            return;
        }
        if (m.annotations.is_optional) {
            if (isBinary128Scalar(m.type_ref)) {
                try self.ind();
                try self.print("    {s}: zidl_cdr.Float128 = .{{}},\n", .{m.name});
                return;
            }
            if (resolveAlias(m.type_ref) != .base) {
                // Its bare C value, gated by `_present`, as a scalar's.
                const field_type = try self.cApiMirrorFieldType(m.type_ref);
                defer self.alloc.free(field_type);
                const zero = try self.cApiMirrorZero(m.type_ref);
                defer self.alloc.free(zero);
                try self.ind();
                try self.print("    {s}: {s} = {s},\n", .{ m.name, field_type, zero });
                return;
            }
            const zig_type = try self.typeRefToZig(m.type_ref);
            defer self.alloc.free(zig_type);
            // Unset until its `_present` bit is: the type's zero value.
            const zero = try self.defaultForTypeRef(m.type_ref);
            defer self.alloc.free(zero);
            try self.ind();
            try self.print("    {s}: {s} = {s},\n", .{ m.name, zig_type, zero });
            return;
        }
        const field_type = try self.cApiMirrorFieldType(m.type_ref);
        defer self.alloc.free(field_type);
        try self.ind();
        if (isBinary128Scalar(m.type_ref)) {
            if (m.annotations.default_value) |dv| {
                const default = try self.formatDefaultValueZig(dv, m.type_ref);
                defer self.alloc.free(default);
                try self.print("    {s}: {s} = .fromFloat({s}),\n", .{ m.name, field_type, default });
            } else {
                try self.print("    {s}: {s} = .{{}},\n", .{ m.name, field_type });
            }
        } else if (std.mem.eql(u8, field_type, "?[*:0]const u8") or std.mem.eql(u8, field_type, "?[*:0]const u16") or std.mem.eql(u8, field_type, "?*anyopaque")) {
            try self.print("    {s}: {s} = null,\n", .{ m.name, field_type });
        } else if (isBoundedCApiStr(resolveAlias(m.type_ref))) {
            // A bounded string: converted from the native value, which holds
            // its default.
            try self.print("    {s}: {s} = @splat(0),\n", .{ m.name, field_type });
        } else if (m.annotations.default_value) |dv| {
            const dv_str = try self.formatDefaultValueZig(dv, m.type_ref);
            defer self.alloc.free(dv_str);
            try self.print("    {s}: {s} = {s},\n", .{ m.name, field_type, dv_str });
        } else {
            const default = try self.defaultForTypeRef(m.type_ref);
            defer self.alloc.free(default);
            try self.print("    {s}: {s} = {s},\n", .{ m.name, field_type, default });
        }
    }

    /// One statement inside `{Struct}FromCAbi`, converting mirror field `m`
    /// into the internal-typed `out.{m.name}`.
    fn emitCApiMirrorFromCAbiField(self: *Generator, s: *const ir.Struct, m: ir.StructMember, idx: usize) !void {
        if (try self.cApiFoldArrayTypedef(m)) |flat| {
            defer self.alloc.free(flat.dimensions);
            return self.emitCApiMirrorFromCAbiField(s, flat, idx);
        }
        if (m.annotations.is_external) return self.emitCApiExternal("out", "c", m, .from);
        if (!m.annotations.is_optional) return self.emitCApiFromValue("out", "c", m);
        const bit = cApiMirrorOptBitIdx(s, idx);
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            try self.ind();
            try self.print("    out.{s} = null;\n", .{m.name});
            try self.ind();
            try self.print("    if (c._present & (@as(u64, 1) << {d}) != 0) {{\n", .{bit});
            self.depth += 1;
            defer self.depth -= 1;
            try self.ind();
            try self.print("    out.{s} = std.mem.zeroes(@TypeOf(out.{s}.?));\n", .{ m.name, m.name });
            try self.emitCApiMirrorArrayLoop(m.name, dims, "out", "c", .destination, "_o.* = _i.*.toFloat();");
            try self.ind();
            return self.write("}\n");
        }
        if (binary128Sequence(m.type_ref)) |seq| {
            try self.ind();
            try self.print("    out.{s} = if (c._present & (@as(u64, 1) << {d}) != 0) c.{s}.toNative(@TypeOf(out.{s}.?), {}, zidlCAbiFreeAllocator()) else null;\n", .{
                m.name, bit, m.name, m.name, seq.bound != null,
            });
            return;
        }
        if (m.dimensions.len > 0) {
            if (try self.cApiArrayElemDiffers(m.type_ref)) {
                const stmt = (try self.cApiArrayElemStmt(m.type_ref, .from)).?;
                defer self.alloc.free(stmt);
                try self.ind();
                try self.print("    out.{s} = null;\n", .{m.name});
                try self.ind();
                try self.print("    if (c._present & (@as(u64, 1) << {d}) != 0) {{\n", .{bit});
                self.depth += 1;
                defer self.depth -= 1;
                // Every element is written by the loop.
                try self.ind();
                try self.print("    out.{s} = @as(@TypeOf(out.{s}.?), undefined);\n", .{ m.name, m.name });
                try self.emitCApiMirrorArrayLoop(m.name, m.dimensions, "out", "c", .destination, stmt);
                try self.ind();
                return self.write("}\n");
            }
            try self.ind();
            try self.print("    if (c._present & (@as(u64, 1) << {d}) != 0) out.{s} = c.{s};\n", .{ bit, m.name, m.name });
            return;
        }
        if (isBinary128Scalar(m.type_ref)) {
            try self.ind();
            try self.print("    out.{s} = if (c._present & (@as(u64, 1) << {d}) != 0) c.{s}.toFloat() else null;\n", .{ m.name, bit, m.name });
            return;
        }
        const src = try std.fmt.allocPrint(self.alloc, "c.{s}", .{m.name});
        defer self.alloc.free(src);
        const dst_type = try std.fmt.allocPrint(self.alloc, "@TypeOf(out.{s}.?)", .{m.name});
        defer self.alloc.free(dst_type);
        const expr = try self.cApiFromExpr(m.type_ref, src, dst_type);
        defer self.alloc.free(expr);
        try self.ind();
        try self.print("    if (c._present & (@as(u64, 1) << {d}) != 0) out.{s} = {s};\n", .{ bit, m.name, expr });
    }

    /// The statement converting one element of an array of `tr`, whose C
    /// layout differs, between internal `_i`/`_o` and mirror `_i`/`_o`
    /// (`emitCApiMirrorArrayLoop`'s names); null when freeing holds nothing.
    fn cApiArrayElemStmt(self: *Generator, tr: ir.TypeRef, conv: CApiConversion) !?[]u8 {
        const r = resolveAlias(tr);
        if (isUnboundedCApiStr(r) and conv != .from) return try self.alloc.dupe(u8, switch (conv) {
            .to => if (r == .string) "_o.* = zidlCAbiDupeCStr(_i.*);" else "_o.* = zidlCAbiDupeWStr(_i.*);",
            .free => if (r == .string) "zidlCAbiFreeCStr(_o.*);" else "zidlCAbiFreeWStr(_o.*);",
            .from => unreachable,
        });
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| {
            defer self.alloc.free(mirror_name);
            const conv_name = cApiMirrorConvName(mirror_name);
            return try switch (conv) {
                .from => std.fmt.allocPrint(self.alloc, "_o.* = {s}FromCAbi({s}_i);", .{ conv_name, self.cApiProviderArg(tr) }),
                .to => std.fmt.allocPrint(self.alloc, "{s}ToCAbi(_i, _o);", .{conv_name}),
                .free => std.fmt.allocPrint(self.alloc, "{s}CAbiFree(_o);", .{conv_name}),
            };
        }
        return switch (conv) {
            .from => blk: {
                const expr = try self.cApiFromExpr(tr, "_i.*", "@TypeOf(_o.*)");
                defer self.alloc.free(expr);
                break :blk try std.fmt.allocPrint(self.alloc, "_o.* = {s};", .{expr});
            },
            .to => try self.cApiToStmt(tr, "_o.*", "_i.*"),
            .free => try self.cApiFreeStmt(tr, "_o.*"),
        };
    }

    /// Converts mirror value `{src}.{m.name}` into internal `{dst}.{m.name}`;
    /// `m` is a struct member that is not `@optional`, or a union case.
    fn emitCApiFromValue(self: *Generator, dst: []const u8, src: []const u8, m: ir.StructMember) !void {
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            return self.emitCApiMirrorArrayLoop(m.name, dims, dst, src, .neither, "_o.* = _i.*.toFloat();");
        }
        if (binary128Sequence(m.type_ref)) |seq| {
            try self.ind();
            try self.print("    {s}.{s} = {s}.{s}.toNative(@TypeOf({s}.{s}), {}, zidlCAbiFreeAllocator());\n", .{
                dst, m.name, src, m.name, dst, m.name, seq.bound != null,
            });
            return;
        }
        if (m.dimensions.len > 0) {
            if (try self.cApiArrayElemDiffers(m.type_ref)) {
                if (isUnboundedCApiStr(resolveAlias(m.type_ref))) {
                    const expr = try self.cApiStrFromExpr(resolveAlias(m.type_ref), "_i.*");
                    defer self.alloc.free(expr);
                    const stmt = try std.fmt.allocPrint(self.alloc, "_o.* = {s};", .{expr});
                    defer self.alloc.free(stmt);
                    return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, src, .neither, stmt);
                }
                const stmt = if (try self.cApiMirrorTypeName(m.type_ref)) |mirror_name| blk: {
                    defer self.alloc.free(mirror_name);
                    break :blk try std.fmt.allocPrint(self.alloc, "_o.* = {s}FromCAbi({s}_i);", .{ cApiMirrorConvName(mirror_name), self.cApiProviderArg(m.type_ref) });
                } else blk: {
                    const expr = try self.cApiFromExpr(m.type_ref, "_i.*", "@TypeOf(_o.*)");
                    defer self.alloc.free(expr);
                    break :blk try std.fmt.allocPrint(self.alloc, "_o.* = {s};", .{expr});
                };
                defer self.alloc.free(stmt);
                return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, src, .neither, stmt);
            }
            try self.ind();
            try self.print("    {s}.{s} = {s}.{s};\n", .{ dst, m.name, src, m.name });
            return;
        }
        const src_value = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ src, m.name });
        defer self.alloc.free(src_value);
        const dst_type = try std.fmt.allocPrint(self.alloc, "@TypeOf({s}.{s})", .{ dst, m.name });
        defer self.alloc.free(dst_type);
        const expr = try self.cApiFromExpr(m.type_ref, src_value, dst_type);
        defer self.alloc.free(expr);
        try self.ind();
        try self.print("    {s}.{s} = {s};\n", .{ dst, m.name, expr });
    }

    /// The native value of C string (or wide string) pointer `src`: a copy,
    /// empty for NULL.
    fn cApiStrFromExpr(self: *Generator, tr: ir.TypeRef, src: []const u8) ![]u8 {
        const ch = cApiStrChar(tr).?;
        const empty = if (tr == .string) "\"\"" else "&.{}";
        return std.fmt.allocPrint(self.alloc, "if ({s}) |_p| (zidlCAbiFreeAllocator().dupe({s}, std.mem.span(_p)) catch {s}) else {s}", .{ src, ch, empty, empty });
    }

    /// The internal value of mirror value `src` (an lvalue), of type `tr`
    /// with no dimensions and no `long double` sequence; `dst_type` names
    /// the internal type.
    fn cApiFromExpr(self: *Generator, tr: ir.TypeRef, src: []const u8, dst_type: []const u8) ![]u8 {
        if (isBinary128Scalar(tr)) return std.fmt.allocPrint(self.alloc, "{s}.toFloat()", .{src});
        if (isUnboundedCApiStr(resolveAlias(tr))) return self.cApiStrFromExpr(resolveAlias(tr), src);
        if (isBoundedCApiStr(resolveAlias(tr))) return std.fmt.allocPrint(self.alloc, "zidlCAbiBoundedStrFrom({s}, &{s})", .{ dst_type, src });
        if (entityInterfaceOf(tr) != null) {
            const iface = try self.typeRefToZig(tr);
            defer self.alloc.free(iface);
            return std.fmt.allocPrint(self.alloc, "zidlCAbiUnbox({s}, {s}, {s})", .{ self.cabi_provider, iface, src });
        }
        if (try self.cApiBoundedSequence(tr)) |bs| {
            defer self.alloc.free(bs.elem);
            if (!bs.mirror) return std.fmt.allocPrint(self.alloc, "zidlCAbiBoundedSeqFrom({s}, &{s}, null)", .{ dst_type, src });
            if (cApiHoldsInterface(resolvedSequence(tr).?.element.*))
                return std.fmt.allocPrint(self.alloc, "zidlCAbiBoundedSeqFromP({s}, &{s}, {s}, {s}FromCAbi)", .{ dst_type, src, self.cabi_provider, cApiMirrorConvName(bs.elem) });
            return std.fmt.allocPrint(self.alloc, "zidlCAbiBoundedSeqFrom({s}, &{s}, {s}FromCAbi)", .{ dst_type, src, cApiMirrorConvName(bs.elem) });
        }
        if (handleSequence(tr)) return std.fmt.allocPrint(self.alloc, "zidlCAbiHandleSeqFrom({s}, &{s}, {s})", .{ dst_type, src, self.cabi_provider });
        if (try self.cApiMirrorSequenceElement(tr)) |elem| {
            defer self.alloc.free(elem);
            if (cApiHoldsInterface(resolvedSequence(tr).?.element.*))
                return std.fmt.allocPrint(self.alloc, "zidlCAbiSeqFromP({s}, &{s}, {s}, {s}FromCAbi)", .{ dst_type, src, self.cabi_provider, cApiMirrorConvName(elem) });
            return std.fmt.allocPrint(self.alloc, "zidlCAbiSeqFrom({s}, &{s}, {s}FromCAbi)", .{ dst_type, src, cApiMirrorConvName(elem) });
        }
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| {
            defer self.alloc.free(mirror_name);
            return std.fmt.allocPrint(self.alloc, "{s}FromCAbi({s}&{s})", .{ cApiMirrorConvName(mirror_name), self.cApiProviderArg(tr), src });
        }
        if (isAnonymousUnboundedSequence(tr)) return std.fmt.allocPrint(self.alloc, "zidlCAbiSeqClone({s}, &{s})", .{ dst_type, src });
        // A plain assignment would share the buffer, and both sides would
        // free it: `.clone()` exists on every named sequence type for that.
        if (typeRefNeedsSeqDeinit(tr)) return std.fmt.allocPrint(self.alloc, "{s}.clone(zidlCAbiFreeAllocator()) catch .{{}}", .{src});
        return self.alloc.dupe(u8, src);
    }

    /// One statement inside `{Struct}ToCAbi`, converting internal-typed
    /// `v.{m.name}` into the (already-freed, see `emitStructCApiMirror`)
    /// mirror field `out.{m.name}`.
    fn emitCApiMirrorToCAbiField(self: *Generator, s: *const ir.Struct, m: ir.StructMember, idx: usize) !void {
        if (try self.cApiFoldArrayTypedef(m)) |flat| {
            defer self.alloc.free(flat.dimensions);
            return self.emitCApiMirrorToCAbiField(s, flat, idx);
        }
        if (m.annotations.is_external) return self.emitCApiExternal("out", "v", m, .to);
        if (!m.annotations.is_optional) return self.emitCApiToValue("out", "v", m);
        const bit = cApiMirrorOptBitIdx(s, idx);
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            try self.ind();
            try self.print("    if (v.{s} != null) {{\n", .{m.name});
            self.depth += 1;
            defer self.depth -= 1;
            try self.emitCApiMirrorArrayLoop(m.name, dims, "out", "v", .source, "_o.* = .fromFloat(_i.*);");
            try self.ind();
            try self.print("    out._present |= (@as(u64, 1) << {d});\n", .{bit});
            try self.ind();
            return self.write("}\n");
        }
        if (binary128Sequence(m.type_ref)) |seq| {
            try self.ind();
            try self.print("    if (v.{s} != null) {{\n", .{m.name});
            try self.ind();
            try self.print("        out.{s} = zidl_cdr.Float128Sequence.fromNative(&v.{s}.?, {}, zidlCAbiFreeAllocator()) catch .{{}};\n", .{ m.name, m.name, seq.bound != null });
            try self.ind();
            try self.print("        out._present |= (@as(u64, 1) << {d});\n", .{bit});
            try self.ind();
            try self.write("    }\n");
            return;
        }
        if (m.dimensions.len > 0 and try self.cApiArrayElemDiffers(m.type_ref)) {
            const stmt = (try self.cApiArrayElemStmt(m.type_ref, .to)).?;
            defer self.alloc.free(stmt);
            try self.ind();
            try self.print("    if (v.{s} != null) {{\n", .{m.name});
            self.depth += 1;
            defer self.depth -= 1;
            try self.emitCApiMirrorArrayLoop(m.name, m.dimensions, "out", "v", .source, stmt);
            try self.ind();
            try self.print("    out._present |= (@as(u64, 1) << {d});\n", .{bit});
            try self.ind();
            return self.write("}\n");
        }
        if (isBinary128Scalar(m.type_ref)) {
            try self.ind();
            try self.print(
                "    if (v.{s}) |_val| {{ out.{s} = .fromFloat(_val); out._present |= (@as(u64, 1) << {d}); }}\n",
                .{ m.name, m.name, bit },
            );
            return;
        }
        if (m.dimensions.len > 0 or resolveAlias(m.type_ref) == .base) {
            // An optional array of scalars is copied as an optional scalar.
            try self.ind();
            try self.print(
                "    if (v.{s}) |_val| {{ out.{s} = _val; out._present |= (@as(u64, 1) << {d}); }}\n",
                .{ m.name, m.name, bit },
            );
            return;
        }
        const dst = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
        defer self.alloc.free(dst);
        const stmt = try self.cApiToStmt(m.type_ref, dst, "_val.*");
        defer self.alloc.free(stmt);
        try self.ind();
        try self.print("    if (v.{s}) |*_val| {{ {s} out._present |= (@as(u64, 1) << {d}); }}\n", .{ m.name, stmt, bit });
    }

    /// Converts internal value `{src}.{m.name}` into mirror `{dst}.{m.name}`,
    /// which holds nothing yet; `m` is a struct member that is not
    /// `@optional`, or a union case.
    fn emitCApiToValue(self: *Generator, dst: []const u8, src: []const u8, m: ir.StructMember) !void {
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            return self.emitCApiMirrorArrayLoop(m.name, dims, dst, src, .neither, "_o.* = .fromFloat(_i.*);");
        }
        if (binary128Sequence(m.type_ref)) |seq| {
            try self.ind();
            try self.print("    {s}.{s} = zidl_cdr.Float128Sequence.fromNative(&{s}.{s}, {}, zidlCAbiFreeAllocator()) catch .{{}};\n", .{ dst, m.name, src, m.name, seq.bound != null });
            return;
        }
        if (m.dimensions.len > 0) {
            if (try self.cApiArrayElemDiffers(m.type_ref)) {
                if (isUnboundedCApiStr(resolveAlias(m.type_ref))) {
                    const dupe = if (resolveAlias(m.type_ref) == .string) "_o.* = zidlCAbiDupeCStr(_i.*);" else "_o.* = zidlCAbiDupeWStr(_i.*);";
                    return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, src, .neither, dupe);
                }
                const stmt = if (try self.cApiMirrorTypeName(m.type_ref)) |mirror_name| blk: {
                    defer self.alloc.free(mirror_name);
                    break :blk try std.fmt.allocPrint(self.alloc, "{s}ToCAbi(_i, _o);", .{cApiMirrorConvName(mirror_name)});
                } else try self.cApiToStmt(m.type_ref, "_o.*", "_i.*");
                defer self.alloc.free(stmt);
                return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, src, .neither, stmt);
            }
            try self.ind();
            try self.print("    {s}.{s} = {s}.{s};\n", .{ dst, m.name, src, m.name });
            return;
        }
        const dst_value = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ dst, m.name });
        defer self.alloc.free(dst_value);
        const src_value = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ src, m.name });
        defer self.alloc.free(src_value);
        const stmt = try self.cApiToStmt(m.type_ref, dst_value, src_value);
        defer self.alloc.free(stmt);
        try self.ind();
        try self.print("    {s}\n", .{stmt});
    }

    /// The statement storing internal value `src` (an lvalue), of type `tr`
    /// with no dimensions and no `long double` sequence, into mirror lvalue
    /// `dst`, which holds nothing yet.
    fn cApiToStmt(self: *Generator, tr: ir.TypeRef, dst: []const u8, src: []const u8) ![]u8 {
        if (isBinary128Scalar(tr)) return std.fmt.allocPrint(self.alloc, "{s} = .fromFloat({s});", .{ dst, src });
        if (isUnboundedCApiStr(resolveAlias(tr))) return std.fmt.allocPrint(self.alloc, "{s} = {s}({s});", .{ dst, if (resolveAlias(tr) == .string) "zidlCAbiDupeCStr" else "zidlCAbiDupeWStr", src });
        if (isBoundedCApiStr(resolveAlias(tr))) return std.fmt.allocPrint(self.alloc, "zidlCAbiBoundedStrTo(&{s}, &{s});", .{ dst, src });
        if (try self.cApiBoundedSequence(tr)) |bs| {
            defer self.alloc.free(bs.elem);
            if (!bs.mirror) return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiBoundedSeqTo(@TypeOf({s}), &{s}, null);", .{ dst, dst, src });
            return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiBoundedSeqTo(@TypeOf({s}), &{s}, {s}ToCAbi);", .{ dst, dst, src, cApiMirrorConvName(bs.elem) });
        }
        if (entityInterfaceOf(tr) != null) return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiHandle({s});", .{ dst, src });
        if (handleSequence(tr)) return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiHandleSeqTo(@TypeOf({s}), &{s});", .{ dst, dst, src });
        if (try self.cApiMirrorSequenceElement(tr)) |elem| {
            defer self.alloc.free(elem);
            return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiSeqTo(@TypeOf({s}), &{s}, {s}ToCAbi);", .{ dst, dst, src, cApiMirrorConvName(elem) });
        }
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| {
            defer self.alloc.free(mirror_name);
            return std.fmt.allocPrint(self.alloc, "{s}ToCAbi(&{s}, &{s});", .{ cApiMirrorConvName(mirror_name), src, dst });
        }
        if (isAnonymousUnboundedSequence(tr)) return std.fmt.allocPrint(self.alloc, "{s} = zidlCAbiSeqClone(@TypeOf({s}), &{s});", .{ dst, dst, src });
        // An independent clone, not a shallow copy of `src`'s own buffer.
        if (typeRefNeedsSeqDeinit(tr)) return std.fmt.allocPrint(self.alloc, "{s} = {s}.clone(zidlCAbiFreeAllocator()) catch .{{}};", .{ dst, src });
        return std.fmt.allocPrint(self.alloc, "{s} = {s};", .{ dst, src });
    }

    /// One statement inside `{Struct}CAbiFree`, releasing whatever mirror
    /// field `m` currently owns before it's overwritten (or the mirror
    /// itself is done with).
    fn emitCApiMirrorFreeField(self: *Generator, s: *const ir.Struct, m: ir.StructMember, idx: usize) !void {
        if (try self.cApiFoldArrayTypedef(m)) |flat| {
            defer self.alloc.free(flat.dimensions);
            return self.emitCApiMirrorFreeField(s, flat, idx);
        }
        if (m.annotations.is_external) return self.emitCApiExternal("out", null, m, .free);
        if (!m.annotations.is_optional) return self.emitCApiFreeValue("out", m);
        const bit = cApiMirrorOptBitIdx(s, idx);
        if (@import("codec_validation.zig").isBinary128Array(m.type_ref, m.dimensions.len != 0)) return;
        if (binary128Sequence(m.type_ref) != null) {
            try self.ind();
            try self.print("    if (out._present & (@as(u64, 1) << {d}) != 0) out.{s}.deinit(zidlCAbiFreeAllocator());\n", .{ bit, m.name });
            return;
        }
        if (m.dimensions.len > 0) {
            if (!try self.cApiArrayElemDiffers(m.type_ref)) return;
            const stmt = try self.cApiArrayElemStmt(m.type_ref, .free) orelse return;
            defer self.alloc.free(stmt);
            // An absent one's elements are C's to leave as they are.
            try self.ind();
            try self.print("    if (out._present & (@as(u64, 1) << {d}) != 0) {{\n", .{bit});
            self.depth += 1;
            defer self.depth -= 1;
            try self.emitCApiMirrorArrayLoop(m.name, m.dimensions, "out", null, .neither, stmt);
            try self.ind();
            return self.write("}\n");
        }
        const value = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
        defer self.alloc.free(value);
        const stmt = try self.cApiFreeStmt(m.type_ref, value) orelse return;
        defer self.alloc.free(stmt);
        try self.ind();
        try self.print("    if (out._present & (@as(u64, 1) << {d}) != 0) {s}\n", .{ bit, stmt });
    }

    /// Releases what mirror value `{dst}.{m.name}` owns; `m` is a struct
    /// member that is not `@optional`, or a union case.
    fn emitCApiFreeValue(self: *Generator, dst: []const u8, m: ir.StructMember) !void {
        if (@import("codec_validation.zig").isBinary128Array(m.type_ref, m.dimensions.len != 0)) return;
        if (binary128Sequence(m.type_ref) != null) {
            try self.ind();
            try self.print("    {s}.{s}.deinit(zidlCAbiFreeAllocator());\n", .{ dst, m.name });
            return;
        }
        if (m.dimensions.len > 0) {
            if (!try self.cApiArrayElemDiffers(m.type_ref)) return;
            if (isUnboundedCApiStr(resolveAlias(m.type_ref))) {
                const free = if (resolveAlias(m.type_ref) == .string) "zidlCAbiFreeCStr(_o.*);" else "zidlCAbiFreeWStr(_o.*);";
                return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, null, .neither, free);
            }
            const stmt = if (try self.cApiMirrorTypeName(m.type_ref)) |mirror_name| blk: {
                defer self.alloc.free(mirror_name);
                break :blk try std.fmt.allocPrint(self.alloc, "{s}CAbiFree(_o);", .{cApiMirrorConvName(mirror_name)});
            } else try self.cApiFreeStmt(m.type_ref, "_o.*") orelse return;
            defer self.alloc.free(stmt);
            return self.emitCApiMirrorArrayLoop(m.name, m.dimensions, dst, null, .neither, stmt);
        }
        const value = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ dst, m.name });
        defer self.alloc.free(value);
        const stmt = try self.cApiFreeStmt(m.type_ref, value) orelse return;
        defer self.alloc.free(stmt);
        try self.ind();
        try self.print("    {s}\n", .{stmt});
    }

    /// The statement releasing what mirror lvalue `value`, of type `tr` with
    /// no dimensions and no `long double` sequence, owns; null if nothing.
    fn cApiFreeStmt(self: *Generator, tr: ir.TypeRef, value: []const u8) !?[]u8 {
        if (isUnboundedCApiStr(resolveAlias(tr))) return try std.fmt.allocPrint(self.alloc, "{s}({s});", .{ if (resolveAlias(tr) == .string) "zidlCAbiFreeCStr" else "zidlCAbiFreeWStr", value });
        if (isBoundedCApiStr(resolveAlias(tr))) return null;
        if (try self.cApiBoundedSequence(tr)) |bs| {
            defer self.alloc.free(bs.elem);
            if (!bs.mirror) return try std.fmt.allocPrint(self.alloc, "zidlCAbiSeqDeinit(&{s});", .{value});
            return try std.fmt.allocPrint(self.alloc, "zidlCAbiSeqFree(&{s}, {s}CAbiFree);", .{ value, cApiMirrorConvName(bs.elem) });
        }
        // A handle is C's, or an entity's own: nothing here to free.
        if (entityInterfaceOf(tr) != null) return null;
        if (handleSequence(tr)) return try std.fmt.allocPrint(self.alloc, "zidlCAbiSeqDeinit(&{s});", .{value});
        if (try self.cApiMirrorSequenceElement(tr)) |elem| {
            defer self.alloc.free(elem);
            return try std.fmt.allocPrint(self.alloc, "zidlCAbiSeqFree(&{s}, {s}CAbiFree);", .{ value, cApiMirrorConvName(elem) });
        }
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| {
            defer self.alloc.free(mirror_name);
            return try std.fmt.allocPrint(self.alloc, "{s}CAbiFree(&{s});", .{ cApiMirrorConvName(mirror_name), value });
        }
        if (isAnonymousUnboundedSequence(tr)) return try std.fmt.allocPrint(self.alloc, "zidlCAbiSeqDeinit(&{s});", .{value});
        if (typeRefNeedsSeqDeinit(tr)) return try std.fmt.allocPrint(self.alloc, "{s}.deinit(zidlCAbiFreeAllocator());", .{value});
        return null;
    }

    /// Whether an array member's elements, of type `tr`, have a different
    /// C layout: a string (`char *` there, or bounded, `char[N + 1]`), a
    /// bounded sequence, or a struct or union with a mirror; or own a
    /// buffer, which each side frees on its own, as an unbounded sequence
    /// does (an anonymous one is also a type of its own each time it is
    /// spelled). Such an array is mirrored element by element.
    fn cApiArrayElemDiffers(self: *Generator, tr: ir.TypeRef) !bool {
        if (cApiStrChar(resolveAlias(tr)) != null) return true;
        if (entityInterfaceOf(tr) != null) return true;
        if (isAnonymousUnboundedSequence(tr) or typeRefNeedsSeqDeinit(tr)) return true;
        if (try self.cApiBoundedSequence(tr)) |bs| {
            self.alloc.free(bs.elem);
            return true;
        }
        return try self.cApiMirrorWanted(tr);
    }

    /// Runs `stmt` for each element of array member `m`, across all its
    /// dimensions, with `_o` pointing at `dst`'s element and `_i` at
    /// `src`'s (no `_i` when `src` is null).
    fn emitCApiMirrorArrayLoop(self: *Generator, name: []const u8, dims: []const u64, dst: []const u8, src: ?[]const u8, optional: enum { neither, destination, source }, stmt: []const u8) !void {
        const n = dims.len;
        for (0..n) |k| {
            try self.ind();
            for (0..k + 1) |_| try self.write("    ");
            if (k == 0) {
                if (src) |sv| {
                    try self.print("for (&{s}.{s}{s}, &{s}.{s}{s}) |*_o0, *_i0| {{\n", .{
                        dst, name, if (optional == .destination) ".?" else "",
                        sv,  name, if (optional == .source) ".?" else "",
                    });
                } else {
                    try self.print("for (&{s}.{s}) |*_o0| {{\n", .{ dst, name });
                }
            } else if (src != null) {
                try self.print("for (_o{d}, _i{d}) |*_o{d}, *_i{d}| {{\n", .{ k - 1, k - 1, k, k });
            } else {
                try self.print("for (_o{d}) |*_o{d}| {{\n", .{ k - 1, k });
            }
        }
        try self.ind();
        for (0..n + 1) |_| try self.write("    ");
        try self.print("const _o = _o{d};\n", .{n - 1});
        if (src != null) {
            try self.ind();
            for (0..n + 1) |_| try self.write("    ");
            try self.print("const _i = _i{d};\n", .{n - 1});
        }
        try self.ind();
        for (0..n + 1) |_| try self.write("    ");
        try self.print("{s}\n", .{stmt});
        var k = n;
        while (k > 0) : (k -= 1) {
            try self.ind();
            for (0..k) |_| try self.write("    ");
            try self.write("}\n");
        }
    }

    /// Emits `{Struct}CAbi` (the mirror type itself), `{Struct}FromCAbi`
    /// (mirror → internal, allocating via `zidlCAbiFreeAllocator()`),
    /// `{Struct}ToCAbi` (internal → mirror, freeing the mirror's prior
    /// content first — same "free old, write new" contract
    /// `factoryGetDefaultParticipantConfig`'s hand-written Zig already uses
    /// for the internal type), and `{Struct}CAbiFree` (frees a mirror value
    /// on its own, e.g. a local one that's done being read). See this
    /// section's own doc comment for why this exists at all.
    fn emitStructCApiMirror(self: *Generator, s: *const ir.Struct) !void {
        const has_present = structHasOptionalMember(s);
        const name = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.opts.type_prefix, s.name });
        defer self.alloc.free(name);

        try self.ind();
        try self.print("pub const {s}CAbi = extern struct {{\n", .{name});
        // A derived struct holds its base as `_base`, here and in C.
        const base_member: ?ir.StructMember = if (s.base) |b| .{ .name = "_base", .span = s.span, .type_ref = .{ .named = b }, .dimensions = &.{}, .annotations = .{} } else null;
        if (base_member) |bm| {
            const base_type = try self.cApiMirrorFieldType(bm.type_ref);
            defer self.alloc.free(base_type);
            try self.ind();
            try self.print("    _base: {s} = .{{}},\n", .{base_type});
        }
        if (has_present) {
            try self.ind();
            try self.write("    _present: u64 = 0,\n");
        }
        for (s.members) |m| try self.emitCApiMirrorField(m);
        // C's placeholder member: C has no empty struct.
        if (s.base == null and s.members.len == 0) {
            try self.ind();
            try self.write("    _zidl_empty: u8 = 0,\n");
        }
        try self.ind();
        try self.write("};\n\n");

        try self.ind();
        const empty = s.base == null and s.members.len == 0;
        try self.print("pub fn {s}FromCAbi({s}c: *const {s}CAbi) {s} {{\n", .{ name, if (cApiHoldsInterface(.{ .named = .{ .struct_ = @constCast(s) } })) "comptime P: type, " else "", name, name });
        if (empty) {
            try self.ind();
            try self.write("    _ = c;\n");
            try self.ind();
            try self.write("    return .{};\n");
            try self.ind();
            try self.write("}\n\n");
        } else {
            try self.ind();
            try self.print("    var out: {s} = .{{}};\n", .{name});
            if (base_member) |bm| try self.emitCApiFromValue("out", "c", bm);
            for (s.members, 0..) |m, idx| try self.emitCApiMirrorFromCAbiField(s, m, idx);
            try self.ind();
            try self.write("    return out;\n");
            try self.ind();
            try self.write("}\n\n");
        }

        try self.ind();
        try self.print("pub fn {s}ToCAbi(v: *const {s}, out: *{s}CAbi) void {{\n", .{ name, name, name });
        if (empty) {
            try self.ind();
            try self.write("    _ = v;\n");
        }
        try self.ind();
        try self.print("    {s}CAbiFree(out);\n", .{name});
        if (base_member) |bm| try self.emitCApiToValue("out", "v", bm);
        for (s.members, 0..) |m, idx| try self.emitCApiMirrorToCAbiField(s, m, idx);
        try self.ind();
        try self.write("}\n\n");

        try self.ind();
        try self.print("pub fn {s}CAbiFree(out: *{s}CAbi) void {{\n", .{ name, name });
        if (base_member) |bm| try self.emitCApiFreeValue("out", bm);
        for (s.members, 0..) |m, idx| try self.emitCApiMirrorFreeField(s, m, idx);
        try self.ind();
        try self.write("    out.* = .{};\n");
        try self.ind();
        try self.write("}\n\n");
    }

    /// `{Union}CAbi`, laid out as the C header's union (`_d`, then an
    /// `extern union` `_u` of its cases' C values), with the same three
    /// converters as a struct's mirror (`emitStructCApiMirror`), and with
    /// --zig-generate-c-api the `_free` export the C header declares.
    fn emitUnionCApiMirror(self: *Generator, u: *const ir.Union) !void {
        const name = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.opts.type_prefix, u.name });
        defer self.alloc.free(name);
        const disc_zig = try self.typeRefToZig(u.discriminant);
        defer self.alloc.free(disc_zig);
        const disc_default = try self.defaultForTypeRef(u.discriminant);
        defer self.alloc.free(disc_default);
        if (self.opts.zig_generate_c_api) {
            const c_name = try self.cApiQualName(u.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(c_name);
            try self.ind();
            try self.print("pub export fn {s}_free(v: *{s}CAbi) callconv(.c) void {{ {s}CAbiFree(v); }}\n\n", .{ c_name, name, name });
        }

        try self.ind();
        try self.print("pub const {s}CAbi = extern struct {{\n", .{name});
        try self.ind();
        try self.print("    _d: {s} = {s},\n", .{ disc_zig, disc_default });
        try self.ind();
        try self.write("    _u: extern union {\n");
        for (u.cases) |cas| {
            const case_type = try self.cApiMirrorCaseType(cas);
            defer self.alloc.free(case_type);
            try self.ind();
            try self.print("        {s}: {s},\n", .{ cas.name, case_type });
        }
        try self.ind();
        // All zero bits are an empty value of every case.
        try self.write("    } = std.mem.zeroes(@FieldType(@This(), \"_u\")),\n");
        try self.ind();
        try self.write("};\n\n");

        try self.ind();
        try self.print("pub fn {s}FromCAbi({s}c: *const {s}CAbi) {s} {{\n", .{ name, if (cApiHoldsInterface(.{ .named = .{ .union_ = @constCast(u) } })) "comptime P: type, " else "", name, name });
        try self.ind();
        try self.print("    var out: {s} = .{{}};\n", .{name});
        try self.ind();
        try self.write("    out._d = c._d;\n");
        try self.emitUnionCApiSwitch(u, "c._d", .from);
        try self.ind();
        try self.write("    return out;\n");
        try self.ind();
        try self.write("}\n\n");

        try self.ind();
        try self.print("pub fn {s}ToCAbi(v: *const {s}, out: *{s}CAbi) void {{\n", .{ name, name, name });
        try self.ind();
        try self.print("    {s}CAbiFree(out);\n", .{name});
        try self.ind();
        try self.write("    out._d = v._d;\n");
        try self.emitUnionCApiSwitch(u, "v._d", .to);
        try self.ind();
        try self.write("}\n\n");

        try self.ind();
        try self.print("pub fn {s}CAbiFree(out: *{s}CAbi) void {{\n", .{ name, name });
        try self.emitUnionCApiSwitch(u, "out._d", .free);
        try self.ind();
        try self.write("    out.* = .{};\n");
        try self.ind();
        try self.write("}\n\n");
    }

    /// A union case's C value type, as a member of its mirror's `_u`: an
    /// `@external` one points at it.
    fn cApiMirrorCaseType(self: *Generator, cas: ir.UnionCase) ![]u8 {
        const member: ir.StructMember = .{ .name = cas.name, .span = cas.span, .type_ref = cas.type_ref, .dimensions = cas.dimensions, .annotations = .{} };
        const value = try self.cApiMirrorValueType(member);
        if (!cas.annotations.is_external) return value;
        defer self.alloc.free(value);
        return std.fmt.allocPrint(self.alloc, "?*{s}", .{value});
    }

    /// The C value of member (or case) `m`'s type and dimensions, as the
    /// mirror holds it: what an `@external` one points at.
    fn cApiMirrorValueType(self: *Generator, m: ir.StructMember) ![]u8 {
        if (try self.cApiFoldArrayTypedef(m)) |flat| {
            defer self.alloc.free(flat.dimensions);
            const elem = try self.cApiMirrorFieldType(flat.type_ref);
            defer self.alloc.free(elem);
            return self.makeArrayType(elem, flat.dimensions);
        }
        // An array of binary128, through typedefs or not (which the fold
        // above leaves alone).
        if (try self.cApiBinary128ArrayDimensions(m)) |dims| {
            defer self.alloc.free(dims);
            return self.makeArrayType("zidl_cdr.Float128", dims);
        }
        if (m.dimensions.len == 0) {
            if (binary128Sequence(m.type_ref) != null) return self.alloc.dupe(u8, "zidl_cdr.Float128Sequence");
            return self.cApiMirrorFieldType(m.type_ref);
        }
        const elem = if (try self.cApiArrayElemDiffers(m.type_ref)) try self.cApiMirrorFieldType(m.type_ref) else try self.typeRefToZig(m.type_ref);
        defer self.alloc.free(elem);
        return self.makeArrayType(elem, m.dimensions);
    }

    /// Converts (or frees) `@external` member or case `m` of `dst`, from or
    /// to `src`'s: the pointee is allocated and freed with
    /// `zidlCAbiFreeAllocator()`, as C's `_free` frees it, and converted as
    /// a member of its type would be. NULL (or a null pointer here) stays
    /// absent.
    fn emitCApiExternal(self: *Generator, dst: []const u8, src: ?[]const u8, m: ir.StructMember, kind: CApiConversion) !void {
        var pointee = m;
        pointee.name = "*";
        pointee.annotations = .{};
        switch (kind) {
            .from, .to => {
                try self.ind();
                try self.print("    {s}.{s} = null;\n", .{ dst, m.name });
                try self.ind();
                try self.print("    if ({s}.{s}) |_xs| {{\n", .{ src.?, m.name });
                try self.ind();
                try self.print("        if (zidlCAbiFreeAllocator().create(@TypeOf({s}.{s}.?.*))) |_xp| {{\n", .{ dst, m.name });
                self.depth += 2;
                if (kind == .from) {
                    try self.emitCApiFromValue("_xp", "_xs", pointee);
                } else {
                    // A C value holding nothing, for the conversion to free.
                    try self.ind();
                    try self.write("    @memset(std.mem.asBytes(_xp), 0);\n");
                    try self.emitCApiToValue("_xp", "_xs", pointee);
                }
                try self.ind();
                try self.print("    {s}.{s} = _xp;\n", .{ dst, m.name });
                self.depth -= 2;
                try self.ind();
                try self.write("        } else |_| {}\n");
                try self.ind();
                try self.write("    }\n");
            },
            .free => {
                try self.ind();
                try self.print("    if ({s}.{s}) |_xp| {{\n", .{ dst, m.name });
                self.depth += 1;
                try self.emitCApiFreeValue("_xp", pointee);
                try self.ind();
                try self.write("    zidlCAbiFreeAllocator().destroy(_xp);\n");
                self.depth -= 1;
                try self.ind();
                try self.write("    }\n");
            },
        }
    }

    /// The switch on `disc` that converts (or frees) the active case of a
    /// union mirror, one arm per case, as the union's own `deinit` does.
    fn emitUnionCApiSwitch(self: *Generator, u: *const ir.Union, disc: []const u8, kind: CApiConversion) !void {
        try self.ind();
        try self.print("    switch ({s}) {{\n", .{disc});
        var default_case: ?ir.UnionCase = null;
        for (u.cases) |cas| {
            if (isDefaultUnionCase(cas)) {
                default_case = cas;
                continue;
            }
            try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "        ");
            try self.write(" => {\n");
            try self.emitUnionCApiArm(cas, kind);
            try self.ind();
            try self.write("        },\n");
        }
        if (default_case != null or !unionLabelsExhaustive(u)) {
            try self.ind();
            try self.write("        else => {\n");
            if (default_case) |dc| try self.emitUnionCApiArm(dc, kind);
            try self.ind();
            try self.write("        },\n");
        }
        try self.ind();
        try self.write("    }\n");
    }

    fn emitUnionCApiArm(self: *Generator, cas: ir.UnionCase, kind: CApiConversion) !void {
        const plain: ir.StructMember = .{ .name = cas.name, .span = cas.span, .type_ref = cas.type_ref, .dimensions = cas.dimensions, .annotations = .{} };
        const folded = try self.cApiFoldArrayTypedef(plain);
        defer if (folded) |f| self.alloc.free(f.dimensions);
        const member = folded orelse plain;
        self.depth += 2;
        defer self.depth -= 2;
        if (cas.annotations.is_external) {
            if (kind == .from) {
                try self.ind();
                try self.print("    out._u = .{{ .{s} = null }};\n", .{cas.name});
            }
            return switch (kind) {
                .from => self.emitCApiExternal("out._u", "c._u", member, .from),
                .to => self.emitCApiExternal("out._u", "v._u", member, .to),
                .free => self.emitCApiExternal("out._u", null, member, .free),
            };
        }
        switch (kind) {
            .from => {
                // Switch the internal union to the case first (see
                // `emitUnionCaseDeserializeAssign`).
                try self.ind();
                try self.print("    out._u = .{{ .{s} = undefined }};\n", .{cas.name});
                try self.emitCApiFromValue("out._u", "c._u", member);
            },
            // `out` was freed: every case of its `_u` is empty.
            .to => try self.emitCApiToValue("out._u", "v._u", member),
            .free => try self.emitCApiFreeValue("out._u", member),
        }
    }

    /// Emit `pub export fn DDS_X_free(v: *X) callconv(.c) void` for structs that
    /// contain sequence fields allocated by the middleware (identified by _release).
    /// The caller frees via the struct's generated `deinit`, routed through
    /// `zidlCAbiFreeAllocator()` (the process-wide allocator registered via
    /// `zidl_cdr_set_allocator`, falling back to std.heap.c_allocator when none is
    /// registered) rather than a hardcoded allocator — this function has no
    /// entity/owning-op in scope to ask "which allocator produced this value".
    fn emitStructCApiFree(self: *Generator, s: *const ir.Struct) !void {
        const pfx = self.opts.type_prefix;
        const c_name = try self.cApiQualName(s.qualified_name, pfx);
        defer self.alloc.free(c_name);
        try self.ind();
        // A struct needing a C-ABI mirror (see that section's doc comment)
        // must export `_free` over the mirror type too, not the internal
        // one -- this is the exact same exported-signature-vs-caller's-
        // actual-value mismatch `cApiExportTypeRef` fixes for operation
        // params, just for the standalone per-struct `_free` this function
        // emits instead (never routed through `emitCApiOp` at all). Confirmed
        // as a real, separate gap via an actual crash: `create_participant_ex`
        // et al. correctly took the mirror once cApiExportTypeRef was fixed,
        // but a caller's very next `..._free()` call on its own now-mirror-
        // shaped local value still ran the *internal* type's `.deinit()`
        // over it, at the wrong offsets, same as before.
        if (try self.cApiMirrorTypeName(ir.TypeRef{ .named = .{ .struct_ = @constCast(s) } })) |mirror_name| {
            defer self.alloc.free(mirror_name);
            try self.print(
                "pub export fn {s}_free(v: *{s}) callconv(.c) void {{ {s}{s}CAbiFree(v); }}\n\n",
                .{ c_name, mirror_name, pfx, s.name },
            );
            return;
        }
        try self.print(
            "pub export fn {s}_free(v: *{s}{s}) callconv(.c) void {{ v.deinit(zidlCAbiFreeAllocator()); }}\n\n",
            .{ c_name, pfx, s.name },
        );
    }

    /// Emit the `_exportCAbi_{C}` helper of an entity interface: trivial
    /// `callconv(.c)` forwarders for its operations, attributes, upcasts and
    /// constructors, each `@export`ed under its C name when the module's
    /// `exportCAbi` calls the helper. Callback interfaces are handled by
    /// `emitInterface` and produce no C-API export functions.
    fn emitCApiExports(
        self: *Generator,
        iface: *const ir.Interface,
        pfx: []const u8,
        ops: []const ir.Operation,
        attrs: []const ir.Attribute,
    ) anyerror!void {
        if (isCallbackInterface(iface)) return; // struct + noop already emitted by emitInterface

        const qual_c_name = try self.cApiQualName(iface.qualified_name, pfx);
        defer self.alloc.free(qual_c_name);

        // Which zidl_bindings function reconstructs `self` from a boxed handle —
        // same for every export below, computed once here since it only
        // depends on `iface` itself, not on any one operation/attribute/base.
        const self_unbox_fn = cAbiUnboxFnName(iface);

        // An interface with no operations, attributes, bases, constructors or
        // statics has no C functions, so no helper.
        var interface_bases: usize = 0;
        for (iface.bases) |base| {
            if (base == .interface) interface_bases += 1;
        }
        if (ops.len == 0 and attrs.len == 0 and interface_bases == 0 and iface.constructors.len == 0 and iface.statics.len == 0) return;

        // The C functions live in a helper the module's `exportCAbi` calls
        // with the provider (see `emitModuleCApiExport`), so they can use what
        // the provider supplies; each is `@export`ed under its C name.
        const helper = try std.fmt.allocPrint(self.alloc, "_exportCAbi_{s}", .{qual_c_name});
        {
            errdefer self.alloc.free(helper);
            try self.cabi_helpers.append(self.alloc, helper);
        }
        try self.ind();
        try self.print("fn {s}(comptime _Provider: type) void {{\n", .{helper});
        try self.ind();
        try self.write("    const _Exports = struct {\n");
        self.depth += 2;

        // One trivial forwarder per operation.
        for (ops) |op| {
            try self.emitCApiOp(qual_c_name, pfx, iface.name, self_unbox_fn, &op);
        }
        // Getter + optional setter per attribute.
        for (attrs) |attr| {
            try self.emitCApiAttr(qual_c_name, pfx, iface.name, self_unbox_fn, &attr);
        }

        // One upcast forwarder per direct declared base interface, mirroring
        // the native `as_{Base}` vtable slot emitted in `emitInterface`.
        for (iface.bases) |base| {
            if (base != .interface) continue;
            try self.emitCApiAsBase(qual_c_name, pfx, iface.name, self_unbox_fn, base);
        }

        for (iface.constructors) |*op| try self.emitCApiConstructor(qual_c_name, pfx, iface, op);
        for (iface.statics) |*op| try self.emitCApiOpOrCtor(qual_c_name, pfx, iface.name, "", op, .static);

        // Each function ends with a blank line; not the last.
        if (std.mem.endsWith(u8, self.out.items, "\n\n")) self.out.items.len -= 1;
        self.depth -= 2;
        try self.ind();
        try self.write("    };\n");
        // Upcasts alone never refer to `_Provider`.
        if (ops.len == 0 and attrs.len == 0 and iface.constructors.len == 0 and iface.statics.len == 0) {
            try self.ind();
            try self.write("    _ = _Provider;\n");
        }
        for (ops) |op| try self.emitCApiExportLine(qual_c_name, op.name);
        for (attrs) |attr| {
            const getter = try std.fmt.allocPrint(self.alloc, "get_{s}", .{attr.name});
            defer self.alloc.free(getter);
            try self.emitCApiExportLine(qual_c_name, getter);
            if (!attr.readonly) {
                const setter = try std.fmt.allocPrint(self.alloc, "set_{s}", .{attr.name});
                defer self.alloc.free(setter);
                try self.emitCApiExportLine(qual_c_name, setter);
            }
        }
        for (iface.bases) |base| {
            if (base != .interface) continue;
            const base_qual_c_name = try self.cApiQualName(base.interface.qualified_name, pfx);
            defer self.alloc.free(base_qual_c_name);
            const upcast = try std.fmt.allocPrint(self.alloc, "as_{s}", .{base_qual_c_name});
            defer self.alloc.free(upcast);
            try self.emitCApiExportLine(qual_c_name, upcast);
        }
        for (iface.constructors) |*op| {
            try self.emitCApiExportLine(qual_c_name, op.name);
            const with_allocator = try std.fmt.allocPrint(self.alloc, "{s}_with_allocator", .{op.name});
            defer self.alloc.free(with_allocator);
            try self.emitCApiExportLine(qual_c_name, with_allocator);
        }
        for (iface.statics) |*op| try self.emitCApiExportLine(qual_c_name, op.name);
        try self.ind();
        try self.write("}\n\n");
    }

    /// `@export`s `_Exports.{C}_{suffix}` under its own name.
    fn emitCApiExportLine(self: *Generator, qual_c_name: []const u8, suffix: []const u8) anyerror!void {
        try self.ind();
        try self.print("    @export(&_Exports.{s}_{s}, .{{ .name = \"{s}_{s}\" }});\n", .{ qual_c_name, suffix, qual_c_name, suffix });
    }

    /// Emit the C-ABI export wrapper for one `as_{Base}` upcast. Kept separate
    /// from `emitCApiOp` because the two names involved — the native vtable
    /// slot (simple base name, e.g. `as_Entity`) and the exported C symbol
    /// (fully qualified, e.g. `DDS_Topic_as_DDS_Entity`) — are deliberately
    /// different, unlike every other operation where both names match. An
    /// upcast of NULL, or of a nil, is NULL, so upcasts compose with any
    /// handle a C caller holds.
    fn emitCApiAsBase(
        self: *Generator,
        c_name: []const u8,
        pfx: []const u8,
        iface_name: []const u8,
        self_unbox_fn: []const u8,
        base: ir.TypeDecl,
    ) anyerror!void {
        const base_iface = base.interface;
        const base_qual_c_name = try self.cApiQualName(base_iface.qualified_name, pfx);
        defer self.alloc.free(base_qual_c_name);

        try self.ind();
        try self.print("fn {s}_as_{s}(self: ?*anyopaque) callconv(.c) ?*anyopaque {{\n", .{ c_name, base_qual_c_name });
        try self.ind();
        try self.print("    const _self: {s}{s} = {s}({s}{s}, self orelse return null);\n", .{ pfx, iface_name, self_unbox_fn, pfx, iface_name });
        try self.ind();
        try self.print("    const _r = _self.vtable.as_{s}(_self.ptr);\n", .{base_iface.name});
        try self.emitCApiEntityReturn();
        try self.ind();
        try self.write("}\n\n");
    }

    /// True when `tr` names a non-callback (entity) interface — these cross
    /// the `--zig-generate-c-api` boundary as a single boxed opaque pointer
    /// (see `zidl_bindings.boxEntity`/`unboxAs`), uniformly, regardless of whether
    /// the interface has one real implementation or several.
    fn typeRefIsEntityInterface(tr: ir.TypeRef) bool {
        return switch (tr) {
            .named => |td| switch (td) {
                .interface => |iface| !isCallbackInterface(iface),
                else => false,
            },
            else => false,
        };
    }

    /// True when `tr` is a typedef of a bare `sequence<EntityInterface>`
    /// (e.g. DataReaderSeq, ConditionSeq). Unlike sequences of scalars/
    /// strings -- whose native Zig extern struct element size already
    /// matches what c.zig independently declares for the same typedef in
    /// the C header, making the struct naturally C-ABI compatible -- a
    /// sequence of entities is NOT compatible: the native element type is
    /// the full `{ptr, vtable}` fat pointer (16 bytes on 64-bit), while the
    /// C header (generated by a completely separate backend) declares a
    /// single opaque pointer per element (8 bytes). Passing the native
    /// extern struct straight through at the C-ABI export boundary, the way
    /// every other sequence typedef safely can, corrupts memory the moment
    /// a caller inspects more than the first element -- see emitCApiOp's
    /// dedicated handling for these.
    fn typeRefIsEntitySequence(tr: ir.TypeRef) bool {
        const td = seqTypedef(tr) orelse return false;
        return switch (td.type_ref.sequence.element.*) {
            .named => |etd| switch (etd) {
                .interface => |iface| !isCallbackInterface(iface),
                else => false,
            },
            else => false,
        };
    }

    /// Zero-initialized noop constant for a callback struct.
    /// All function pointers are null, so the caller must check before invoking.
    fn emitNoopListener(
        self: *Generator,
        pfx: []const u8,
        iface_name: []const u8,
    ) anyerror!void {
        try self.ind();
        try self.print("pub const noop_{s}: {s}{s} = .{{}};\n\n", .{ iface_name, pfx, iface_name });
    }

    /// Emit the idiomatic Zig helper pair for a @callback interface:
    ///
    ///   pub fn XxxHandlers(comptime Ctx: type) type { ... }
    ///
    /// A comptime-parameterised struct whose fields are Zig-idiomatic callbacks:
    /// `*const fn(*Ctx, EntityType, StatusType) void` (no callconv(.c), status by value).
    ///
    ///   pub fn xxxListener(ctx: anytype, comptime cbs: XxxHandlers(...)) XxxListener { ... }
    ///
    /// Wraps each non-null Zig callback in a comptime-generated callconv(.c) thunk and
    /// returns the C callback struct.  Zero heap allocation — the thunks are compile-time
    /// constants; `ctx` is stored directly as `listener_data`.
    fn emitZigListenerHelpers(
        self: *Generator,
        pfx: []const u8,
        iface_name: []const u8,
        ops: []const ir.Operation,
    ) anyerror!void {
        // A thunk has no provider to give a NULL handle inside a value its
        // nil (see `cApiHoldsInterface`).
        for (ops) |op| for (op.params) |p| {
            if (!cApiHoldsInterface(p.type_ref) or !try self.cApiMirrorWanted(p.type_ref)) continue;
            if (self.opts.diagnostic) |w| try w.print(
                "Zig: {s}{s}::{s}.{s}: the C ABI does not pass a value holding an interface to a listener yet.",
                .{ pfx, iface_name, op.name, p.name },
            );
            return error.UnsupportedCAbiMirror;
        };
        // ── Handlers type ─────────────────────────────────────────────────────
        try self.ind();
        try self.print("pub fn {s}Handlers(comptime Ctx: type) type {{\n", .{iface_name});
        try self.ind();
        try self.write("    return struct {\n");
        for (ops) |op| {
            try self.ind();
            try self.print("        {s}: ?*const fn (*Ctx", .{op.name});
            for (op.params) |p| {
                const zt = try self.typeRefToZig(p.type_ref);
                defer self.alloc.free(zt);
                // A mirrored struct the handler fills in: a pointer to
                // the converted local, copied back after (see the thunk).
                if (slotStringUnit(p.type_ref)) |unit| {
                    // The slot the export's callee gets (see `cApiTypeRef`);
                    // an `in` string, bounded or not, as a slice.
                    if (p.mode == .in_) {
                        try self.print(", []const {s}", .{unit});
                    } else {
                        try self.print(", *[:0]const {s}", .{unit});
                    }
                    continue;
                }
                const by_ptr = p.mode != .in_ and try self.cApiMirrorWanted(p.type_ref);
                try self.print(", {s}{s}", .{ if (by_ptr) "*" else "", zt });
            }
            try self.write(") void = null,\n");
        }
        try self.ind();
        try self.write("    };\n");
        try self.ind();
        try self.write("}\n\n");

        // ── Builder function (lowercase-first iface_name) ─────────────────────
        var fname = try self.alloc.dupe(u8, iface_name);
        defer self.alloc.free(fname);
        fname[0] = std.ascii.toLower(fname[0]);

        try self.ind();
        try self.print(
            "pub fn {s}(ctx: anytype, comptime cbs: {s}Handlers(@TypeOf(ctx.*))) {s}{s} {{\n",
            .{ fname, iface_name, pfx, iface_name },
        );
        try self.ind();
        try self.write("    return .{\n");
        try self.ind();
        try self.write("        .listener_data = ctx,\n");

        for (ops) |op| {
            try self.ind();
            try self.print(
                "        .{s} = if (cbs.{s}) |_cb| struct {{\n",
                .{ op.name, op.name },
            );
            // Capture the comptime callback as a const so the nested fn can use it.
            try self.ind();
            try self.write("            const __h = _cb;\n");
            // Emit the callconv(.c) wrapper function.
            try self.ind();
            try self.write("            fn __thunk(");
            for (op.params, 0..) |p, i| {
                if (i > 0) try self.write(", ");
                const ct = try self.cApiExportTypeRef(p.type_ref, p.mode);
                defer self.alloc.free(ct);
                try self.print("_{s}: {s}", .{ p.name, ct });
            }
            if (op.params.len > 0) try self.write(", ");
            try self.write("__ld: ?*anyopaque) callconv(.c) void {\n");
            // A struct param in its C-ABI mirror (see that section's doc
            // comment): the handler takes the internal type, so convert it
            // into a local for the call, freed after. One the handler fills
            // in (`out`/`inout`) it gets by pointer, and the local is copied
            // back into the caller's mirror after. An `out` param's storage
            // holds nothing yet: it is reset, and the handler starts from
            // the default.
            for (op.params) |p| {
                const mirror_name = try self.cApiMirrorTypeName(p.type_ref) orelse continue;
                defer self.alloc.free(mirror_name);
                const conv = cApiMirrorConvName(mirror_name);
                const inner = try self.typeRefToZig(p.type_ref);
                defer self.alloc.free(inner);
                const needs_deinit = try self.cApiMirrorInternalNeedsDeinit(p.type_ref);
                const kw: []const u8 = if (needs_deinit or p.mode != .in_) "var" else "const";
                try self.ind();
                if (p.mode == .out) {
                    try self.print("                _{s}.* = .{{}};\n", .{p.name});
                    try self.ind();
                    try self.print("                {s} __mir_{s}: {s} = .{{}};\n", .{ kw, p.name, inner });
                } else {
                    try self.print("                {s} __mir_{s}: {s} = {s}FromCAbi(_{s});\n", .{ kw, p.name, inner, conv, p.name });
                }
                if (needs_deinit) {
                    const v = try std.fmt.allocPrint(self.alloc, "__mir_{s}", .{p.name});
                    defer self.alloc.free(v);
                    const stmt = try self.nativeDeinitStmt(p.type_ref, v, "zidlCAbiFreeAllocator()");
                    defer self.alloc.free(stmt);
                    try self.ind();
                    try self.print("                defer {s}\n", .{stmt});
                }
            }
            for (op.params) |p| {
                if (p.mode == .in_) continue;
                const unit = slotStringUnit(p.type_ref) orelse continue;
                const c = try std.fmt.allocPrint(self.alloc, "_{s}", .{p.name});
                defer self.alloc.free(c);
                try self.emitStringSlotOpen(p, unit, c, "                ");
            }
            // Body: call __h with context + params, converting C-ABI types to Zig types.
            try self.ind();
            try self.write("                __h(@ptrCast(@alignCast(__ld))");
            for (op.params) |p| {
                if (try self.cApiMirrorTypeName(p.type_ref)) |mirror_name| {
                    self.alloc.free(mirror_name);
                    try self.print(", {s}__mir_{s}", .{ if (p.mode == .in_) "" else "&", p.name });
                    continue;
                }
                if (p.mode != .in_ and slotStringUnit(p.type_ref) != null) {
                    try self.print(", &__str_{s}", .{p.name});
                    continue;
                }
                const ct = try self.cApiExportTypeRef(p.type_ref, p.mode);
                defer self.alloc.free(ct);
                const is_str = slotStringUnit(p.type_ref) != null;
                // Entity params arrive as a single boxed *anyopaque; Handlers
                // (the idiomatic Zig signature) expects the native fat-pointer
                // handle, so unbox it.
                if (typeRefIsEntityInterface(p.type_ref)) {
                    const pzig = try self.typeRefToZig(p.type_ref);
                    defer self.alloc.free(pzig);
                    const p_unbox_fn = cAbiUnboxFnName(typeRefEntityInterface(p.type_ref).?);
                    try self.print(", {s}({s}, _{s})", .{ p_unbox_fn, pzig, p.name });
                    // Strings arrive as [*:0]const u8; Handlers expects []const u8.
                } else if (is_str) {
                    try self.print(", std.mem.span(_{s})", .{p.name});
                    // Nullable pointer params (callback struct or sequence typedef): unwrap or zero.
                } else if (std.mem.startsWith(u8, ct, "?*const ")) {
                    try self.print(", (if (_{s}) |__q| __q.* else .{{}})", .{p.name});
                    // Non-null pointer params (plain struct or inline sequence): dereference.
                } else if (std.mem.startsWith(u8, ct, "*const ")) {
                    try self.print(", _{s}.*", .{p.name});
                } else {
                    try self.print(", _{s}", .{p.name});
                }
            }
            try self.write(");\n");
            // Back into the caller's mirror, before the locals are freed.
            for (op.params) |p| {
                if (p.mode == .in_) continue;
                if (slotStringUnit(p.type_ref)) |unit| {
                    const c = try std.fmt.allocPrint(self.alloc, "_{s}", .{p.name});
                    defer self.alloc.free(c);
                    try self.emitStringSlotClose(p, unit, c, "                ");
                    continue;
                }
                const mirror_name = try self.cApiMirrorTypeName(p.type_ref) orelse continue;
                defer self.alloc.free(mirror_name);
                try self.ind();
                try self.print("                {s}ToCAbi(&__mir_{s}, _{s});\n", .{ cApiMirrorConvName(mirror_name), p.name, p.name });
            }
            try self.ind();
            try self.write("            }\n");
            try self.ind();
            try self.write("        }.__thunk else null,\n");
        }

        try self.ind();
        try self.write("    };\n");
        try self.ind();
        try self.write("}\n\n");
    }

    /// C callback struct for a @callback interface (matches the C backend layout).
    fn emitCListenerStruct(
        self: *Generator,
        pfx: []const u8,
        iface_name: []const u8,
        ops: []const ir.Operation,
    ) anyerror!void {
        try self.ind();
        try self.print("pub const {s}{s} = extern struct {{\n", .{ pfx, iface_name });
        try self.ind();
        try self.write("    listener_data: ?*anyopaque = null,\n");
        for (ops) |op| {
            try self.ind();
            try self.print("    {s}: ?*const fn (", .{op.name});
            for (op.params, 0..) |p, i| {
                if (i > 0) try self.write(", ");
                const pt = try self.cApiExportTypeRef(p.type_ref, p.mode);
                defer self.alloc.free(pt);
                try self.write(pt);
            }
            if (op.params.len > 0) try self.write(", ");
            try self.write("?*anyopaque) callconv(.c) void = null,\n");
        }
        // Trailing (see c.zig's emitListenerStruct — must stay in sync, same
        // field, same position; this struct is ABI-compatible with the C one
        // and zzdds core itself stores/passes this exact Zig type).
        try self.ind();
        try self.write("    release_listener_data: ?*const fn (?*anyopaque) callconv(.c) void = null,\n");
        try self.ind();
        try self.write("    listener_identity: ?*anyopaque = null,\n");
        try self.ind();
        try self.write("    retain_listener_data: ?*const fn (?*anyopaque) callconv(.c) void = null,\n");
        try self.ind();
        try self.print("}}; // {s}{s}\n\n", .{ pfx, iface_name });
    }

    /// Emit one trivial `callconv(.c)` forwarder for an interface operation,
    /// inside its interface's `_exportCAbi_{C}` helper. Every entity value crossing this boundary —
    /// `self`, entity-typed params, entity-typed returns — is a single boxed
    /// opaque pointer, uniformly, leaf or base interface alike (see
    /// `zidl_bindings.EntityBox`). Params unbox via `zidl_bindings.unboxAs` before
    /// dispatching to the reconstructed native vtable call; entity returns
    /// are obtained via `_r.vtable.get_c_abi_handle(_r.ptr)` — no allocation
    /// in generated code, except for `sequence<EntityInterface>`-typed
    /// params (see `typeRefIsEntitySequence`), which need one temporary
    /// allocation (freed before returning) to bridge the native fat-pointer
    /// element layout to the C-ABI's single-opaque-pointer-per-element one.
    fn emitCApiOp(
        self: *Generator,
        c_name: []const u8,
        pfx: []const u8,
        iface_name: []const u8,
        self_unbox_fn: []const u8,
        op: *const ir.Operation,
    ) anyerror!void {
        return self.emitCApiOpOrCtor(c_name, pfx, iface_name, self_unbox_fn, op, .instance);
    }

    /// `mode`:
    ///   - `.instance`: an operation called through the object passed as `self`.
    ///   - `.ctor`: `op`, a `@constructor`, as the `_with_allocator` form of
    ///     its export (see `emitCApiConstructor`): a function with no receiver
    ///     that resolves the caller's allocator, calls the provider's
    ///     `constructors(I).{op}(alloc, ...)` and returns null when it fails.
    ///   - `.static`: `op`, a `@static`: a function with no receiver that
    ///     calls the provider's `statics(I).{op}(...)`. The builder limits
    ///     its parameters and result to those that need no receiver here.
    /// Parameter and result conversion is shared with instance operations.
    fn emitCApiOpOrCtor(
        self: *Generator,
        c_name: []const u8,
        pfx: []const u8,
        iface_name: []const u8,
        self_unbox_fn: []const u8,
        op: *const ir.Operation,
        mode: enum { instance, ctor, static },
    ) anyerror!void {
        const ctor = mode == .ctor;
        const c_ret = if (ctor) try self.alloc.dupe(u8, "?*anyopaque") else try self.cApiExportOptRetType(op.return_type);
        defer self.alloc.free(c_ret);
        const is_void_ret = std.mem.eql(u8, c_ret, "void");

        try self.ind();
        switch (mode) {
            .ctor => try self.print("fn {s}_{s}_with_allocator(allocator: ?*const zidl_bindings.ZidlAllocator", .{ c_name, op.name }),
            .instance => try self.print("fn {s}_{s}(self: ?*anyopaque", .{ c_name, op.name }),
            .static => try self.print("fn {s}_{s}(", .{ c_name, op.name }),
        }
        for (op.params, 0..) |p, pi| {
            // A static has no leading receiver to follow.
            const sep: []const u8 = if (mode == .static and pi == 0) "" else ", ";
            const pt = try self.cApiExportParamType(p);
            defer self.alloc.free(pt);
            // Struct in-params use ?*const T so C callers can pass null for defaults
            // (DDS convention: null QoS means "use entity-type default QoS").
            // Entity-interface in-params are similarly nullable -- an optional
            // filter/condition param (e.g. dcps.idl's raw op family's
            // `a_condition`) may legitimately have no entity at all; see the
            // unboxing call site below for how a null one becomes the
            // provider's nil.
            if (p.mode == .in_ and (std.mem.startsWith(u8, pt, "*const ") or typeRefIsEntityInterface(p.type_ref))) {
                try self.print("{s}{f}: ?{s}", .{ sep, zigId(p.name), pt });
            } else {
                try self.print("{s}{f}: {s}", .{ sep, zigId(p.name), pt });
            }
        }
        try self.print(") callconv(.c) {s} {{\n", .{c_ret});

        switch (mode) {
            .ctor => {
                try self.ind();
                try self.write("    const _alloc = if (allocator) |_a| zidl_bindings.toAllocator(_a) else zidlCAbiFreeAllocator();\n");
            },
            .instance => {
                try self.ind();
                try self.emitCApiSelf(pfx, iface_name, self_unbox_fn);
            },
            .static => {},
        }

        // Entity-sequence params (DataReaderSeq, ConditionSeq, ...) need a
        // native-shaped temporary to call the vtable slot through -- its
        // real element type is the full {ptr, vtable} fat pointer, not
        // C-ABI compatible (see typeRefIsEntitySequence) -- then per-element
        // boxing into the caller's actual buffer afterward. Every real
        // native implementation of these operations (get_datareaders,
        // WaitSet.wait/get_conditions) already discards whatever the caller
        // passed in before populating results, so there's no "unbox on the
        // way in" need, only "free the caller's prior buffer" (a plain
        // "start clean" contract) and "box on the way out". The anonymous
        // extern struct here is the C-ABI shape c.zig's C backend
        // independently declares for every *Seq typedef (_maximum, _length,
        // a single-opaque-pointer-per-element _buffer, _release) -- it's
        // deliberately untyped/unnamed since it's only ever used to
        // reinterpret the caller's own buffer at this one call site.
        for (op.params) |p| {
            if (!typeRefIsEntitySequence(p.type_ref)) continue;
            const td = seqTypedef(p.type_ref).?;
            const native_ty = try self.qualNameToZig(td.qualified_name);
            defer self.alloc.free(native_ty);
            try self.ind();
            try self.print("    const _cseq_{s}: *extern struct {{ _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]?*anyopaque = null, _release: bool = false }} = @ptrCast(@alignCast({f}));\n", .{ p.name, zigId(p.name) });
            try self.ind();
            // The caller's prior buffer, if any, was itself boxed via this
            // same function's zidlCAbiFreeAllocator()-routed allocation
            // below -- free it the same way. Deliberately NOT routed through
            // `_self.vtable.get_allocator()` even though `_self` is in scope
            // here: this buffer is the *app-owned* boxed buffer (the same
            // one `{Type}_free()` will eventually free -- see below), and
            // that generated free has no entity parameter at all (the OMG C
            // mapping's `_free(ConditionSeq*)` shape), so it can only ever
            // use the process-wide allocator. This allocation must match
            // that free, not the entity's own allocator, or a per-entity fix
            // here would introduce a *new* mismatch instead of closing one.
            try self.print("    if (_cseq_{s}._release) {{ if (_cseq_{s}._buffer) |_ob| zidlCAbiFreeAllocator().free(_ob[0.._cseq_{s}._maximum]); }}\n", .{ p.name, p.name, p.name });
            try self.ind();
            try self.print("    var _native_{s}: {s} = .{{}};\n", .{ p.name, native_ty });
        }

        // An `out` or `inout` string crosses as the C caller's `char **`:
        // the callee gets a slot holding the caller's string (inout) or an
        // empty one (out), and whatever it leaves there goes back to C.
        var has_string_copy_back = false;
        for (op.params) |p| {
            if (p.mode == .in_) continue;
            const unit = slotStringUnit(p.type_ref) orelse continue;
            has_string_copy_back = true;
            const c = try std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)});
            defer self.alloc.free(c);
            try self.emitStringSlotOpen(p, unit, c, "    ");
        }

        // Copy in only for inout. The out pointer can refer to uninitialized C storage.
        var has_binary128_copy_back = false;
        for (op.params) |p| {
            if (p.mode == .in_ or !isBinary128Scalar(p.type_ref)) continue;
            has_binary128_copy_back = true;
            try self.ind();
            if (p.mode == .inout) {
                try self.print("    var _wide_{s}: f128 = {f}.toFloat();\n", .{ p.name, zigId(p.name) });
            } else {
                try self.print("    var _wide_{s}: f128 = 0;\n", .{p.name});
            }
        }

        for (op.params) |p| {
            const seq = namedBinary128Sequence(p.type_ref) orelse continue;
            const writable = p.mode != .in_;
            has_binary128_copy_back = has_binary128_copy_back or writable;
            const native_ty = try self.typeRefToZig(p.type_ref);
            defer self.alloc.free(native_ty);
            const owns_buffer = seq.bound == null;
            const allocator = if (writable and owns_buffer)
                try std.fmt.allocPrint(self.alloc, "_wide_alloc_{s}", .{p.name})
            else
                try self.alloc.dupe(u8, "zidlCAbiFreeAllocator()");
            defer self.alloc.free(allocator);
            if (writable and owns_buffer) {
                try self.ind();
                try self.print("    const {s} = _self.vtable.get_allocator(_self.ptr);\n", .{allocator});
            }
            try self.ind();
            try self.print("    {s} _wide_seq_{s}: {s} = ", .{ if (writable or owns_buffer) "var" else "const", p.name, native_ty });
            if (p.mode == .out) {
                try self.write(".{};\n");
            } else {
                try self.print("if ({f}) |_c| _c.toNative({s}, {}, {s}) else .{{}};\n", .{ zigId(p.name), native_ty, !owns_buffer, allocator });
            }
            if (owns_buffer) {
                try self.ind();
                try self.print("    defer _wide_seq_{s}.deinit({s});\n", .{ p.name, allocator });
            }
        }

        // Struct params needing a C-ABI mirror (see that section's doc
        // comment): the exported signature above already took the mirror
        // type, not the internal one the vtable slot expects — build a real,
        // temporary internal-typed value here (`in`/`inout`: converted from
        // whatever the caller passed; `.in_`'s own `null` means "use the
        // type default", same convention as every other optional struct
        // in-param) and call the vtable through *that*'s address instead.
        for (op.params) |p| {
            const mirror_name = try self.cApiMirrorTypeName(p.type_ref) orelse continue;
            defer self.alloc.free(mirror_name);
            const inner = try self.typeRefToZig(p.type_ref);
            defer self.alloc.free(inner);
            try self.ind();
            const prov: []const u8 = if (cApiHoldsInterface(p.type_ref)) "_Provider, " else "";
            if (p.mode == .in_) {
                try self.print("    var _mir_{s}: {s} = if ({f}) |_m| {s}FromCAbi({s}_m) else .{{}};\n", .{ p.name, inner, zigId(p.name), cApiMirrorConvName(mirror_name), prov });
            } else if (p.mode == .inout) {
                try self.print("    var _mir_{s}: {s} = {s}FromCAbi({s}{f});\n", .{ p.name, inner, cApiMirrorConvName(mirror_name), prov, zigId(p.name) });
            } else {
                // `.out`: the caller's storage is uninitialized/write-only by
                // IDL convention -- FromCAbi-ing it would read garbage as if
                // it were a valid mirror value (a bad string pointer, a
                // corrupt sequence length, etc). Start from the type default
                // instead, same as `.in_`'s "null means default" fallback.
                try self.print("    var _mir_{s}: {s} = .{{}};\n", .{ p.name, inner });
                // The post-call write-back below calls `{Name}ToCAbi`, whose
                // own generated body frees `v`'s *existing* contents first
                // (the same "free old, write new" contract `inout` needs)
                // -- but `v` is that same uninitialized caller storage, so
                // freeing it as-is would scan/free garbage pointers. Reset
                // it to the mirror type's zero value first so that free is
                // a safe no-op, same reasoning as `_mir_{name}` just above.
                try self.ind();
                try self.print("    {f}.* = .{{}};\n", .{zigId(p.name)});
            }
            if (try self.cApiMirrorInternalNeedsDeinit(p.type_ref)) {
                try self.ind();
                // `_mir_{name}` is pure conversion scratch for the duration
                // of this one call -- no entity involved (it's a param's
                // C-ABI-mirror form converted to internal form, not
                // anything an entity produced) -- so the process-wide
                // resolver is the correct target, matching its own
                // allocation via `{Type}FromCAbi` (see
                // emitCApiMirrorFromCAbiField, also routed through
                // zidlCAbiFreeAllocator() now).
                const v = try std.fmt.allocPrint(self.alloc, "_mir_{s}", .{p.name});
                defer self.alloc.free(v);
                const stmt = try self.nativeDeinitStmt(p.type_ref, v, "zidlCAbiFreeAllocator()");
                defer self.alloc.free(stmt);
                try self.print("    defer {s}\n", .{stmt});
            }
        }

        // Initialize write-only descriptors after all snapshots. If an out
        // aliases a readable sequence argument directly, retain its ownership.
        for (op.params) |p| {
            if (p.mode != .out or namedBinary128Sequence(p.type_ref) == null) continue;
            try self.ind();
            try self.print("    if ({f}) |_c| {{\n", .{zigId(p.name)});
            try self.ind();
            try self.write("        ");
            var has_readable = false;
            for (op.params) |other| {
                if (other.mode == .out or namedBinary128Sequence(other.type_ref) == null) continue;
                try self.print("{s}{s} != _c", .{ if (has_readable) " and " else "if (", other.name });
                has_readable = true;
            }
            if (has_readable) try self.write(") ");
            try self.write("_c.* = .{};\n");
            try self.ind();
            try self.write("    }\n");
        }

        const ret_is_binary128 = if (op.return_type) |rt| isBinary128Scalar(rt) else false;
        const ret_binary128_seq = if (op.return_type) |rt| namedBinary128Sequence(rt) else null;
        const ret_is_entity = if (op.return_type) |rt| typeRefIsEntityInterface(rt) else false;
        const ret_mirror_name = if (op.return_type) |rt| try self.cApiMirrorTypeName(rt) else null;
        defer if (ret_mirror_name) |mn| self.alloc.free(mn);
        var has_entity_seq_param = false;
        for (op.params) |p| {
            if (typeRefIsEntitySequence(p.type_ref)) {
                has_entity_seq_param = true;
                break;
            }
        }
        // Same reasoning as `has_entity_seq_param`: an `inout`/`out` mirror
        // param needs its own post-call write-back (mirror-ify the now-
        // updated local value into the caller's buffer) before the function
        // can actually return.
        var has_mirror_out_param = false;
        for (op.params) |p| {
            if (p.mode == .in_) continue;
            if (try self.cApiMirrorTypeName(p.type_ref)) |mn| {
                self.alloc.free(mn);
                has_mirror_out_param = true;
                break;
            }
        }
        // A plain (non-entity, non-void, non-mirror-return) return can't be
        // inlined into the call statement as `return _self.vtable.foo(...)`
        // here: the boxing loop below still needs to run afterward, and a
        // `return` already exits the function. Capture it instead and
        // return it for real once boxing is done.
        const defer_plain_return = (has_entity_seq_param or has_mirror_out_param or has_binary128_copy_back or has_string_copy_back) and !ret_is_entity and !ret_is_binary128 and ret_binary128_seq == null and ret_mirror_name == null and !is_void_ret;

        try self.ind();
        const ret_needs_deinit = if (ret_binary128_seq) |seq| seq.bound == null else ret_mirror_name != null and try self.cApiMirrorInternalNeedsDeinit(op.return_type.?);
        if (ret_is_entity or ret_is_binary128 or ret_binary128_seq != null or ret_mirror_name != null) {
            try self.write(if (ret_needs_deinit) "    var _r = " else "    const _r = ");
        } else if (defer_plain_return) {
            try self.write("    const _ret_status = ");
        } else if (!is_void_ret) {
            try self.write("    return ");
        } else {
            try self.write("    ");
        }
        switch (mode) {
            .ctor => try self.print("_Provider.constructors({s}{s}).{s}(_alloc", .{ pfx, iface_name, op.name }),
            .instance => try self.print("_self.vtable.{s}(_self.ptr", .{op.name}),
            .static => try self.print("_Provider.statics({s}{s}).{s}(", .{ pfx, iface_name, op.name }),
        }
        for (op.params, 0..) |p, pi| {
            const pt = try self.cApiExportParamType(p);
            defer self.alloc.free(pt);
            if (mode != .static or pi > 0) try self.write(", ");
            if (typeRefIsEntitySequence(p.type_ref)) {
                try self.print("&_native_{s}", .{p.name});
            } else if (p.mode != .in_ and slotStringUnit(p.type_ref) != null) {
                try self.print("&__str_{s}", .{p.name});
            } else if (namedBinary128Sequence(p.type_ref) != null) {
                try self.print("&_wide_seq_{s}", .{p.name});
            } else if (isBinary128Scalar(p.type_ref)) {
                if (p.mode == .in_) {
                    try self.print("{f}.toFloat()", .{zigId(p.name)});
                } else {
                    try self.print("&_wide_{s}", .{p.name});
                }
            } else if (typeRefIsEntityInterface(p.type_ref)) {
                const pzig = try self.typeRefToZig(p.type_ref);
                defer self.alloc.free(pzig);
                const p_unbox_fn = cAbiUnboxFnName(typeRefEntityInterface(p.type_ref).?);
                if (p.mode == .in_) {
                    // A NULL entity in-param means "no entity" (see the
                    // signature-emission comment above): the provider's nil
                    // of the parameter's type, which a callee can call
                    // through like any other value.
                    try self.print("if ({f}) |_h| {s}({s}, _h) else _Provider.nil({s})", .{ zigId(p.name), p_unbox_fn, pzig, pzig });
                } else {
                    try self.print("{s}({s}, {f})", .{ p_unbox_fn, pzig, zigId(p.name) });
                }
            } else if (try self.cApiMirrorTypeName(p.type_ref)) |mn| {
                self.alloc.free(mn);
                // `_mir_{name}` (declared above) is the real internal-typed
                // value the vtable slot expects -- call through its address,
                // never the mirror pointer the exported signature took.
                try self.print("&_mir_{s}", .{p.name});
            } else if (p.mode == .in_ and std.mem.startsWith(u8, pt, "*const ")) {
                // Substitute the type default when caller passes null.
                try self.print("{f} orelse &.{{}}", .{zigId(p.name)});
            } else {
                try self.print("{f}", .{zigId(p.name)});
            }
        }
        try self.write(if (ctor) ") catch return null;\n" else ");\n");

        // Write the (now vtable-updated, for inout/out) local internal value
        // back into the caller's mirror buffer -- see the pre-call comment
        // above. `.in_`-only params have nothing to write back (the caller's
        // buffer is `*const`, and `has_mirror_out_param` above already
        // excludes them from needing `defer_plain_return` for this reason).
        for (op.params) |p| {
            if (p.mode == .in_) continue;
            if (slotStringUnit(p.type_ref)) |unit| {
                const c = try std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)});
                defer self.alloc.free(c);
                try self.emitStringSlotClose(p, unit, c, "    ");
                continue;
            }
            if (isBinary128Scalar(p.type_ref)) {
                try self.ind();
                try self.print("    {f}.* = .fromFloat(_wide_{s});\n", .{ zigId(p.name), p.name });
                continue;
            }
            if (namedBinary128Sequence(p.type_ref)) |seq| {
                try self.ind();
                try self.print("    if ({f}) |_c| {{\n", .{zigId(p.name)});
                try self.ind();
                try self.write("        _c.deinit(zidlCAbiFreeAllocator());\n");
                try self.ind();
                try self.print("        _c.* = zidl_cdr.Float128Sequence.fromNative(&_wide_seq_{s}, {}, zidlCAbiFreeAllocator()) catch .{{}};\n", .{ p.name, seq.bound != null });
                try self.ind();
                try self.write("    }\n");
                continue;
            }
            const mirror_name = try self.cApiMirrorTypeName(p.type_ref) orelse continue;
            defer self.alloc.free(mirror_name);
            try self.ind();
            try self.print("    {s}ToCAbi(&_mir_{s}, {f});\n", .{ cApiMirrorConvName(mirror_name), p.name, zigId(p.name) });
        }

        // Box each result element (native fat pointer -> single opaque C-ABI
        // handle, via the same `.vtable.get_c_abi_handle(.ptr)` convention
        // used everywhere else an entity crosses this boundary) and hand the
        // caller back a C-ABI-shaped seq.
        //
        // Two buffers here, two different allocator sources -- not a
        // uniform choice, deliberately:
        // - The **native temporary**'s own buffer (`_native_{name}._buffer`,
        //   freed below) is allocated *internally* by the vtable call itself
        //   (e.g. `WaitSet.wait()`'s real Zig implementation, via its own
        //   `self.alloc`) and never leaves this function -- boxed into
        //   `_bb`/`_boxed_{name}` and freed within this same call. Since the
        //   real allocation is provably the receiver's own allocator, and
        //   nothing else ever touches it, freeing it via
        //   `_self.vtable.get_allocator(_self.ptr)` is both correct and
        //   necessary -- this was the actual crash site the ConditionSeq fix
        //   found (a `gdb bt`-traced mismatch when the entity's real
        //   allocator differed from the process default). See
        //   zzdds/docs/design/generated-class-lifecycle-design.md, Decisions
        //   log item 5.
        // - `_bb`/`_boxed_{name}` (allocated below, handed to the caller as
        //   the returned seq's `_buffer`) is **app-owned** -- the caller
        //   later frees it through the generated standalone `{Type}_free()`
        //   export (emitTypedef's is_entity_seq branch), which has no
        //   entity parameter at all (the OMG C mapping's
        //   `_free(ConditionSeq*)` shape has nowhere to put one). That free
        //   can only ever use the process-wide zidlCAbiFreeAllocator(), so
        //   this allocation must match it -- routing it through the
        //   entity's own allocator instead would swap one mismatch for
        //   another. This is the specific, narrower limitation Decisions
        //   log item 5 still leaves open: correct as long as an entity's
        //   own configured allocator (`..._with_allocator`) matches whatever
        //   is registered process-wide (`zidl_cdr_set_allocator`) -- true
        //   for every existing example, not structurally enforced. Closing
        //   it fully would need `{Type}_free()` itself to take an entity
        //   parameter, a real C-ABI shape change out of scope here.
        for (op.params) |p| {
            if (!typeRefIsEntitySequence(p.type_ref)) continue;
            try self.ind();
            try self.print("    var _boxed_{s}: ?[*]?*anyopaque = null;\n", .{p.name});
            try self.ind();
            try self.print("    if (_native_{s}._length > 0) {{\n", .{p.name});
            try self.ind();
            try self.print("        const _bb = zidlCAbiFreeAllocator().alloc(?*anyopaque, _native_{s}._length) catch @panic(\"out of memory boxing entity sequence\");\n", .{p.name});
            try self.ind();
            try self.print("        for (_native_{s}._buffer.?[0.._native_{s}._length], 0..) |_e, _i| {{ _bb[_i] = if (_e.ptr == zidl_bindings.NIL_PTR) null else _e.vtable.get_c_abi_handle(_e.ptr); }}\n", .{ p.name, p.name });
            try self.ind();
            try self.print("        _boxed_{s} = _bb.ptr;\n", .{p.name});
            try self.ind();
            try self.write("    }\n");
            try self.ind();
            try self.print("    if (_native_{s}._release) {{ if (_native_{s}._buffer) |_ob| _self.vtable.get_allocator(_self.ptr).free(_ob[0.._native_{s}._maximum]); }}\n", .{ p.name, p.name, p.name });
            try self.ind();
            try self.print("    _cseq_{s}.* = .{{ ._maximum = _native_{s}._length, ._length = _native_{s}._length, ._buffer = _boxed_{s}, ._release = _native_{s}._length > 0 }};\n", .{ p.name, p.name, p.name, p.name, p.name });
        }

        if (ret_is_entity) {
            try self.emitCApiEntityReturn();
        } else if (ret_is_binary128) {
            try self.ind();
            try self.write("    return .fromFloat(_r);\n");
        } else if (ret_binary128_seq) |seq| {
            if (ret_needs_deinit) {
                try self.ind();
                try self.write("    defer _r.deinit(_self.vtable.get_allocator(_self.ptr));\n");
            }
            try self.ind();
            try self.print("    return zidl_cdr.Float128Sequence.fromNative(&_r, {}, zidlCAbiFreeAllocator()) catch .{{}};\n", .{seq.bound != null});
        } else if (ret_mirror_name) |mn| {
            try self.ind();
            try self.print("    var _mir_ret: {s} = .{{}};\n", .{mn});
            try self.ind();
            try self.print("    {s}ToCAbi(&_r, &_mir_ret);\n", .{cApiMirrorConvName(mn)});
            if (ret_needs_deinit) {
                try self.ind();
                // Unlike `_mir_{name}` above, `_r` is NOT conversion scratch
                // -- it's the direct result of `_self.vtable.{op}(_self.ptr,
                // ...)`, i.e. the entity's own native operation return
                // value. Per this codebase's allocator convention (every
                // allocation traces to a `self.alloc` set at construction),
                // any owned fields on it were allocated via the entity's
                // own allocator, which can be a per-entity custom one
                // (zzdds_create_factory_with_allocator). Freeing it via a
                // hardcoded/process-wide allocator instead of the entity's
                // own is the same bug class as the ConditionSeq fix's root
                // cause -- `_self` is already in scope here and already
                // carries `get_allocator` (see that fix's Decisions log item
                // 5), so use it. No real dcps.idl/zzdds.idl operation
                // returns a mirror-needing struct by value today (see this
                // function's own test) -- found by design-review reading,
                // not a crash report -- but the generator must still be
                // correct for one that does.
                const stmt = try self.nativeDeinitStmt(op.return_type.?, "_r", "_self.vtable.get_allocator(_self.ptr)");
                defer self.alloc.free(stmt);
                try self.print("    {s}\n", .{stmt});
            }
            try self.ind();
            try self.write("    return _mir_ret;\n");
        } else if (defer_plain_return) {
            try self.ind();
            try self.write("    return _ret_status;\n");
        }

        try self.ind();
        try self.write("}\n\n");
    }

    /// Emit trivial `callconv(.c)` getter and optional setter forwarders for
    /// an attribute, inside its interface's `_exportCAbi_{C}` helper. See
    /// `emitCApiOp` for the entity boxing/unboxing convention.
    fn emitCApiAttr(
        self: *Generator,
        c_name: []const u8,
        pfx: []const u8,
        iface_name: []const u8,
        self_unbox_fn: []const u8,
        attr: *const ir.Attribute,
    ) anyerror!void {
        const c_at = try self.cApiExportRetType(attr.type_ref);
        defer self.alloc.free(c_at);
        const at_is_entity = typeRefIsEntityInterface(attr.type_ref);

        try self.ind();
        try self.print("fn {s}_get_{s}(self: ?*anyopaque) callconv(.c) {s} {{\n", .{ c_name, attr.name, c_at });
        try self.ind();
        try self.emitCApiSelf(pfx, iface_name, self_unbox_fn);
        try self.ind();
        if (at_is_entity) {
            try self.print("    const _r = _self.vtable.get_{s}(_self.ptr);\n", .{attr.name});
            try self.emitCApiEntityReturn();
        } else {
            try self.print("    return _self.vtable.get_{s}(_self.ptr);\n", .{attr.name});
        }
        try self.ind();
        try self.write("}\n\n");

        if (!attr.readonly) {
            const c_param = try self.cApiExportTypeRef(attr.type_ref, .in_);
            defer self.alloc.free(c_param);
            try self.ind();
            // An entity value, like an entity in-param, may be NULL.
            try self.print("fn {s}_set_{s}(self: ?*anyopaque, value: {s}{s}) callconv(.c) void {{\n", .{ c_name, attr.name, if (at_is_entity) "?" else "", c_param });
            try self.ind();
            try self.emitCApiSelf(pfx, iface_name, self_unbox_fn);
            try self.ind();
            if (at_is_entity) {
                const at_zig = try self.typeRefToZig(attr.type_ref);
                defer self.alloc.free(at_zig);
                const val_unbox_fn = cAbiUnboxFnName(typeRefEntityInterface(attr.type_ref).?);
                try self.print("    _self.vtable.set_{s}(_self.ptr, if (value) |_h| {s}({s}, _h) else _Provider.nil({s}));\n", .{ attr.name, val_unbox_fn, at_zig, at_zig });
            } else {
                try self.print("    _self.vtable.set_{s}(_self.ptr, value);\n", .{attr.name});
            }
            try self.ind();
            try self.write("}\n\n");
        }
    }

    /// The `_self` line of a C function, already indented: its handle
    /// unboxed, or the provider's nil when the handle is NULL.
    fn emitCApiSelf(self: *Generator, pfx: []const u8, iface_name: []const u8, self_unbox_fn: []const u8) anyerror!void {
        try self.print("    const _self: {s}{s} = if (self) |_h| {s}({s}{s}, _h) else _Provider.nil({s}{s});\n", .{ pfx, iface_name, self_unbox_fn, pfx, iface_name, pfx, iface_name });
    }

    /// Returns `_r`, an entity result: NULL for a nil, else its handle.
    fn emitCApiEntityReturn(self: *Generator) anyerror!void {
        try self.ind();
        try self.write("    if (_r.ptr == zidl_bindings.NIL_PTR) return null;\n");
        try self.ind();
        try self.write("    return _r.vtable.get_c_abi_handle(_r.ptr);\n");
    }

    /// If `tr` refers to a listener interface, return that interface; else null.
    /// Used to detect listener parameters that need CXxxListenerAdapter treatment.
    /// Returns true when the interface bears `@callback`, meaning the generator should
    /// produce a C callback struct instead of a fat-pointer vtable entity.
    fn isCallbackInterface(iface: *const ir.Interface) bool {
        return interface.isCallbackInterface(iface);
    }

    /// True for `@shared_c_abi_box` interfaces — see `ir.hasSharedCAbiBox`'s
    /// doc comment. Drives both whether `emitInterface` generates a nested
    /// `CAbiViews` type and which unboxing function (`cAbiUnboxFnName`)
    /// generated C-ABI export wrappers call for a value of this type.
    fn hasSharedCAbiBox(iface: *const ir.Interface) bool {
        return interface.hasSharedCAbiBox(iface);
    }

    /// If `tr` names a non-callback (entity) interface, return its IR node;
    /// else null. Like `typeRefIsEntityInterface` but returns the interface
    /// itself instead of a bool, for callers (`cAbiUnboxFnName`'s callers)
    /// that need to inspect it (e.g. `hasSharedCAbiBox`).
    /// `P, ` (or `_Provider, ` in the export layer) when a mirror of `tr`
    /// converts from C through the provider, else nothing.
    fn cApiProviderArg(self: *Generator, tr: ir.TypeRef) []const u8 {
        if (!cApiHoldsInterface(tr)) return "";
        return if (std.mem.eql(u8, self.cabi_provider, "_Provider")) "_Provider, " else "P, ";
    }

    fn typeRefEntityInterface(tr: ir.TypeRef) ?*const ir.Interface {
        return switch (tr) {
            .named => |td| switch (td) {
                .interface => |iface| if (!isCallbackInterface(iface)) iface else null,
                else => null,
            },
            else => null,
        };
    }

    /// Which `zidl_bindings` function generated code should call to reconstruct a
    /// native fat-pointer value of type `iface` from a boxed C-ABI handle:
    /// the plain per-view `unboxAs` normally, or `unboxAsView` for
    /// `@shared_c_abi_box` interfaces (see `ir.hasSharedCAbiBox`), whose
    /// boxes hold a `CAbiViews` pointer instead of a bare `Vtable` pointer.
    fn cAbiUnboxFnName(iface: *const ir.Interface) []const u8 {
        return if (hasSharedCAbiBox(iface)) "zidl_bindings.unboxAsView" else "zidl_bindings.unboxAs";
    }

    /// If `tr` is a named typedef whose underlying type is a sequence, return that typedef.
    /// Used to detect sequence parameters that need C_XxxSeq ↔ ArrayListUnmanaged conversion.
    fn seqTypedef(tr: ir.TypeRef) ?*const ir.Typedef {
        return switch (tr) {
            .named => |td| switch (td) {
                .typedef => |t| switch (t.type_ref) {
                    .sequence => t,
                    else => null,
                },
                else => null,
            },
            else => null,
        };
    }

    /// True when `tr` is a type that maps to a C scalar — base types, and typedef chains
    /// that ultimately resolve to a base type (e.g. `DomainId_t = uint32_t`).
    /// These can be passed by value in `callconv(.c)` functions; non-primitive named types
    /// (structs, unions) must be passed by pointer.
    fn isCApiPrimitive(tr: ir.TypeRef) bool {
        return switch (tr) {
            .base => true,
            .named => |td| switch (td) {
                .typedef => |t| isCApiPrimitive(t.type_ref),
                .enum_, .bitmask, .bitset => true,
                else => false,
            },
            else => false,
        };
    }

    /// C-ABI qualified name: `DDS::DomainParticipant` → `DDS_DomainParticipant`.
    fn cApiQualName(self: *Generator, qname: []const u8, pfx: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qname, pfx);
    }

    /// C-ABI parameter type for `pub export fn`: string → sentinel pointer,
    /// named struct/union → pointer, everything else same as vtable type.
    fn cApiParamType(self: *Generator, p: ir.Parameter) ![]u8 {
        return self.cApiTypeRef(p.type_ref, p.mode);
    }

    // ── C-ABI-boundary-facing type overrides ──────────────────────────────────
    //
    // `cApiTypeRef`/`cApiRetType`/`cApiParamType` above return the *native*
    // type for entity interfaces (the real `{ptr, vtable}` fat pointer) — they
    // also serve the native vtable slot and idiomatic forwarding-method
    // declarations, which must keep dealing in real values internally.
    //
    // Anything that actually crosses `callconv(.c)` — a `pub export fn`'s own
    // signature, or a `@callback` thunk's signature — narrows entity
    // interfaces down to a single boxed `*anyopaque` instead (see
    // `zidl_bindings.EntityBox`, `typeRefIsEntityInterface`). These wrappers apply
    // that narrowing on top of the native functions above.

    fn cApiExportTypeRef(self: *Generator, tr: ir.TypeRef, mode: ir.ParamMode) ![]u8 {
        if (isBinary128Scalar(tr)) {
            return self.alloc.dupe(u8, switch (mode) {
                .in_ => "zidl_cdr.Float128",
                .out, .inout => "*zidl_cdr.Float128",
            });
        }
        if (namedBinary128Sequence(tr) != null) {
            return self.alloc.dupe(u8, switch (mode) {
                .in_ => "*const zidl_cdr.Float128Sequence",
                .out, .inout => "?*zidl_cdr.Float128Sequence",
            });
        }
        if (typeRefIsEntityInterface(tr)) return self.alloc.dupe(u8, "*anyopaque");
        if (typeRefIsEntitySequence(tr)) return self.alloc.dupe(u8, "*anyopaque");
        if (mode != .in_) if (slotStringUnit(tr)) |unit| return std.fmt.allocPrint(self.alloc, "*?[*:0]{s}", .{unit});
        try self.rejectUnlaidParam(tr);
        // A plain struct needing a C-ABI mirror (see that section's doc
        // comment) must use the mirror's own type here, not the internal
        // one `cApiTypeRef` would otherwise return — this is the one place
        // that actually matters: the *exported* `pub export fn` signature is
        // what a C/C++/Java caller's own header-shaped value gets read as.
        // `emitCApiOp` converts to/from the internal type right after
        // unboxing `self`. A `@callback` struct field takes the mirror the
        // same way (its C caller passes the C layout), and the Zig handler
        // thunk converts it (`emitZigListenerHelpers`).
        if (try self.cApiMirrorTypeName(tr)) |mirror_name| {
            defer self.alloc.free(mirror_name);
            return switch (mode) {
                .in_ => std.fmt.allocPrint(self.alloc, "*const {s}", .{mirror_name}),
                .out, .inout => std.fmt.allocPrint(self.alloc, "*{s}", .{mirror_name}),
            };
        }
        return self.cApiTypeRef(tr, mode);
    }

    /// Refuses a parameter or result type Zig would pass in a layout other
    /// than C's, having no mirror of its own yet: a sequence or array typedef
    /// of elements that cross as mirrors, and a bounded sequence (a
    /// `BoundedArray` in Zig). A bounded string typedef passes as a string
    /// (`ir` gives the operation the string itself).
    fn rejectUnlaidParam(self: *Generator, tr: ir.TypeRef) !void {
        // An array typedef of elements C lays out differently: C passes an
        // array of their C values.
        const as_member: ir.StructMember = .{ .name = "", .span = undefined, .type_ref = tr, .dimensions = &.{}, .annotations = .{} };
        if (try self.cApiFoldArrayTypedef(as_member)) |flat| {
            defer self.alloc.free(flat.dimensions);
            const elem = try self.typeRefToZig(flat.type_ref);
            defer self.alloc.free(elem);
            if (self.opts.diagnostic) |w| try w.print(
                "Zig: the C ABI does not pass an array of {s} as a parameter or result yet: its elements' layout differs from C's.",
                .{elem},
            );
            return error.UnsupportedCAbiMirror;
        }
        const seq = resolvedSequence(tr) orelse return;
        if (isBinary128Scalar(seq.element.*)) return;
        // A sequence of handles: the export boxes and unboxes each.
        if (typeRefIsEntitySequence(tr) and seq.bound == null) return;
        if (seq.bound != null) {
            if (self.opts.diagnostic) |w| try w.print(
                "Zig: the C ABI does not pass a bounded sequence as a parameter or result yet: C holds it as an unbounded one.",
                .{},
            );
            return error.UnsupportedCAbiMirror;
        }
        var walk: CLayoutWalk = .{};
        if (!walk.elementDiffers(seq.element.*)) return;
        const elem = try self.typeRefToZig(seq.element.*);
        defer self.alloc.free(elem);
        if (self.opts.diagnostic) |w| try w.print(
            "Zig: the C ABI does not pass a sequence of {s} as a parameter or result yet: its elements' layout differs from C's.",
            .{elem},
        );
        return error.UnsupportedCAbiMirror;
    }

    /// Declares `__str_{name}`, the slot an `out` or `inout` string
    /// parameter's callee fills, from C's `char **` `c`: the caller's string
    /// for `inout` (NULL reads as empty), an empty one for `out`, whose C
    /// storage is never read. `__empty_{name}` records whether the caller's
    /// string was empty: the callee may free it, so it is not read after.
    /// Locals start with two underscores: no IDL name starts with one, and
    /// a listener thunk's parameters are `_{name}`.
    fn emitStringSlotOpen(self: *Generator, p: ir.Parameter, unit: []const u8, c: []const u8, indent: []const u8) !void {
        try self.ind();
        if (p.mode == .inout) {
            try self.print("{s}const __in_{s} = {s}.*;\n", .{ indent, p.name, c });
            try self.ind();
            try self.print("{s}var __str_{s}: [:0]const {s} = if (__in_{s}) |__p| std.mem.span(__p) else &[_:0]{s}{{}};\n", .{ indent, p.name, unit, p.name, unit });
            try self.ind();
            try self.print("{s}const __empty_{s} = __str_{s}.len == 0;\n", .{ indent, p.name, p.name });
        } else {
            try self.print("{s}var __str_{s}: [:0]const {s} = &[_:0]{s}{{}};\n", .{ indent, p.name, unit, unit });
        }
    }

    /// Hands `__str_{name}` back to C's `char **` `c`. An empty string is
    /// never the callee's to free, so an allocated empty one the caller
    /// passed is freed here when replaced; C gets an allocated string back,
    /// never a literal.
    fn emitStringSlotClose(self: *Generator, p: ir.Parameter, unit: []const u8, c: []const u8, indent: []const u8) !void {
        const narrow = std.mem.eql(u8, unit, "u8");
        const dupe = if (narrow) "zidlCAbiDupeCStr" else "zidlCAbiDupeWStr";
        const free = if (narrow) "zidlCAbiFreeCStr" else "zidlCAbiFreeWStr";
        const value = try std.fmt.allocPrint(self.alloc, "if (__str_{s}.len != 0) @constCast(__str_{s}.ptr) else @constCast({s}(&[_]{s}{{}}))", .{ p.name, p.name, dupe, unit });
        defer self.alloc.free(value);
        try self.ind();
        if (p.mode == .inout) {
            try self.print("{s}if (__in_{s}) |__p| if (__empty_{s} and __str_{s}.ptr != __p) {s}(__p);\n", .{ indent, p.name, p.name, p.name, free });
            try self.ind();
            try self.print("{s}if (__in_{s} == null or __str_{s}.ptr != __in_{s}.?) {s}.* = {s};\n", .{ indent, p.name, p.name, p.name, c, value });
        } else {
            try self.print("{s}{s}.* = {s};\n", .{ indent, c, value });
        }
    }

    /// `p` with a string alias resolved to the string it names, which is
    /// how it crosses.
    fn stringAliasResolved(p: ir.Parameter) ir.Parameter {
        var q = p;
        if (slotStringUnit(p.type_ref) != null) q.type_ref = resolveAlias(p.type_ref);
        return q;
    }

    /// The code unit of a string or wide string, `out` or `inout`
    /// parameters of which cross the C ABI as a slot (`char **`).
    fn slotStringUnit(tr: ir.TypeRef) ?[]const u8 {
        return switch (resolveAlias(tr)) {
            .string => "u8",
            .wstring => "u16",
            else => null,
        };
    }

    fn cApiExportParamType(self: *Generator, p: ir.Parameter) ![]u8 {
        return self.cApiExportTypeRef(p.type_ref, p.mode);
    }

    fn cApiExportRetType(self: *Generator, ret: ir.TypeRef) ![]u8 {
        if (isBinary128Scalar(ret)) return self.alloc.dupe(u8, "zidl_cdr.Float128");
        if (namedBinary128Sequence(ret) != null) return self.alloc.dupe(u8, "zidl_cdr.Float128Sequence");
        // NULL stands for a nil entity.
        if (typeRefIsEntityInterface(ret)) return self.alloc.dupe(u8, "?*anyopaque");
        try self.rejectUnlaidParam(ret);
        // A by-value return of a plain struct needing a C-ABI mirror (see
        // that section's doc comment) must use the mirror's own type here
        // too, not just for params -- otherwise the exported function's
        // return type disagrees with what the independently-generated `-b
        // c` header declares for the same struct, the same mismatch this
        // whole mechanism exists to close. `emitCApiOp` builds and converts
        // the returned value.
        if (try self.cApiMirrorTypeName(ret)) |mirror_name| return mirror_name;
        return self.cApiRetType(ret);
    }

    fn cApiExportOptRetType(self: *Generator, ret: ?ir.TypeRef) ![]u8 {
        return if (ret) |tr| self.cApiExportRetType(tr) else self.alloc.dupe(u8, "void");
    }

    // ── Idiomatic Zig forwarding-method helpers ───────────────────────────────
    //
    // Forwarding methods (the `pub fn xxx(self: @This(), ...)` on entity structs)
    // use ergonomic Zig types rather than C-ABI types:
    //   • `in` strings: `[]const u8`  (vs `[*:0]const u8` in vtable slot)
    //   • `in` non-primitive structs: by value (vs `*const T` in vtable slot)
    //   • `in` callback interfaces: `?T` optional by value (vs `?*const T`)
    // The body emits the necessary conversions before calling the vtable slot.
    // Out/inout params, return types for non-strings, and primitives are unchanged.

    /// Idiomatic Zig parameter type for a forwarding method.
    fn idiomParamType(self: *Generator, param: ir.Parameter) ![]u8 {
        const p = stringAliasResolved(param);
        if (p.mode == .out or p.mode == .inout) {
            return self.cApiTypeRef(p.type_ref, p.mode);
        }
        return switch (p.type_ref) {
            .string => |b| if (b == null)
                self.alloc.dupe(u8, "[:0]const u8")
            else
                self.cApiTypeRef(p.type_ref, p.mode),
            .wstring => |b| if (b == null)
                self.alloc.dupe(u8, "[:0]const u16")
            else
                self.cApiTypeRef(p.type_ref, p.mode),
            .named => |td| switch (td) {
                .interface => |iface| if (isCallbackInterface(iface)) blk: {
                    const zig = try self.typeRefToZig(p.type_ref);
                    defer self.alloc.free(zig);
                    break :blk std.fmt.allocPrint(self.alloc, "?{s}", .{zig});
                } else self.cApiTypeRef(p.type_ref, p.mode),
                else => if (!isCApiPrimitive(p.type_ref) and seqTypedef(p.type_ref) == null)
                    self.typeRefToZig(p.type_ref) // by value
                else
                    self.cApiTypeRef(p.type_ref, p.mode),
            },
            else => self.cApiTypeRef(p.type_ref, p.mode),
        };
    }

    /// Whether a forwarding method param needs a local `var` before the vtable call.
    /// Required for optional-callback params so we can take a pointer to the value.
    fn idiomNeedsLocal(p: ir.Parameter) bool {
        if (p.mode != .in_) return false;
        return switch (p.type_ref) {
            .named => |td| switch (td) {
                .interface => |iface| isCallbackInterface(iface),
                else => false,
            },
            else => false,
        };
    }

    /// Expression to pass an idiomatic forwarding param to the vtable.
    /// `lv_name` is the emitted local variable name (non-null only for callback params).
    fn idiomCallArg(self: *Generator, param: ir.Parameter, lv_name: ?[]const u8) ![]u8 {
        const p = stringAliasResolved(param);
        if (p.mode == .out or p.mode == .inout) {
            return std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)});
        }
        return switch (p.type_ref) {
            .string => |b| if (b == null)
                std.fmt.allocPrint(self.alloc, "{f}.ptr", .{zigId(p.name)})
            else
                std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)}),
            .wstring => |b| if (b == null)
                std.fmt.allocPrint(self.alloc, "{f}.ptr", .{zigId(p.name)})
            else
                std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)}),
            .named => |td| switch (td) {
                .interface => |iface| if (isCallbackInterface(iface)) blk: {
                    const lv = lv_name orelse p.name;
                    const zig = try self.typeRefToZig(p.type_ref);
                    defer self.alloc.free(zig);
                    break :blk std.fmt.allocPrint(self.alloc, "(if ({s}) |*_x| @as(?*const {s}, _x) else null)", .{ lv, zig });
                } else std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)}),
                else => if (!isCApiPrimitive(p.type_ref) and seqTypedef(p.type_ref) == null)
                    std.fmt.allocPrint(self.alloc, "&{f}", .{zigId(p.name)})
                else
                    std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)}),
            },
            else => std.fmt.allocPrint(self.alloc, "{f}", .{zigId(p.name)}),
        };
    }

    /// Idiomatic Zig return type for a forwarding method.
    /// Strings become `[]const u8`; everything else unchanged.
    fn idiomOptRetType(self: *Generator, ret: ?ir.TypeRef) ![]u8 {
        if (ret) |tr| return switch (resolveAlias(tr)) {
            .string => self.alloc.dupe(u8, "[]const u8"),
            .wstring => self.alloc.dupe(u8, "[]const u16"),
            else => self.cApiRetType(tr),
        };
        return self.alloc.dupe(u8, "void");
    }

    /// Whether the idiomatic return needs `std.mem.span()` wrapping.
    fn idiomRetNeedsSpan(ret: ?ir.TypeRef) bool {
        return if (ret) |tr| switch (resolveAlias(tr)) {
            .string, .wstring => true,
            else => false,
        } else false;
    }

    fn cApiTypeRef(self: *Generator, tr: ir.TypeRef, mode: ir.ParamMode) ![]u8 {
        // A string alias crosses as the string it names, as the export
        // declares it (`cApiExportTypeRef`).
        switch (resolveAlias(tr)) {
            .string, .wstring => if (tr == .named) return self.cApiTypeRef(resolveAlias(tr), mode),
            else => {},
        }
        return switch (tr) {
            // An `out` or `inout` string is a slot the callee fills: an
            // empty one is not owned, any other was allocated through the C
            // ABI allocator (`zidlCAbiAllocator()`), and the callee frees an
            // `inout` string it replaces.
            .string => self.alloc.dupe(u8, switch (mode) {
                .in_ => "[*:0]const u8",
                .out, .inout => "*[:0]const u8",
            }),
            .wstring => self.alloc.dupe(u8, switch (mode) {
                .in_ => "[*:0]const u16",
                .out, .inout => "*[:0]const u16",
            }),
            .named => |td| switch (td) {
                // Callback interfaces: optional pointer to C callback struct.
                // Entity interfaces: the *native* fat-pointer type, unchanged
                // — this function also serves the native vtable slot and
                // idiomatic forwarding-method declarations, which always deal
                // in real `{ptr, vtable}` values internally. Only the
                // C-ABI-facing *export* signatures (the `pub export fn`
                // itself, and `@callback` thunks) narrow entities down to a
                // single boxed `*anyopaque` — see `cApiExportTypeRef`.
                .interface => |iface| if (isCallbackInterface(iface)) blk: {
                    const zig = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig);
                    break :blk switch (mode) {
                        .in_ => std.fmt.allocPrint(self.alloc, "?*const {s}", .{zig}),
                        .out, .inout => std.fmt.allocPrint(self.alloc, "?*{s}", .{zig}),
                    };
                } else self.typeRefToZig(tr),
                // Enum/bitmask/bitset are primitive-sized — pass by value.
                .enum_, .bitmask, .bitset => self.typeRefToZig(tr),
                // Sequence typedefs: pointer to the extern struct (now the canonical type).
                // Primitive typedefs (uint32_t aliases like DomainId_t, StatusMask, etc.):
                //   pass by value — same as the underlying C scalar.
                // Other named types (struct, union, exception): pass by pointer.
                else => blk: {
                    if (seqTypedef(tr)) |std_td| {
                        // Use the fully qualified name (via qualNameToZig), not the
                        // bare `.name` field: this type may be a cross-module
                        // reference (e.g. an operation inherited from an imported
                        // base interface via collectInterfaceMembers), where the
                        // bare name is not a valid identifier in the emitting
                        // file. qualNameToZig already applies type_prefix correctly.
                        const zig = try self.qualNameToZig(std_td.qualified_name);
                        defer self.alloc.free(zig);
                        break :blk switch (mode) {
                            .in_ => std.fmt.allocPrint(self.alloc, "?*const {s}", .{zig}),
                            .out, .inout => std.fmt.allocPrint(self.alloc, "?*{s}", .{zig}),
                        };
                    }
                    if (isCApiPrimitive(tr) and (!isBinary128Scalar(tr) or mode == .in_)) {
                        break :blk self.typeRefToZig(tr); // by value, like the underlying scalar
                    }
                    const zig = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig);
                    break :blk switch (mode) {
                        .in_ => std.fmt.allocPrint(self.alloc, "*const {s}", .{zig}),
                        .out, .inout => std.fmt.allocPrint(self.alloc, "*{s}", .{zig}),
                    };
                },
            },
            // Sequences and maps: by pointer, as their typedefs are (and as
            // the export passes its native copy).
            .sequence, .map => blk: {
                const zig = try self.typeRefToZig(tr);
                defer self.alloc.free(zig);
                break :blk switch (mode) {
                    .in_ => std.fmt.allocPrint(self.alloc, "*const {s}", .{zig}),
                    .out, .inout => std.fmt.allocPrint(self.alloc, "*{s}", .{zig}),
                };
            },
            else => blk: {
                // Primitive base types: by value for `in`, pointer for `out`/`inout`.
                const zig = try self.typeRefToZig(tr);
                errdefer self.alloc.free(zig);
                break :blk switch (mode) {
                    .in_ => zig,
                    .out, .inout => blk2: {
                        defer self.alloc.free(zig);
                        break :blk2 std.fmt.allocPrint(self.alloc, "*{s}", .{zig});
                    },
                };
            },
        };
    }

    /// C-ABI return type: `[]const u8` → `[*:0]const u8`; entity interfaces
    /// stay the *native* fat-pointer type (see `cApiTypeRef`'s doc comment —
    /// this also serves the native vtable slot); others unchanged.
    fn cApiRetType(self: *Generator, ret: ir.TypeRef) ![]u8 {
        // A string alias is returned as the string it names.
        return switch (resolveAlias(ret)) {
            .string => self.alloc.dupe(u8, "[*:0]const u8"),
            .wstring => self.alloc.dupe(u8, "[*:0]const u16"),
            else => self.typeRefToZig(ret),
        };
    }

    /// C-ABI return type for an optional return (operation return type).
    fn cApiOptRetType(self: *Generator, ret: ?ir.TypeRef) ![]u8 {
        return if (ret) |tr| self.cApiRetType(tr) else self.alloc.dupe(u8, "void");
    }

    /// Flatten inherited operations and attributes into `ops`/`attrs`.
    /// Base interfaces are processed first (declaration order).
    fn collectInterfaceMembers(
        self: *Generator,
        iface: *const ir.Interface,
        ops: *std.ArrayListUnmanaged(ir.Operation),
        attrs: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        for (iface.bases) |base| {
            if (base == .interface) {
                try self.collectInterfaceMembers(base.interface, ops, attrs);
            }
        }
        try ops.appendSlice(self.alloc, iface.operations);
        try attrs.appendSlice(self.alloc, iface.attributes);
    }

    // ── Const ─────────────────────────────────────────────────────────────────

    fn emitConst(self: *Generator, c: *const ir.Const) !void {
        const zig_type = try self.typeRefToZig(c.type_ref);
        defer self.alloc.free(zig_type);

        try self.ind();
        switch (c.value) {
            .enumerator => |name| {
                const tag = if (self.opts.zig_idiomatic_enums) try self.idiomaticEnumTag(name) else try self.alloc.dupe(u8, name);
                defer self.alloc.free(tag);
                try self.print("pub const {s}: {s} = .{s};\n", .{ c.name, zig_type, tag });
            },
            .integer => |v| try self.print(
                "pub const {s}: {s} = {d};\n",
                .{ c.name, zig_type, v },
            ),
            .long_float => |v| try self.print("pub const {s}: {s} = {f};\n", .{ c.name, zig_type, interface.longFloatLiteral(v) }),
            .float => |v| try self.print(
                "pub const {s}: {s} = {f};\n",
                .{ c.name, zig_type, interface.floatLiteral(v) },
            ),
            .boolean => |v| try self.print(
                "pub const {s}: bool = {s};\n",
                .{ c.name, if (v) "true" else "false" },
            ),
            .character => |ch| {
                if (std.ascii.isPrint(ch) and ch != '\'' and ch != '\\') {
                    try self.print("pub const {s}: u8 = '{c}';\n", .{ c.name, ch });
                } else {
                    try self.print("pub const {s}: u8 = 0x{X:0>2};\n", .{ c.name, ch });
                }
            },
            .string => |s| {
                try self.print("pub const {s}: []const u8 = \"", .{c.name});
                for (s) |ch| {
                    switch (ch) {
                        '"' => try self.write("\\\""),
                        '\\' => try self.write("\\\\"),
                        '\n' => try self.write("\\n"),
                        '\r' => try self.write("\\r"),
                        '\t' => try self.write("\\t"),
                        else => try self.print("{c}", .{ch}),
                    }
                }
                try self.write("\";\n");
            },
            .wide_character => |wc| try self.print(
                "pub const {s}: u16 = 0x{X:0>4};\n",
                .{ c.name, wc },
            ),
            .wide_string => |cps| {
                const literal = try self.formatDefaultValueZig(.{ .wide_string = cps }, c.type_ref);
                defer self.alloc.free(literal);
                try self.print("pub const {s}: []const u16 = {s};\n", .{ c.name, literal });
            },
            .fixed_pt => |fp| try self.print(
                "// {s}: fixed-point const {s}\n",
                .{ c.name, fp },
            ),
        }
    }

    // ── Field helper ──────────────────────────────────────────────────────────

    /// Emit one struct field line: `    name: Type = default,\n`.
    /// `ind()` provides the struct's own indentation; the `"    "` prefix adds
    /// one level for the field inside the struct body.
    /// An `@external` member (XTypes 1.3 §7.3.1.2.1.4): a pointer to its
    /// value, allocated apart from the struct and owned by it, `@optional` or
    /// not. Null is absent for an optional one; a non-optional one must be set
    /// before it is serialized (`error.MissingExternalMember`), and is always
    /// set by a decode.
    fn emitExternalField(self: *Generator, m: anytype) !void {
        const pointee = try self.externalPointee(m.type_ref, m.dimensions);
        defer self.alloc.free(pointee);
        try self.ind();
        try self.print("    {s}: ?*{s} = null,\n", .{ m.name, pointee });
    }

    /// Gives each function emitted since `start` an `anyerror` result in
    /// place of an inferred error set. An external member may lead back to
    /// its own type (XTypes 1.3 §7.2.2.4.9), and Zig cannot infer the error
    /// sets of functions that call each other; one explicit set on the way
    /// round is enough, and the type holding the external member is on it.
    fn explicitErrorSets(self: *Generator, start: usize) !void {
        const emitted = try self.alloc.dupe(u8, self.out.items[start..]);
        defer self.alloc.free(emitted);
        self.out.shrinkRetainingCapacity(start);
        // A signature's result is the rest of its line, `!T {`.
        var lines = std.mem.splitScalar(u8, emitted, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try self.write("\n");
            first = false;
            const i = std.mem.lastIndexOf(u8, line, ") !") orelse {
                try self.write(line);
                continue;
            };
            if (std.mem.indexOf(u8, line, "fn ") == null or !std.mem.endsWith(u8, line, " {")) {
                try self.write(line);
                continue;
            }
            try self.write(line[0 .. i + 2]);
            try self.write("anyerror");
            try self.write(line[i + 2 ..]);
        }
    }

    /// The type external member `field` (an expression naming the `?*T`
    /// member) points at, taken from the member so an anonymous type
    /// (a sequence's) is the member's own.
    fn externalPointeeOf(self: *Generator, field: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "@typeInfo(@typeInfo({s}).optional.child).pointer.child", .{field});
    }

    /// What the Zig backend does not generate yet for an `@external` member:
    /// views and builders, and TOML decoding. `members` are a struct's
    /// members or a union's cases.
    fn checkExternalSupport(self: *Generator, qualified_name: []const u8, members: anytype) !void {
        // Ahead of emitting any member: one with a string default would take
        // the borrowed-default form before an external one's own check.
        for (members) |m| {
            if (!m.annotations.is_external) continue;
            if (m.annotations.default_value != null) {
                const reason = if (@TypeOf(m) == ir.UnionCase) "an @external case takes no @default" else "an @external member takes no @default";
                return self.opts.unsupportedMember("Zig", qualified_name, m.name, reason, error.UnsupportedExternalMember);
            }
            if (self.opts.pl_cdr and m.annotations.is_pl_repeated)
                return self.opts.unsupportedMember("Zig", qualified_name, m.name, "PL_CDR (--zig-pl-cdr) does not support @external @pl_repeated members yet", error.UnsupportedExternalMember);
        }
        const unsupported: ?[]const u8 = if (self.viewsEnabledZig())
            "views and builders (--generate-views) do not support @external members yet"
        else if (self.opts.zig_generate_toml_config or self.opts.zig_generate_authoring)
            "TOML decoding does not support @external members yet"
        else
            null;
        const reason = unsupported orelse return;
        for (members) |m| {
            if (m.annotations.is_external) return self.opts.unsupportedMember("Zig", qualified_name, m.name, reason, error.UnsupportedExternalMember);
        }
    }

    /// The Zig type an `@external` member of `type_ref` (and `dims`) points at.
    fn externalPointee(self: *Generator, type_ref: ir.TypeRef, dims: []const u64) ![]u8 {
        const zig_type = try self.typeRefToZig(type_ref);
        if (dims.len == 0) return zig_type;
        defer self.alloc.free(zig_type);
        return self.makeArrayType(zig_type, dims);
    }

    fn emitField(
        self: *Generator,
        name: []const u8,
        type_ref: ir.TypeRef,
        dims: []const u64,
        is_optional: bool,
        default_value: ?ir.AnnotationParamValue,
    ) !void {
        const zig_type = try self.typeRefToZig(type_ref);
        defer self.alloc.free(zig_type);

        try self.ind();

        if (is_optional) {
            // An `@optional` array member is `?[N]T`, not `?T` — the array
            // dimension must still be applied inside the optional.
            const inner: []const u8 = if (dims.len > 0)
                try self.makeArrayType(zig_type, dims)
            else
                zig_type;
            defer if (dims.len > 0) self.alloc.free(@constCast(inner));
            // A scalar `@default(v)` is not assignable to an array type; the
            // non-optional array path (below) ignores it too, so an
            // `@optional` array member always initializes to `null`.
            if (dims.len == 0) if (default_value) |dv| {
                const dv_str = try self.fieldDefaultZig(dv, type_ref);
                defer self.alloc.free(dv_str);
                try self.print("    {s}: ?{s} = {s},\n", .{ name, inner, dv_str });
                return;
            };
            try self.print("    {s}: ?{s} = null,\n", .{ name, inner });
        } else if (dims.len > 0) {
            const arr_type = try self.makeArrayType(zig_type, dims);
            defer self.alloc.free(arr_type);
            const default = try self.defaultForArrayRef(type_ref, dims);
            defer self.alloc.free(default);
            try self.print("    {s}: {s} = {s},\n", .{ name, arr_type, default });
        } else if (default_value) |dv| {
            const dv_str = try self.fieldDefaultZig(dv, type_ref);
            defer self.alloc.free(dv_str);
            try self.print("    {s}: {s} = {s},\n", .{ name, zig_type, dv_str });
        } else {
            const default = try self.defaultForTypeRef(type_ref);
            defer self.alloc.free(default);
            try self.print("    {s}: {s} = {s},\n", .{ name, zig_type, default });
        }
    }

    /// Whether struct view types are generated (`--generate-views`).
    fn viewsEnabledZig(self: *Generator) bool {
        return self.opts.generate_views and !self.opts.no_typesupport;
    }

    /// The type and initial value of a view member of kind `kind`, as an
    /// optional's payload or a plain field.
    fn viewMemberType(self: *Generator, m: ir.StructMember, kind: cdr_skip.ViewKind) !struct { ty: []u8, init: []u8 } {
        return switch (kind) {
            .primitives => .{
                .ty = try self.alloc.dupe(u8, "zidl_cdr.cdr_primitives.PrimitivesView"),
                .init = try std.fmt.allocPrint(self.alloc, ".{{ .width = {d}, .order = .little }}", .{cdr_skip.viewWidth(m.type_ref, m.dimensions)}),
            },
            .string => .{ .ty = try self.alloc.dupe(u8, "[]const u8"), .init = try self.alloc.dupe(u8, "\"\"") },
            .struct_view => blk: {
                const nested = try self.qualNameToZig(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                break :blk .{ .ty = try std.fmt.allocPrint(self.alloc, "{s}.View", .{nested}), .init = try self.alloc.dupe(u8, ".{}") };
            },
            .owned => unreachable,
        };
    }

    /// `View`, the struct decoded in place (`cdr_skip.viewKind`), with its
    /// `deinit`, and `deserializeView`.
    fn emitStructView(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{ "View", "deserializeView", "deinit" }, "view declaration");
        try self.write("\n");
        try self.ind();
        try self.write("    /// This struct decoded in place: primitive sequences and arrays view the CDR\n");
        try self.ind();
        try self.write("    /// input, strings are zero-copy slices of it and nested structs are views,\n");
        try self.ind();
        try self.write("    /// all valid while that input is. Other members are decoded as in the\n");
        try self.ind();
        try self.write("    /// struct and owned by the view until `deinit`.\n");
        try self.ind();
        try self.write("    pub const View = struct {\n");
        self.depth += 1;
        if (s.base) |base| {
            const base_zig = try self.qualNameToZig(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_zig);
            try self.ind();
            try self.print("    _base: {s}.View = .{{}},\n", .{base_zig});
        }
        for (s.members, 0..) |m, index| {
            const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
            if (kind == .owned) {
                if (memberHasBorrowedStringDefault(m)) {
                    try self.emitBorrowedDefaultField(s, m, index);
                } else {
                    try self.emitField(m.name, m.type_ref, m.dimensions, m.annotations.is_optional, memberDefault(m));
                }
                continue;
            }
            const t = try self.viewMemberType(m, kind);
            defer self.alloc.free(t.ty);
            defer self.alloc.free(t.init);
            // A string's `@default` stays, as in the struct: a mutable sample
            // that omits the member keeps it.
            const default_literal: ?[]u8 = if (kind == .string) if (m.annotations.default_value) |dv|
                try self.formatDefaultValueZig(dv, m.type_ref)
            else
                null else null;
            defer if (default_literal) |d| self.alloc.free(d);
            try self.ind();
            if (m.annotations.is_optional) {
                try self.print("    {s}: ?{s} = {s},\n", .{ m.name, t.ty, default_literal orelse "null" });
            } else {
                try self.print("    {s}: {s} = {s},\n", .{ m.name, t.ty, default_literal orelse t.init });
            }
        }
        try self.write("\n");
        try self.ind();
        try self.write("    /// Frees what the view owns and resets it; its input is not touched.\n");
        try self.ind();
        try self.write("    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {\n");
        var frees = false;
        if (s.base != null) {
            try self.ind();
            try self.write("        self._base.deinit(alloc);\n");
            frees = true;
        }
        for (s.members, 0..) |m, index| {
            switch (cdr_skip.viewKind(m.type_ref, m.dimensions)) {
                .primitives, .string => {},
                .struct_view => {
                    try self.ind();
                    if (m.annotations.is_optional) {
                        try self.print("        if (self.{s}) |*_nested| _nested.deinit(alloc);\n", .{m.name});
                    } else {
                        try self.print("        self.{s}.deinit(alloc);\n", .{m.name});
                    }
                    frees = true;
                },
                .owned => {
                    if (!self.memberNeedsCleanup(m)) continue;
                    if (memberHasBorrowedStringDefault(m)) {
                        try self.emitBorrowedDefaultFree(s, m, index, "        ");
                    } else if (m.annotations.is_optional) {
                        const fa = try std.fmt.allocPrint(self.alloc, "{s}.?", .{m.name});
                        defer self.alloc.free(fa);
                        try self.ind();
                        try self.print("        if (self.{s} != null) {{\n", .{m.name});
                        try self.emitFieldSeqDeinit(fa, m.type_ref, m.dimensions, "            ");
                        try self.ind();
                        try self.write("        }\n");
                    } else {
                        try self.emitFieldSeqDeinit(m.name, m.type_ref, m.dimensions, "        ");
                    }
                    frees = true;
                },
            }
        }
        if (!frees) {
            try self.ind();
            try self.write("        _ = alloc;\n");
        }
        try self.ind();
        try self.write("        self.* = .{};\n");
        try self.ind();
        try self.write("    }\n");
        self.depth -= 1;
        try self.ind();
        try self.write("    };\n");

        // deserializeView: deserializeInto's framing, members read as the view has them.
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility == .appendable;
        const wire_fields = try canonical.wireFields(self.alloc, s, false);
        defer self.alloc.free(wire_fields);
        try self.write("\n");
        try self.ind();
        try self.write("    /// Decodes a view of the sample at `reader` into `out`, valid while the\n");
        try self.ind();
        try self.write("    /// reader's input is. On failure `out` is reset and owns nothing.\n");
        try self.ind();
        try self.write("    pub fn deserializeView(out: *View, reader: anytype, allocator: std.mem.Allocator) !void {\n");
        try self.ind();
        try self.write("        out.* = .{};\n");
        try self.ind();
        try self.write("        errdefer out.deinit(allocator);\n");
        // A final struct with nothing to read reads nothing.
        if (!mutable and !appendable and wire_fields.len == 0) {
            try self.ind();
            try self.write("        _ = reader;\n");
        }
        if (mutable) {
            try self.emitMutableReadOpen();
            if (wire_fields.len > 0) {
                try self.ind();
                try self.print("        var _seen: [{d}]bool = @splat(false);\n", .{wire_fields.len});
            }
            try self.emitClearOptionals(wire_fields);
            try self.emitMutableMemberLoop();
            try self.ind();
            try self.write("            switch (_emh.member_id) {\n");
            for (wire_fields, 0..) |field, seen_idx| {
                var m = field.member.*;
                const path = try canonical.zigMemberPath(self.alloc, field);
                defer self.alloc.free(path);
                m.name = path;
                try self.ind();
                try self.print("                {d} => {{\n", .{memberIdAt(m, field.index)});
                try self.ind();
                try self.print("                    if (_seen[{d}]) return error.DuplicateMember; _seen[{d}] = true;\n", .{ seen_idx, seen_idx });
                if (m.annotations.is_optional) {
                    try self.emitViewOptionalDecode(m, "                    ");
                } else {
                    const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                    defer self.alloc.free(out_expr);
                    try self.emitViewMemberRead(m, out_expr, "                    ", null);
                }
                try self.ind();
                try self.write("                    if (reader.strict_validation and !reader.memberFullyRead()) return error.InvalidMemberLength;\n");
                try self.ind();
                try self.write("                },\n");
            }
            try self.ind();
            try self.write("                else => {\n");
            try self.ind();
            try self.write("                    if (_emh.must_understand) return error.UnknownMustUnderstand;\n");
            try self.ind();
            try self.write("                },\n");
            try self.ind();
            try self.write("            }\n");
            try self.ind();
            try self.write("        }\n");
            for (wire_fields, 0..) |field, seen_idx| {
                if (field.member.annotations.is_optional) continue;
                try self.ind();
                try self.print("        if (reader.strict_validation and !_seen[{d}]) return error.MissingRequiredMember;\n", .{seen_idx});
            }
        } else {
            if (appendable) {
                try self.emitReaderWindow("        ", "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
            }
            const absent_from = canonical.absentFrom(wire_fields);
            const framed = appendable and absent_from < wire_fields.len;
            if (framed) try self.emitClearOptionals(wire_fields[absent_from..]);
            if (framed) try self.emitFrameEndOpen();
            for (wire_fields, 0..) |field, k| {
                var m = field.member.*;
                const path = try canonical.zigMemberPath(self.alloc, field);
                defer self.alloc.free(path);
                m.name = path;
                if (framed and k >= absent_from) try self.emitFrameEndCheck("        ");
                if (m.annotations.is_optional) {
                    try self.ind();
                    try self.print("        {{ var _scope = try reader.beginOptionalMember({d});\n", .{m.annotations.memberId(@intCast(field.index))});
                    try self.ind();
                    try self.write("        defer _scope.close();\n");
                    try self.ind();
                    try self.write("        if (_scope.present) {\n");
                    try self.emitViewOptionalDecode(m, "            ");
                    try self.ind();
                    try self.write("        } else {\n");
                    try self.ind();
                    try self.print("            out.{s} = null;\n", .{m.name});
                    try self.ind();
                    try self.write("        } }\n");
                    continue;
                }
                const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                defer self.alloc.free(out_expr);
                try self.emitViewMemberRead(m, out_expr, "        ", null);
            }
            if (framed) try self.emitFrameEndClose();
        }
        try self.ind();
        try self.write("    }\n");
    }

    /// `Builder`, the struct as written in place in a write loan (zzdds's
    /// docs/design/loaned-builders.md), with its `serialize`, `commit` and
    /// `computeKeyHash`. It mirrors the view: a member the view decodes in
    /// place is reserved, borrowed or nested here, and key members are always
    /// as declared.
    fn emitStructBuilder(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{ "Builder", "commit", "computeKeyHash" }, "builder declaration");
        try self.write("\n");
        try self.ind();
        try self.write("    /// This struct written in place: primitive sequences and arrays are\n");
        try self.ind();
        try self.write("    /// reservations to fill once serialized (set a sequence's `count`),\n");
        try self.ind();
        try self.write("    /// strings are borrowed and copied in, and nested structs are builders.\n");
        try self.ind();
        try self.write("    /// Key members, and the other members, are as in the struct.\n");
        try self.ind();
        try self.write("    pub const Builder = struct {\n");
        self.depth += 1;
        if (s.base) |base| {
            const base_zig = try self.qualNameToZig(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_zig);
            try self.ind();
            try self.print("    _base: {s}.Builder = .{{}},\n", .{base_zig});
        }
        for (s.members, 0..) |m, index| {
            const kind = if (m.annotations.is_key) .owned else cdr_skip.viewKind(m.type_ref, m.dimensions);
            switch (kind) {
                .owned => if (memberHasBorrowedStringDefault(m)) {
                    try self.emitBorrowedDefaultField(s, m, index);
                } else {
                    try self.emitField(m.name, m.type_ref, m.dimensions, m.annotations.is_optional, memberDefault(m));
                },
                .primitives => {
                    try self.ind();
                    if (m.annotations.is_optional) {
                        try self.print("    {s}: ?zidl_cdr.cdr_primitives.ReservedPrimitives = null,\n", .{m.name});
                    } else {
                        try self.print("    {s}: zidl_cdr.cdr_primitives.ReservedPrimitives = .{{}},\n", .{m.name});
                    }
                },
                .string => {
                    const default_literal: ?[]u8 = if (m.annotations.default_value) |dv| try self.formatDefaultValueZig(dv, m.type_ref) else null;
                    defer if (default_literal) |d| self.alloc.free(d);
                    try self.ind();
                    if (m.annotations.is_optional) {
                        try self.print("    {s}: ?[]const u8 = {s},\n", .{ m.name, default_literal orelse "null" });
                    } else {
                        try self.print("    {s}: []const u8 = {s},\n", .{ m.name, default_literal orelse "\"\"" });
                    }
                },
                .struct_view => {
                    const nested = try self.qualNameToZig(cdr_skip.viewStructQname(m.type_ref));
                    defer self.alloc.free(nested);
                    try self.ind();
                    if (m.annotations.is_optional) {
                        try self.print("    {s}: ?{s}.Builder = null,\n", .{ m.name, nested });
                    } else {
                        try self.print("    {s}: {s}.Builder = .{{}},\n", .{ m.name, nested });
                    }
                },
            }
        }

        // serialize: the struct's, members written as the builder has them.
        {
            const previous = self.builder_owner;
            self.builder_owner = true;
            defer self.builder_owner = previous;
            try self.write("\n");
            try self.ind();
            try self.write("    /// Serializes the builder, reserving its primitive members instead of\n");
            try self.ind();
            try self.write("    /// writing them: in a fixed writer, each reservation is bound to where\n");
            try self.ind();
            try self.write("    /// its elements go.\n");
            try self.ind();
            try self.write("    pub fn serialize(writer: anytype, value: *@This()) !void {\n");
            try self.emitStructSerializeBody(s, false);
            try self.ind();
            try self.write("    }\n");
        }

        // commit: every present reservation, nested builders' included.
        try self.write("\n");
        try self.ind();
        try self.write("    /// Puts every present reservation's elements in the writer's byte order.\n");
        try self.ind();
        try self.write("    pub fn commit(self: *@This()) void {\n");
        var commits = false;
        if (s.base != null) {
            try self.ind();
            try self.write("        self._base.commit();\n");
            commits = true;
        }
        for (s.members) |m| {
            if (m.annotations.is_key) continue;
            const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
            if (kind != .primitives and kind != .struct_view) continue;
            try self.ind();
            if (m.annotations.is_optional) {
                try self.print("        if (self.{s}) |*_m| _m.commit();\n", .{m.name});
            } else {
                try self.print("        self.{s}.commit();\n", .{m.name});
            }
            commits = true;
        }
        if (!commits) {
            try self.ind();
            try self.write("        _ = self;\n");
        }
        try self.ind();
        try self.write("    }\n");

        // computeKeyHash: from the key members, which a builder holds as
        // declared; a keyless struct's is constant.
        try self.write("\n");
        if (structHasKey(s)) {
            try self.emitCanonicalStruct(s);
            try self.ind();
            try self.write("    pub fn computeKeyHash(self: *const @This()) ![16]u8 {\n");
            try self.ind();
            try self.write("        var _khw = zidl_cdr.KeyHashWriter.init();\n");
            try self.ind();
            try self.write("        try @This().serializeKeyHolder(&_khw, self.*);\n");
            try self.ind();
            try self.write("        return _khw.finalForType(@This().KEY_HASH_FORCE_MD5);\n");
        } else {
            try self.ind();
            try self.write("    pub fn computeKeyHash(self: *const @This()) ![16]u8 {\n");
            try self.ind();
            try self.write("        _ = self;\n");
            try self.ind();
            try self.write("        return std.mem.zeroes([16]u8);\n");
        }
        try self.ind();
        try self.write("    }\n");
        self.depth -= 1;
        try self.ind();
        try self.write("    };\n");
    }

    /// Writes member `m` at `access`: as the struct has it, or as its builder
    /// has it (`builder_owner`), where a key member is still as declared.
    fn emitStructMemberWrite(self: *Generator, m: ir.StructMember, access: []const u8, indent: []const u8) !void {
        const kind = if (self.builder_owner and !m.annotations.is_key) cdr_skip.viewKind(m.type_ref, m.dimensions) else .owned;
        switch (kind) {
            .owned => if (m.dimensions.len > 0) {
                try self.emitWriteArray(m.type_ref, access, m.dimensions, indent, 0);
            } else {
                try self.emitWriteForTypeRef(m.type_ref, access, indent);
            },
            // Padded and counted as written elements would be; the elements
            // are left to fill. XCDR2 gives a primitive collection no DHEADER.
            .primitives => {
                const width = cdr_skip.viewWidth(m.type_ref, m.dimensions);
                if (m.dimensions.len > 0) {
                    var total: u64 = 1;
                    for (m.dimensions) |d| total *= d;
                    try self.ind();
                    try self.print("{s}{{ const _res = try writer.reservePrimitives({d}, {d}); {s}.bind(writer.reservedBytes(_res), _res); }}\n", .{ indent, width, total, access });
                } else {
                    if (cdr_skip.resolveAlias(m.type_ref).sequence.bound) |n| {
                        try self.ind();
                        try self.print("{s}if ({s}.count > {d}) return error.SequenceTooLong;\n", .{ indent, access, n });
                    }
                    try self.ind();
                    try self.print("{s}if ({s}.count > std.math.maxInt(u32)) return error.Overflow;\n", .{ indent, access });
                    try self.ind();
                    try self.print("{s}try writer.writeU32(@intCast({s}.count));\n", .{ indent, access });
                    try self.ind();
                    try self.print("{s}{{ const _res = try writer.reservePrimitives({d}, {s}.count); {s}.bind(writer.reservedBytes(_res), _res); }}\n", .{ indent, width, access, access });
                }
            },
            .string => {
                if (cdr_skip.resolveAlias(m.type_ref).string) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.len > {d}) return error.StringTooLong;\n", .{ indent, access, n });
                }
                try self.ind();
                try self.print("{s}try writer.writeString({s});\n", .{ indent, access });
            },
            .struct_view => {
                const nested = try self.qualNameToZig(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                try self.ind();
                try self.print("{s}try {s}.Builder.serialize(writer, &{s});\n", .{ indent, nested, access });
            },
        }
    }

    /// How the selected case of union `value` is reached for writing: an
    /// external one through its pointer, which must be set.
    fn caseValueAccess(self: *Generator, cas: ir.UnionCase) ![]u8 {
        if (cas.annotations.is_external) return std.fmt.allocPrint(self.alloc, "(value._u.{s} orelse return error.MissingExternalMember).*", .{cas.name});
        return std.fmt.allocPrint(self.alloc, "value._u.{s}", .{cas.name});
    }

    /// How a non-optional member of `value` is reached for writing: an
    /// external one through its pointer, which must be set (XTypes 1.3
    /// §7.3.1.2.1.4).
    fn memberValueAccess(self: *Generator, m: ir.StructMember) ![]u8 {
        if (m.annotations.is_external) return std.fmt.allocPrint(self.alloc, "(value.{s} orelse return error.MissingExternalMember).*", .{m.name});
        return std.fmt.allocPrint(self.alloc, "value.{s}", .{m.name});
    }

    /// How an optional member's payload is captured and then reached: by
    /// pointer where a builder binds reservations in it, by value otherwise.
    fn optionalCapture(self: *Generator, m: ir.StructMember, opt_var: []const u8) !struct { capture: []u8, access: []u8 } {
        // An external member is already its pointer.
        if (m.annotations.is_external) return .{
            .capture = try self.alloc.dupe(u8, opt_var),
            .access = try std.fmt.allocPrint(self.alloc, "{s}.*", .{opt_var}),
        };
        const by_pointer = self.builder_owner and !m.annotations.is_key and switch (cdr_skip.viewKind(m.type_ref, m.dimensions)) {
            .primitives, .struct_view => true,
            else => false,
        };
        if (by_pointer) return .{
            .capture = try std.fmt.allocPrint(self.alloc, "*{s}", .{opt_var}),
            .access = try std.fmt.allocPrint(self.alloc, "{s}.*", .{opt_var}),
        };
        return .{ .capture = try self.alloc.dupe(u8, opt_var), .access = try self.alloc.dupe(u8, opt_var) };
    }

    /// Reads member `m` into `out_expr` as its view type has it
    /// (`cdr_skip.viewKind`), as its `@try_construct` says. Under
    /// USE_DEFAULT an optional one (`absent` given) is left out.
    fn emitViewMemberRead(self: *Generator, m: ir.StructMember, out_expr: []const u8, indent: []const u8, absent: ?[]const u8) anyerror!void {
        const tc = m.annotations.try_construct;
        const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
        if (kind == .owned) {
            const dflt = try self.memberFallbackDefault(m);
            defer self.alloc.free(dflt);
            return self.emitContainedRead(m.type_ref, m.dimensions, out_expr, indent, tc, .{ .default = dflt, .absent = absent });
        }
        const t = try self.viewMemberType(m, kind);
        defer self.alloc.free(t.ty);
        defer self.alloc.free(t.init);
        // The value a view member takes when its reader can't construct it.
        const dflt = if (kind == .string and memberDefault(m) != null and memberDefault(m).? == .string)
            try self.formatDefaultValueZig(memberDefault(m).?, m.type_ref)
        else
            try self.alloc.dupe(u8, t.init);
        defer self.alloc.free(dflt);
        switch (kind) {
            .owned => unreachable,
            .primitives => {
                const width = cdr_skip.viewWidth(m.type_ref, m.dimensions);
                try self.ind();
                if (m.dimensions.len > 0) {
                    var total: u64 = 1;
                    for (m.dimensions) |d| total *= d;
                    try self.print("{s}{s} = try reader.viewPrimitives({d}, {d});\n", .{ indent, out_expr, width, total });
                } else if (cdr_skip.resolveAlias(m.type_ref).sequence.bound) |n| switch (tc) {
                    .discard => try self.print("{s}{s} = try reader.viewPrimitives({d}, try reader.readSequenceCount({d}, {d}));\n", .{ indent, out_expr, width, width, n }),
                    // TRIM views the first `n` elements and skips the rest.
                    .trim => try self.print("{s}{{ const _vc = try reader.readSequenceCount({d}, null); {s} = try reader.viewPrimitives({d}, @min(_vc, {d})); if (_vc > {d}) try reader.skipPrimitives(_vc - {d}, {d}); }}\n", .{ indent, width, out_expr, width, n, n, n, width }),
                    .use_default => {
                        try self.print("{s}{{ const _vc = try reader.readSequenceCount({d}, null); if (_vc > {d}) {{ try reader.skipPrimitives(_vc, {d}); {s} = {s};", .{ indent, width, n, width, out_expr, dflt });
                        if (absent) |flag| try self.print(" {s} = true;", .{flag});
                        try self.print(" }} else {s} = try reader.viewPrimitives({d}, _vc); }}\n", .{ out_expr, width });
                    },
                } else {
                    try self.print("{s}{s} = try reader.viewPrimitives({d}, try reader.readSequenceCount({d}, null));\n", .{ indent, out_expr, width, width });
                }
            },
            .string => {
                const bound = cdr_skip.resolveAlias(m.type_ref).string;
                try self.ind();
                if (bound != null and tc == .trim) {
                    try self.print("{s}{s} = zidl_cdr.trimUtf8(try reader.readStringZeroCopy(), {d});\n", .{ indent, out_expr, bound.? });
                    return;
                }
                try self.print("{s}{s} = try reader.readStringZeroCopy();\n", .{ indent, out_expr });
                if (bound) |n| {
                    try self.ind();
                    if (tc == .use_default) {
                        try self.print("{s}if ({s}.len > {d}) {{ {s} = {s};", .{ indent, out_expr, n, out_expr, dflt });
                        if (absent) |flag| try self.print(" {s} = true;", .{flag});
                        try self.write(" }\n");
                    } else {
                        try self.print("{s}if ({s}.len > {d}) return error.StringTooLong;\n", .{ indent, out_expr, n });
                    }
                }
            },
            .struct_view => {
                if (tc == .use_default) return self.emitContainedReadOf(m.type_ref, m.dimensions, m, out_expr, indent, .use_default, .{ .default = dflt, .absent = absent });
                const nested = try self.qualNameToZig(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                try self.ind();
                try self.print("{s}try {s}.deserializeView(&{s}, reader, allocator);\n", .{ indent, nested, out_expr });
            },
        }
    }

    /// Decodes a present optional member of a view.
    fn emitViewOptionalDecode(self: *Generator, m: ir.StructMember, indent: []const u8) !void {
        const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
        if (kind == .owned) return self.emitOptionalMemberDecode(m, indent);
        const leaf = m.name[if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |i| i + 1 else 0..];
        const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{leaf});
        defer self.alloc.free(opt_var);
        const t = try self.viewMemberType(m, kind);
        defer self.alloc.free(t.ty);
        defer self.alloc.free(t.init);
        try self.ind();
        try self.print("{s}var {s}: {s} = {s};\n", .{ indent, opt_var, t.ty, t.init });
        if (m.annotations.try_construct == .use_default) {
            const absent = try std.fmt.allocPrint(self.alloc, "{s}_absent", .{opt_var});
            defer self.alloc.free(absent);
            try self.ind();
            try self.print("{s}var {s}: bool = false;\n", .{ indent, absent });
            try self.emitViewMemberRead(m, opt_var, indent, absent);
            try self.ind();
            try self.print("{s}out.{s} = if ({s}) null else {s};\n", .{ indent, m.name, absent, opt_var });
            return;
        }
        try self.emitViewMemberRead(m, opt_var, indent, null);
        try self.ind();
        try self.print("{s}out.{s} = {s};\n", .{ indent, m.name, opt_var });
    }

    /// Decode the exact optional payload type, including inherited fields.
    fn emitOptionalMemberDecode(self: *Generator, m: ir.StructMember, indent: []const u8) !void {
        if (m.annotations.is_external) {
            const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
            defer self.alloc.free(out_expr);
            return self.emitReadExternalMember(m, out_expr, indent, false);
        }
        const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{m.name[if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |i| i + 1 else 0..]});
        defer self.alloc.free(opt_var);
        const child_ty = try std.fmt.allocPrint(
            self.alloc,
            "@typeInfo(@TypeOf(out.{s})).optional.child",
            .{m.name},
        );
        defer self.alloc.free(child_ty);
        try self.ind();
        const initial = try self.defaultForArrayRef(m.type_ref, m.dimensions);
        defer self.alloc.free(initial);
        try self.print("{s}var {s}: {s} = {s};\n", .{ indent, opt_var, child_ty, initial });
        if (self.typeOwnsHeap(m.type_ref)) {
            try self.ind();
            try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ indent, opt_var });
        }
        const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
        defer self.alloc.free(out_expr);
        try self.emitOptionalValueRead(m, opt_var, out_expr, indent);
    }

    /// A member's `@default` as its field's initial value. A bounded string
    /// or wide string is a `BoundedArray`, built from the literal, which must
    /// fit the bound (a named constant's fit is checked when Zig evaluates
    /// the default).
    fn fieldDefaultZig(self: *Generator, dv: ir.AnnotationParamValue, type_ref: ir.TypeRef) ![]u8 {
        const literal = try self.formatDefaultValueZig(dv, type_ref);
        const elem: []const u8, const bound: u64 = switch (resolveAlias(type_ref)) {
            .string => |b| .{ "u8", b orelse return literal },
            .wstring => |b| .{ "u16", b orelse return literal },
            else => return literal,
        };
        defer self.alloc.free(literal);
        const units: ?u64 = switch (dv) {
            .string => |s| s.len,
            .wide_string => |cps| blk: {
                var n: u64 = 0;
                for (cps) |cp| n += if (cp >= 0x10000) 2 else 1;
                break :blk n;
            },
            else => null,
        };
        if (units) |n| if (n > bound) return error.DefaultStringTooLong;
        return std.fmt.allocPrint(self.alloc, "zidl_cdr.BoundedArray({s}, {d}).fromSlice({s}) catch unreachable", .{ elem, bound, literal });
    }

    /// Format an `AnnotationParamValue` as a Zig literal expression.
    fn formatDefaultValueZig(self: *Generator, dv: ir.AnnotationParamValue, type_ref: ir.TypeRef) ![]u8 {
        return switch (dv) {
            .integer => |v| std.fmt.allocPrint(self.alloc, "{d}", .{v}),
            .long_float => |v| blk: {
                const resolved = resolveAlias(type_ref);
                if (resolved == .base) switch (resolved.base) {
                    .float => break :blk std.fmt.allocPrint(self.alloc, "{f}", .{interface.floatLiteral(try interface.checkedFloatCast(f32, v))}),
                    .double => break :blk std.fmt.allocPrint(self.alloc, "{f}", .{interface.floatLiteral(try interface.checkedFloatCast(f64, v))}),
                    else => {},
                };
                break :blk std.fmt.allocPrint(self.alloc, "{f}", .{interface.longFloatLiteral(v)});
            },
            .float => |v| std.fmt.allocPrint(self.alloc, "{f}", .{interface.floatLiteral(v)}),
            .boolean => |v| self.alloc.dupe(u8, if (v) "true" else "false"),
            .character => |v| if (std.ascii.isPrint(v) and v != '\'' and v != '\\')
                std.fmt.allocPrint(self.alloc, "'{c}'", .{v})
            else
                std.fmt.allocPrint(self.alloc, "'\\x{X:0>2}'", .{v}),
            .string => |s| blk: {
                const esc = try escapeStringLiteral(self.alloc, s);
                defer self.alloc.free(esc);
                break :blk std.fmt.allocPrint(self.alloc, "\"{s}\"", .{esc});
            },
            .scoped_name => |n| self.formatScopedNameDefaultZig(n, type_ref),
            .wide_string => |cps| blk: {
                var units = std.ArrayList(u8).empty;
                defer units.deinit(self.alloc);
                for (cps, 0..) |cp, i| {
                    if (i != 0) try units.appendSlice(self.alloc, ", ");
                    if (cp >= 0x10000) {
                        const v = cp - 0x10000;
                        try units.print(self.alloc, "0x{X:0>4}, 0x{X:0>4}", .{ 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF) });
                    } else {
                        try units.print(self.alloc, "0x{X:0>4}", .{cp});
                    }
                }
                break :blk std.fmt.allocPrint(self.alloc, "&[_:0]u16{{{s}{s}{s}}}", .{ if (cps.len > 0) " " else "", units.items, if (cps.len > 0) " " else "" });
            },
            else => self.alloc.dupe(u8, "undefined"),
        };
    }

    fn formatScopedNameDefaultZig(self: *Generator, name: []const u8, type_ref: ir.TypeRef) ![]u8 {
        return switch (type_ref) {
            .named => |td| switch (td) {
                .enum_ => {
                    const tag = if (self.opts.zig_idiomatic_enums)
                        try self.idiomaticEnumTag(name)
                    else
                        try self.alloc.dupe(u8, name);
                    defer self.alloc.free(tag);
                    return std.fmt.allocPrint(self.alloc, ".{s}", .{tag});
                },
                .bitmask => |bm| {
                    // Bit constants are emitted as module-level declarations
                    // named `BitmaskName_BIT`. Using the fully qualified IR
                    // name works both from outside the module and inside the
                    // module struct via Zig's lazy declaration resolution.
                    const bit_qname = try std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ bm.qualified_name, name });
                    defer self.alloc.free(bit_qname);
                    return self.qualNameToZig(bit_qname);
                },
                .typedef => |t| if (t.dimensions.len == 0)
                    self.formatScopedNameDefaultZig(name, t.type_ref)
                else
                    self.alloc.dupe(u8, name),
                else => self.alloc.dupe(u8, name),
            },
            else => self.alloc.dupe(u8, name),
        };
    }

    // ── CDR serialization emission ────────────────────────────────────────────

    fn emitCanonicalStruct(self: *Generator, s: *const ir.Struct) !void {
        var collections = std.ArrayList(KeyCollection).empty;
        defer collections.deinit(self.alloc);
        const previous_collections = self.key_collections;
        self.key_collections = &collections;
        defer self.key_collections = previous_collections;
        if (structHasKey(s)) {
            const force = try canonical.forceMd5(self.alloc, s);
            try self.ind();
            try self.print("    pub const KEY_HASH_FORCE_MD5 = {s};\n", .{if (force) "true" else "false"});
        }
        try self.ind();
        try self.write("    pub fn serializeKeyHolder(writer: anytype, value: @This()) !void {\n");
        const tr: ir.TypeRef = .{ .named = .{ .struct_ = @constCast(s) } };
        if (!try canonical.supported(self.alloc, tr)) {
            try self.ind();
            try self.write("        _ = writer; _ = value; return error.UnsupportedCanonicalKeyType;\n");
        } else {
            const members = try canonical.fields(self.alloc, s);
            defer self.alloc.free(members);
            const old = self.canonical_key;
            self.canonical_key = true;
            defer self.canonical_key = old;
            if (members.len == 0) {
                try self.ind();
                try self.write("        _ = writer; _ = value;\n");
            }
            for (members) |field| {
                var path = std.ArrayList(u8).empty;
                defer path.deinit(self.alloc);
                try path.appendSlice(self.alloc, "value");
                for (0..field.base_depth) |_| try path.appendSlice(self.alloc, "._base");
                const access = if (field.member.annotations.is_external)
                    try std.fmt.allocPrint(self.alloc, "({s}.{s} orelse return error.MissingExternalMember).*", .{ path.items, field.member.name })
                else
                    try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ path.items, field.member.name });
                defer self.alloc.free(access);
                if (field.member.dimensions.len != 0) {
                    try self.emitWriteArray(field.member.type_ref, access, field.member.dimensions, "        ", 0);
                } else try self.emitWriteForTypeRef(field.member.type_ref, access, "        ");
            }
        }
        try self.ind();
        try self.write("    }\n\n");
        try self.emitKeyCollectionHelpers(&collections);
    }

    fn emitCanonicalUnion(self: *Generator, u: *const ir.Union, default_case: ?ir.UnionCase) anyerror!void {
        var collections = std.ArrayList(KeyCollection).empty;
        defer collections.deinit(self.alloc);
        const previous_collections = self.key_collections;
        self.key_collections = &collections;
        defer self.key_collections = previous_collections;
        try self.ind();
        try self.write("    pub fn serializeKeyHolder(writer: anytype, value: @This()) !void {\n");
        if (!try canonical.supported(self.alloc, .{ .named = .{ .union_ = @constCast(u) } })) {
            try self.ind();
            try self.write("        _ = writer; _ = value; return error.UnsupportedCanonicalKeyType;\n");
        } else {
            const old = self.canonical_key;
            self.canonical_key = true;
            defer self.canonical_key = old;
            // Write discriminant
            try self.emitDiscWriteZig(u.discriminant, "value._d", "        ");
            // Switch on discriminant
            try self.ind();
            try self.write("        switch (value._d) {\n");
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) continue; // emit as else arm
                try self.emitZigUnionCaseArmPattern(u.discriminant, cas, "            ");
                try self.write(" => {\n");
                if (cas.dimensions.len > 0) {
                    const access = try self.caseValueAccess(cas);
                    defer self.alloc.free(access);
                    try self.emitWriteArray(cas.type_ref, access, cas.dimensions, "            ", 0);
                } else {
                    const access = try self.caseValueAccess(cas);
                    defer self.alloc.free(access);
                    try self.emitWriteForTypeRef(cas.type_ref, access, "            ");
                }
                try self.ind();
                try self.write("            },\n");
            }
            if (default_case) |dc| {
                try self.ind();
                try self.write("            else => {\n");
                if (dc.dimensions.len > 0) {
                    const access = try self.caseValueAccess(dc);
                    defer self.alloc.free(access);
                    try self.emitWriteArray(dc.type_ref, access, dc.dimensions, "                ", 0);
                } else {
                    const access = try self.caseValueAccess(dc);
                    defer self.alloc.free(access);
                    try self.emitWriteForTypeRef(dc.type_ref, access, "                ");
                }
                try self.ind();
                try self.write("            },\n");
            } else if (!unionLabelsExhaustive(u)) {
                try self.ind();
                try self.write("            else => {},\n");
            }
            try self.ind();
            try self.write("        }\n");
        }
        try self.ind();
        try self.write("    }\n\n");
        try self.emitKeyCollectionHelpers(&collections);
    }

    /// Emit a body once and use it for both sizing and actual streaming. Each
    /// DHEADER realigns the payload to a four-byte origin, so a fresh counting
    /// writer measures the exact payload independently of the caller's offset.
    fn emitKeyCollection(self: *Generator, tr: ir.TypeRef, dims: []const u64, access: []const u8, extra: []const u8) !void {
        const pending = self.key_collections.?;
        const id = pending.items.len;
        try pending.append(self.alloc, .{ .type_ref = tr, .dimensions = dims });
        try self.ind();
        try self.print("{s}{{\n", .{extra});
        try self.ind();
        try self.print("{s}    const _key_counting = if (comptime @hasDecl(@TypeOf(writer.*), \"isCounting\")) writer.isCounting() else false;\n", .{extra});
        try self.ind();
        try self.print("{s}    if (_key_counting) {{\n", .{extra});
        try self.ind();
        try self.print("{s}        try writer.writeU32(0);\n", .{extra});
        try self.ind();
        try self.print("{s}        const _key_start = writer.len;\n", .{extra});
        try self.ind();
        try self.print("{s}        try _zidl_keyCollection{d}(writer, {s});\n", .{ extra, id, access });
        try self.ind();
        try self.print("{s}        _ = std.math.cast(u32, writer.len - _key_start) orelse return error.Overflow;\n", .{extra});
        try self.ind();
        try self.print("{s}    }} else {{\n", .{extra});
        try self.ind();
        try self.print("{s}        var _key_size = zidl_cdr.Writer(.{{ .version = .xcdr2, .order = .big, .output = .counting }}).initCounting(.xcdr2, .big);\n", .{extra});
        try self.ind();
        try self.print("{s}        try _zidl_keyCollection{d}(&_key_size, {s});\n", .{ extra, id, access });
        try self.ind();
        try self.print("{s}        try writer.writeU32(std.math.cast(u32, _key_size.len) orelse return error.Overflow);\n", .{extra});
        try self.ind();
        try self.print("{s}        try _zidl_keyCollection{d}(writer, {s});\n", .{ extra, id, access });
        try self.ind();
        try self.print("{s}    }}\n", .{extra});
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    fn emitKeyCollectionHelpers(self: *Generator, collections: *std.ArrayList(KeyCollection)) anyerror!void {
        const previous_key = self.canonical_key;
        const previous_depth = self.coll_depth;
        const previous_body = self.key_collection_body;
        self.canonical_key = true;
        self.coll_depth = 0;
        defer self.canonical_key = previous_key;
        defer self.coll_depth = previous_depth;
        defer self.key_collection_body = previous_body;
        var index: usize = 0;
        while (index < collections.items.len) : (index += 1) {
            // Copy before nested collections append and potentially move the list.
            const collection = collections.items[index];
            try self.ind();
            try self.print("    fn _zidl_keyCollection{d}(writer: anytype, value: anytype) anyerror!void {{\n", .{index});
            if (collection.dimensions.len != 0) {
                try self.emitWriteArrayDims(collection.type_ref, "value", collection.dimensions, "        ", 0);
            } else {
                self.key_collection_body = true;
                try self.emitWriteForTypeRef(collection.type_ref, "value", "        ");
            }
            try self.ind();
            try self.write("    }\n\n");
        }
    }

    fn emitMutableStructWrite(self: *Generator, s: *const ir.Struct, key_only: bool) anyerror!void {
        const wire_fields = try canonical.wireFields(self.alloc, s, key_only);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = key_only;
        defer self.wire_key = previous;
        // @mutable: a member list, each member framed (XTypes 1.3 §7.4.3.5.3
        // rules 21-25); an absent optional member is left out.
        try self.ind();
        try self.write("        const _mutable = try writer.beginMutable();\n");
        // Handles are named by wire position: a base's members restart `index`.
        for (wire_fields, 0..) |field, k| {
            var m = field.member.*;
            const path = try canonical.zigMemberPath(self.alloc, field);
            defer self.alloc.free(path);
            m.name = path;
            const idx = field.index;
            const member_id: u32 = memberIdAt(m, idx);
            const mu_str = if (m.annotations.wireMustUnderstand()) "true" else "false";
            const lc = lcLiteral(lcForTypeRef(m.type_ref, m.dimensions));
            if (m.annotations.is_optional) {
                const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{field.member.name});
                defer self.alloc.free(opt_var);
                const cap = try self.optionalCapture(m, opt_var);
                defer self.alloc.free(cap.capture);
                defer self.alloc.free(cap.access);
                try self.ind();
                try self.print("        if (value.{s}) |{s}| {{\n", .{ m.name, cap.capture });
                try self.ind();
                try self.print("            const _em{d} = try writer.beginMember({d}, {s}, {s});\n", .{ k, member_id, mu_str, lc });
                try self.emitStructMemberWrite(m, cap.access, "            ");
                try self.ind();
                try self.print("            try writer.finishMember(_em{d});\n", .{k});
                try self.ind();
                try self.write("        }\n");
                continue;
            }
            const access = try self.memberValueAccess(m);
            defer self.alloc.free(access);
            try self.ind();
            try self.print("        const _em{d} = try writer.beginMember({d}, {s}, {s});\n", .{ k, member_id, mu_str, lc });
            try self.emitStructMemberWrite(m, access, "        ");
            try self.ind();
            try self.print("        try writer.finishMember(_em{d});\n", .{k});
        }
        try self.ind();
        try self.write("        try writer.finishMutable(_mutable);\n");
    }

    /// The body of `serialize` (or `serializeKeyValue`) over `value` and
    /// `writer`: the struct's, or (`builder_owner`) its builder's.
    fn emitStructSerializeBody(self: *Generator, s: *const ir.Struct, projection: bool) anyerror!void {
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility == .appendable;
        const wire_fields = try canonical.wireFields(self.alloc, s, projection);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = projection;
        defer self.wire_key = previous;
        if (wire_fields.len == 0) {
            try self.write("        _ = value;\n");
            if (!mutable and !appendable) try self.write("        _ = writer;\n");
        }
        if (mutable) return self.emitMutableStructWrite(s, projection);
        if (appendable) {
            try self.ind();
            try self.write("        const _dh = try writer.reserveDheaderMaybe();\n");
        }

        for (wire_fields) |field| {
            var m = field.member.*;
            const path = try canonical.zigMemberPath(self.alloc, field);
            defer self.alloc.free(path);
            m.name = path;
            if (m.annotations.is_optional) {
                // Scope the XCDR1 value origin independently of its parent.
                const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{field.member.name});
                defer self.alloc.free(opt_var);
                const cap = try self.optionalCapture(m, opt_var);
                defer self.alloc.free(cap.capture);
                defer self.alloc.free(cap.access);
                try self.ind();
                try self.print("        {{ const _scope = try writer.beginOptionalMember({d}, {}, value.{s} != null);\n", .{ m.annotations.memberId(@intCast(field.index)), m.annotations.wireMustUnderstand(), m.name });
                try self.ind();
                try self.write("        defer writer.cancelOptionalMember(_scope);\n");
                try self.ind();
                try self.print("        if (value.{s}) |{s}| {{\n", .{ m.name, cap.capture });
                try self.emitStructMemberWrite(m, cap.access, "            ");
                try self.ind();
                try self.write("        }\n");
                try self.ind();
                try self.write("        try writer.finishOptionalMember(_scope); }\n");
                continue;
            }
            const access = try self.memberValueAccess(m);
            defer self.alloc.free(access);
            try self.emitStructMemberWrite(m, access, "        ");
        }
        if (appendable) {
            try self.ind();
            try self.write("        try writer.patchDheaderMaybeChecked(_dh);\n");
        }
    }

    fn emitStructValueFns(self: *Generator, s: *const ir.Struct, projection: bool) anyerror!void {
        if (!projection) try self.emitValidatedRead(self.structNeedsCleanup(s));
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility == .appendable;
        const wire_fields = try canonical.wireFields(self.alloc, s, projection);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = projection;
        defer self.wire_key = previous;
        const needs_alloc = blk: {
            for (wire_fields) |field| if (memberNeedsAllocator(field.member.*)) break :blk true;
            break :blk false;
        };
        // ── serialize ────────────────────────────────────────────────────────
        try self.ind();
        try self.print("    pub fn {s}(writer: anytype, value: @This()) !void {{\n", .{if (projection) "serializeKeyValue" else "serialize"});
        try self.emitStructSerializeBody(s, projection);
        try self.ind();
        try self.write("    }\n\n");

        // ── deserializeInto ──────────────────────────────────────────────────
        const struct_has_deinit = self.structNeedsCleanup(s);
        try self.ind();
        try self.print("    pub fn {s}(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {{\n", .{if (projection) "deserializeKeyValueInto" else "deserializeInto"});
        if (wire_fields.len == 0) {
            try self.write("        out.* = .{};\n");
            if (!mutable and !appendable) try self.write("        _ = reader;\n");
        }
        if (struct_has_deinit and !projection) {
            // A mid-decode error leaves `out` self-cleaning instead of relying
            // on the caller's `defer out.deinit(alloc)` idiom — safe because
            // generated `deinit()` is idempotent, so the caller's own `defer`
            // (if present) still fires harmlessly afterward.
            try self.ind();
            try self.write("        errdefer out.deinit(allocator);\n");
        } else if (!needs_alloc) {
            try self.ind();
            try self.write("        _ = allocator;\n");
        }

        if (mutable) {
            // @mutable: read DHEADER for end pos, loop on EMHEADER-framed members.
            try self.emitMutableReadOpen();
            if (wire_fields.len > 0) {
                try self.ind();
                try self.print("        var _seen: [{d}]bool = @splat(false);\n", .{wire_fields.len});
            }
            // Omitted optionals are absent, though their field default may be set.
            try self.emitClearOptionals(wire_fields);
            try self.emitMutableMemberLoop();
            try self.ind();
            try self.write("            switch (_emh.member_id) {\n");
            for (wire_fields, 0..) |field, seen_idx| {
                var m = field.member.*;
                const path = try canonical.zigMemberPath(self.alloc, field);
                defer self.alloc.free(path);
                m.name = path;
                const idx = field.index;
                const member_id: u32 = memberIdAt(m, idx);
                try self.ind();
                try self.print("                {d} => {{\n", .{member_id});
                try self.print("                    if (_seen[{d}]) return error.DuplicateMember; _seen[{d}] = true;\n", .{ seen_idx, seen_idx });
                if (m.annotations.is_optional) {
                    // For @mutable+@optional: member appears → value is present.
                    try self.emitOptionalMemberDecode(m, "                    ");
                } else {
                    const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                    defer self.alloc.free(out_expr);
                    if (m.annotations.is_external) {
                        try self.emitReadExternalMember(m, out_expr, "                    ", false);
                    } else {
                        try self.emitMemberValueRead(m, out_expr, "                    ");
                    }
                }
                try self.ind();
                try self.write("                    if (reader.strict_validation and !reader.memberFullyRead()) return error.InvalidMemberLength;\n");
                try self.write("                },\n");
            }
            try self.ind();
            try self.write("                else => {\n");
            try self.ind();
            try self.write("                    if (_emh.must_understand) return error.UnknownMustUnderstand;\n");
            try self.ind();
            try self.write("                },\n");
            try self.ind();
            try self.write("            }\n");
            try self.ind();
            try self.write("        }\n");
            for (wire_fields, 0..) |field, seen_idx| {
                if (!field.member.annotations.is_optional) try self.print("        if (reader.strict_validation and !_seen[{d}]) return error.MissingRequiredMember;\n", .{seen_idx});
            }
        } else {
            if (appendable) {
                try self.emitReaderWindow("        ", "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
            }
            const absent_from = canonical.absentFrom(wire_fields);
            const framed = appendable and absent_from < wire_fields.len;
            if (framed) try self.emitClearOptionals(wire_fields[absent_from..]);
            if (framed) try self.emitFrameEndOpen();

            for (wire_fields, 0..) |field, k| {
                var m = field.member.*;
                const path = try canonical.zigMemberPath(self.alloc, field);
                defer self.alloc.free(path);
                m.name = path;
                if (framed and k >= absent_from) try self.emitFrameEndCheck("        ");
                if (m.annotations.is_optional) {
                    try self.ind();
                    try self.print("        {{ var _scope = try reader.beginOptionalMember({d});\n", .{m.annotations.memberId(@intCast(field.index))});
                    try self.ind();
                    try self.write("        defer _scope.close();\n");
                    try self.ind();
                    try self.write("        if (_scope.present) {\n");
                    try self.emitOptionalMemberDecode(m, "            ");
                    try self.ind();
                    try self.write("        } else {\n");
                    try self.ind();
                    try self.print("            out.{s} = null;\n", .{m.name});
                    try self.ind();
                    try self.write("        } }\n");
                    continue;
                }
                const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                defer self.alloc.free(out_expr);
                if (m.annotations.is_external) {
                    try self.emitReadExternalMember(m, out_expr, "        ", false);
                } else {
                    try self.emitMemberValueRead(m, out_expr, "        ");
                }
            }
            if (framed) try self.emitFrameEndClose();
        }
        try self.emitExternalDefaults(wire_fields);
        try self.ind();
        try self.write("    }\n\n");
    }

    /// A non-optional external member is never null (XTypes 1.3
    /// §7.3.1.2.1.4): one a mutable struct's data leaves out takes its
    /// default, in an allocation of its own.
    fn emitExternalDefaults(self: *Generator, wire_fields: []const canonical.Field) !void {
        for (wire_fields) |field| {
            const m = field.member.*;
            if (!m.annotations.is_external or m.annotations.is_optional) continue;
            const path = try canonical.zigMemberPath(self.alloc, field);
            defer self.alloc.free(path);
            const member_type = try std.fmt.allocPrint(self.alloc, "@TypeOf(out.{s})", .{path});
            defer self.alloc.free(member_type);
            const pointee = try self.externalPointeeOf(member_type);
            defer self.alloc.free(pointee);
            const initial = try self.defaultForArrayRef(m.type_ref, m.dimensions);
            defer self.alloc.free(initial);
            try self.ind();
            try self.print("        if (out.{s} == null) {{ const _p = try allocator.create({s}); _p.* = {s}; out.{s} = _p; }}\n", .{ path, pointee, initial, path });
        }
    }

    fn emitStructSerializeFns(self: *Generator, s: *const ir.Struct) anyerror!void {
        try self.checkNames(s, &.{
            "serializeKeyHolder", "has_key",           "deserializeValidated",    "serialize",
            "deserializeInto",    "serializeKeyValue", "deserializeKeyValueInto", "skip",
        }, "codec declaration");
        const ext = s.annotations.extensibility;
        const mutable = ext == .mutable;
        const appendable = ext == .appendable; // true only for strictly @appendable

        const has_key = structHasKey(s);
        try self.emitCanonicalStruct(s);

        const struct_has_deinit = self.structNeedsCleanup(s);
        const needs_alloc = blk: {
            for (s.members) |m| if (memberNeedsAllocator(m)) break :blk true;
            break :blk false;
        };

        // has_key constant
        try self.ind();
        try self.print("    pub const has_key = {s};\n\n", .{if (has_key) "true" else "false"});

        try self.emitStructValueFns(s, false);
        try self.emitStructValueFns(s, true);

        // skip (allocation-free fast-forward over one full serialized sample)
        try self.ind();
        try self.write("    /// Structural traversal only; success is not sample admission.\n    pub fn skip(reader: anytype) !void {\n");
        if (!mutable and !appendable and s.members.len == 0 and s.base == null) try self.write("        _ = reader;\n");
        if (mutable) {
            try self.ind();
            try self.write("        try reader.skipMutable();\n");
        } else {
            if (appendable) {
                try self.ind();
                try self.write("        if (reader.isXcdr2()) {\n");
                try self.ind();
                try self.write("            const _size = try reader.readDheader();\n");
                try self.ind();
                try self.write("            try reader.skip(_size);\n");
                try self.ind();
                try self.write("            return;\n");
                try self.ind();
                try self.write("        }\n");
            }
            if (s.base) |base| {
                const base_zig = try self.qualNameToZig(ir.typeDeclQualifiedName(base));
                defer self.alloc.free(base_zig);
                try self.ind();
                try self.print("        try {s}.skip(reader);\n", .{base_zig});
            }
            for (s.members) |m| {
                try self.emitSkipMember(m, "        ");
            }
        }
        try self.ind();
        try self.write("    }\n");

        // serializeKey (only if has_key)
        if (has_key) {
            try self.checkNames(s, &.{ "KEY_HASH_FORCE_MD5", "serializeKey", "deserializeKeyInto", "computeKeyHash", "computeKeyHashChecked" }, "key declaration");
            const previous_wire_key = self.wire_key;
            self.wire_key = true;
            defer self.wire_key = previous_wire_key;

            try self.write("\n");
            try self.ind();
            try self.write("    pub fn serializeKey(writer: anytype, value: @This()) !void {\n");
            try self.ind();
            try self.write("        try @This().serializeKeyValue(writer, value);\n");
            try self.ind();
            try self.write("    }\n\n");
            try self.ind();
            try self.write("    pub fn deserializeKeyInto(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {\n");
            try self.ind();
            try self.write("        try @This().deserializeKeyValueInto(out, reader, allocator);\n");
            try self.ind();
            try self.write("    }\n");

            try self.write("\n");
            try self.ind();
            try self.write("    pub fn computeKeyHash(value: *const @This()) [16]u8 {\n");
            try self.ind();
            try self.write("        return @This().computeKeyHashChecked(value) catch unreachable;\n");
            try self.ind();
            try self.write("    }\n\n");
            try self.ind();
            try self.write("    pub fn computeKeyHashChecked(value: *const @This()) ![16]u8 {\n");
            try self.ind();
            try self.write("        var _khw = zidl_cdr.KeyHashWriter.init();\n");
            try self.ind();
            try self.write("        try @This().serializeKeyHolder(&_khw, value.*);\n");
            try self.ind();
            try self.write("        return _khw.finalForType(KEY_HASH_FORCE_MD5);\n");
            try self.ind();
            try self.write("    }\n");

            self.wire_key = previous_wire_key;
            if (interface.supportsSelection(s)) {
                try self.checkNames(s, &.{ "computeKeyHashFromCdr", "computeKeyHashFromCdrKeyOnly", "keyCdr", "projectKeyFromCdr" }, "key projection method");
                try self.emitComputeKeyHashFromCdr(s);
                try self.emitComputeKeyHashFromCdrKeyOnly(s);
                try self.emitSelectiveFns(s);
                try self.emitKeyCdrFns(s);
            }
        } else if (interface.supportsSelection(s)) {
            try self.emitSelectiveFns(s);
        }

        // PL_CDR functions (only for @mutable types when --zig-pl-cdr is set)
        if (mutable and self.opts.pl_cdr) {
            try self.checkNames(s, &.{ "serializePlCdr", "deserializeFromPlCdr" }, "PL_CDR method");
            try self.write("\n");
            try self.ind();
            try self.write("    pub fn serializePlCdr(writer: anytype, value: @This()) !void {\n");
            for (s.members, 0..) |m, idx| {
                const pid: u32 = memberIdAt(m, idx);
                if (m.annotations.is_pl_repeated) {
                    // @pl_repeated: emit one PID entry per element instead of a single
                    // length-prefixed sequence parameter.
                    const elem_tr = m.type_ref.sequence.element.*;
                    if (m.annotations.is_optional) {
                        const seq_var = try std.fmt.allocPrint(self.alloc, "_seq_{d}", .{idx});
                        defer self.alloc.free(seq_var);
                        try self.ind();
                        try self.print("        if (value.{s}) |{s}| {{\n", .{ m.name, seq_var });
                        try self.ind();
                        try self.print("            if ({s}._buffer) |_sb| {{\n", .{seq_var});
                        try self.ind();
                        try self.print("                for (_sb[0..{s}._length]) |_elem| {{\n", .{seq_var});
                        try self.ind();
                        try self.print("                    const _ph = try writer.reservePlParam({d});\n", .{pid});
                        try self.emitWriteForTypeRef(elem_tr, "_elem", "                    ");
                        try self.ind();
                        try self.write("                    try writer.patchPlParam(_ph);\n");
                        try self.ind();
                        try self.write("                }\n");
                        try self.ind();
                        try self.write("            }\n");
                        try self.ind();
                        try self.write("        }\n");
                    } else {
                        try self.ind();
                        try self.print("        if (value.{s}._buffer) |_sb| {{\n", .{m.name});
                        try self.ind();
                        try self.print("            for (_sb[0..value.{s}._length]) |_elem| {{\n", .{m.name});
                        try self.ind();
                        try self.print("                const _ph = try writer.reservePlParam({d});\n", .{pid});
                        try self.emitWriteForTypeRef(elem_tr, "_elem", "                ");
                        try self.ind();
                        try self.write("                try writer.patchPlParam(_ph);\n");
                        try self.ind();
                        try self.write("            }\n");
                        try self.ind();
                        try self.write("        }\n");
                    }
                } else if (m.annotations.is_optional) {
                    // @optional: only emit param when value is present (no presence byte)
                    const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{m.name[if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |i| i + 1 else 0..]});
                    defer self.alloc.free(opt_var);
                    // An external one is captured as its pointer.
                    const opt_access = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ opt_var, if (m.annotations.is_external) ".*" else "" });
                    defer self.alloc.free(opt_access);
                    try self.ind();
                    try self.print("        if (value.{s}) |{s}| {{\n", .{ m.name, opt_var });
                    try self.ind();
                    try self.print("            const _ph{d} = try writer.reservePlParam({d});\n", .{ idx, pid });
                    if (m.dimensions.len > 0) {
                        try self.emitWriteArray(m.type_ref, opt_access, m.dimensions, "            ", 0);
                    } else {
                        try self.emitWriteForTypeRef(m.type_ref, opt_access, "            ");
                    }
                    try self.ind();
                    try self.print("            try writer.patchPlParam(_ph{d});\n", .{idx});
                    try self.ind();
                    try self.write("        }\n");
                } else {
                    const access = try self.memberValueAccess(m);
                    defer self.alloc.free(access);
                    try self.ind();
                    try self.print("        const _ph{d} = try writer.reservePlParam({d});\n", .{ idx, pid });
                    if (m.dimensions.len > 0) {
                        try self.emitWriteArray(m.type_ref, access, m.dimensions, "        ", 0);
                    } else {
                        try self.emitWriteForTypeRef(m.type_ref, access, "        ");
                    }
                    try self.ind();
                    try self.print("        try writer.patchPlParam(_ph{d});\n", .{idx});
                }
            }
            if (self.plRetainsUnknown(s)) {
                try self.ind();
                try self.write("        for (value.unknown_params) |_rp| try writer.writeRawParam(_rp.pid, _rp.bytes);\n");
            }
            try self.ind();
            try self.write("        try writer.writePlSentinel();\n");
            try self.ind();
            try self.write("    }\n\n");

            // deserializeFromPlCdr
            const pl_retain = self.plRetainsUnknown(s);
            // A standard PL_CDR PID is 15 bits: the decode switch's
            // discriminant (below) is the whole PID, must-understand bit
            // 0x4000 included, unless the vendor bit 0x8000 routes it to the
            // sentinel 0x1_0000. An `@id` above 0x7FFF can never be reached
            // by a standard wire PID, and `@id(0x1_0000)` would catch every
            // vendor PID instead of retaining/skipping it (RTPS 2.5
            // §9.6.4.2.1). Reject both at generation time.
            for (s.members, 0..) |m, idx| {
                if (memberIdAt(m, idx) > 0x7FFF) return error.PlCdrMemberIdOutOfRange;
            }
            try self.ind();
            try self.write("    /// `out` must be a fresh `.{}` (a retaining type returns\n");
            try self.ind();
            try self.write("    /// `error.RetainedOutputNotEmpty` otherwise). On error `out` may be left\n");
            try self.ind();
            try self.write("    /// partially populated — the caller `deinit`s it, same contract as\n");
            try self.ind();
            try self.write("    /// `deserializeInto`:\n");
            try self.ind();
            try self.write("    /// `var v: @This() = .{}; defer v.deinit(a); try deserializeFromPlCdr(&v, ...);`.\n");
            try self.ind();
            try self.write("    pub fn deserializeFromPlCdr(out: *@This(), reader: anytype, allocator: std.mem.Allocator, mode: zidl_cdr.PlMode) !void {\n");
            if (!needs_alloc and !pl_retain and !struct_has_deinit) {
                try self.ind();
                try self.write("        _ = allocator;\n");
            }
            if (pl_retain) {
                // Reusing a populated `out` cannot be made safe here: the
                // retained buffers belong to whichever allocator the previous
                // decode used, which this call does not know. Require a fresh
                // `out` rather than leak the old slice or free it through a
                // possibly-different allocator. This check must run before the
                // `errdefer out.deinit()` below so rejecting a non-fresh `out`
                // never tears down the caller's still-owned existing state.
                try self.ind();
                try self.write("        if (out.unknown_params.len != 0) return error.RetainedOutputNotEmpty;\n");
            }
            if (struct_has_deinit) {
                // See the matching comment on `deserializeInto` — safe because
                // `deinit()` is idempotent against a caller's own `defer`.
                try self.ind();
                try self.write("        errdefer out.deinit(allocator);\n");
            }
            if (pl_retain) {
                try self.ind();
                try self.write("        var _unknown: std.ArrayListUnmanaged(zidl_cdr.RawParam) = .empty;\n");
                try self.ind();
                try self.write("        errdefer {\n");
                try self.ind();
                try self.write("            for (_unknown.items) |_rp| allocator.free(_rp.bytes);\n");
                try self.ind();
                try self.write("            _unknown.deinit(allocator);\n");
                try self.ind();
                try self.write("        }\n");
            }
            // Strict mode flags a non-`@pl_repeated` member whose PID appears
            // more than once. Indexed by member position; slots for repeated
            // members are never touched.
            try self.ind();
            try self.print("        var _seen_pl: [{d}]bool = @splat(false);\n", .{s.members.len});
            try self.ind();
            try self.write("        _ = &_seen_pl;\n");
            try self.ind();
            try self.write("        while (try reader.readPlParam(mode)) |_p| {\n");
            // RTPS 2.5 §9.6.4.2.1: bit 0x8000 marks a vendor-specific PID whose
            // low 15 bits are the vendor's own private numbering, never one of
            // this struct's `@id`s. Force those to the `else` arm instead of
            // letting them alias a standard PID (e.g. RTI Connext's 0x8021
            // colliding with 0x0021 here, which corrupted decode of an
            // unrelated member). The must-understand bit 0x4000 is part of
            // a standard PID (PID_DOMAIN_TAG is 0x4014, Table 9.18), not a
            // flag to strip: 0x4014 and 0x0014 are different parameters.
            try self.ind();
            try self.write("            const _stdpid: u32 = if ((_p.pid & 0x8000) != 0) 0x1_0000 else _p.pid;\n");
            try self.ind();
            try self.write("            switch (_stdpid) {\n");
            for (s.members, 0..) |m, idx| {
                const pid: u32 = memberIdAt(m, idx);
                try self.ind();
                try self.print("                {d} => {{\n", .{pid});
                if (!m.annotations.is_pl_repeated) {
                    // A non-repeated member's PID appearing twice is ambiguous.
                    try self.ind();
                    try self.print("                    if (mode == .strict and _seen_pl[{d}]) return error.DuplicateParameter;\n", .{idx});
                    try self.ind();
                    try self.print("                    _seen_pl[{d}] = true;\n", .{idx});
                }
                if (m.annotations.is_pl_repeated) {
                    // @pl_repeated: each occurrence of this PID carries one element;
                    // accumulate into the sequence.
                    const elem_tr = m.type_ref.sequence.element.*;
                    if (m.annotations.is_optional) {
                        // ?std.ArrayListUnmanaged(T): initialise on first occurrence.
                        try self.ind();
                        try self.print("                    if (out.{s} == null) out.{s} = .{{}};\n", .{ m.name, m.name });
                        const seq_expr = try std.fmt.allocPrint(self.alloc, "out.{s}.?", .{m.name});
                        defer self.alloc.free(seq_expr);
                        try self.emitPlRepeatedElementAppend(elem_tr, seq_expr, "                    ");
                    } else {
                        const seq_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                        defer self.alloc.free(seq_expr);
                        try self.emitPlRepeatedElementAppend(elem_tr, seq_expr, "                    ");
                    }
                } else if (m.annotations.is_optional) {
                    // Presence implied by PID appearing in the stream
                    try self.emitOptionalMemberDecode(m, "                    ");
                } else {
                    const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                    defer self.alloc.free(out_expr);
                    if (m.annotations.is_external) {
                        try self.emitReadExternalMember(m, out_expr, "                    ", false);
                    } else {
                        try self.emitMemberValueRead(m, out_expr, "                    ");
                    }
                }
                try self.ind();
                try self.write("                },\n");
            }
            // Unknown PID. In strict mode a must-understand parameter (RTPS 2.5
            // §9.6.4: pid & 0x4000) fails the decode. Otherwise it is retained
            // verbatim (@pl_retain_unknown) or skipped.
            try self.ind();
            try self.write("                else => {\n");
            try self.ind();
            try self.write("                    if (mode == .strict and (_p.pid & 0x4000) != 0) return error.UnknownMustUnderstand;\n");
            if (pl_retain) {
                try self.ind();
                try self.write("                    const _rv = try allocator.dupe(u8, reader.data[_p.value_start .. _p.value_start + _p.byte_len]);\n");
                try self.ind();
                try self.write("                    errdefer allocator.free(_rv);\n");
                try self.ind();
                try self.write("                    try _unknown.append(allocator, .{ .pid = _p.pid, .bytes = _rv });\n");
            }
            try self.ind();
            try self.write("                },\n");
            try self.ind();
            try self.write("            }\n");
            // Strict mode: a known member whose encoding consumed more than the
            // parameter's declared length read into the next parameter. Reject
            // rather than keep the corrupted value. (Reading fewer bytes than
            // declared is fine — a newer peer may have appended data; seekTo
            // skips it.)
            try self.ind();
            try self.write("            if (mode == .strict and reader.pos > _p.end_pos) return error.TruncatedParameter;\n");
            try self.ind();
            try self.write("            try reader.seekTo(_p.end_pos);\n");
            try self.ind();
            try self.write("        }\n");
            {
                const pl_fields = try canonical.wireFields(self.alloc, s, false);
                defer self.alloc.free(pl_fields);
                try self.emitExternalDefaults(pl_fields);
            }
            if (pl_retain) {
                try self.ind();
                try self.write("        out.unknown_params = try _unknown.toOwnedSlice(allocator);\n");
            }
            try self.ind();
            try self.write("    }\n");
        }

        // deinit + clone — see memberNeedsCleanup/structNeedsCleanup.
        if (self.structNeedsCleanup(s)) {
            try self.write("\n");
            try self.emitStructDeinitFn(s);
            try self.write("\n");
            try self.emitStructCloneFn(s);
        }
    }

    /// Emit `computeKeyHashFromCdr`, the Zig-backend equivalent of the C/C++
    /// backends' generated `{Type}_compute_key_hash_from_cdr`.
    ///
    /// Contract: `payload` is a **complete serialized sample** (an ALIVE
    /// write), not a key-only payload. Uses `deserializeSelected(KEY_FIELD_MASK)`
    /// (always generated alongside this function; see `emitSelectiveFns`),
    /// which walks every member in declaration order, decoding the `@key`
    /// ones and *skipping* (not decoding) the rest -- so a non-leading `@key`
    /// member is read correctly regardless of what precedes it. This is the
    /// name a caller should reach for by default; `computeKeyHashFromCdrKeyOnly`
    /// below is the narrower sibling for a genuine key-only wire payload
    /// (RTPS DISPOSE/UNREGISTER, the K flag case).
    ///
    /// Unlike the C backend (which resolves its allocator from a global,
    /// process-wide override defaulting to malloc/free -- see zidl-cdr's
    /// `zidl_cdr_set_allocator`), this stays consistent with the rest of the
    /// Zig runtime's explicit-allocator idiom: `ctx` is a `*const
    /// std.mem.Allocator` supplied by the caller at registration time (via
    /// `TypeSupport.ctx`), used only for any variable-length key fields
    /// `deserializeSelected` needs to allocate. Keyless structs never
    /// dereference it, matching `TypeSupport.ctx`'s existing "Zig-native
    /// implementations that need no state may pass `undefined`" contract.
    ///
    /// `_key_value` is a fully local temporary -- nothing else ever sees it --
    /// so `deinitSelected` runs via `defer` unconditionally, success or
    /// failure: `deserializeSelected` zeroes `_key_value` before touching any
    /// field, and `deinitSelected`'s own contract is "safe on a
    /// zeroed-then-partially-filled value" (see `emitSelectiveFns`'s doc
    /// comment) -- it never double-frees a field that decode never reached or
    /// that failed before allocating.
    fn emitComputeKeyHashFromCdr(self: *Generator, s: *const ir.Struct) !void {
        _ = s;
        try self.write("\n");
        try self.ind();
        try self.write("    /// Key extraction only; a returned hash is not sample admission.\n    pub fn computeKeyHashFromCdr(ctx: *anyopaque, payload: []const u8) [16]u8 {\n");
        try self.ind();
        try self.write("        const allocator: *const std.mem.Allocator = @ptrCast(@alignCast(ctx));\n");
        try self.ind();
        try self.write("        var _reader = zidl_cdr.CdrReader.init(payload) catch return std.mem.zeroes([16]u8);\n");
        try self.ind();
        try self.write("        var _key_value: @This() = .{};\n");
        try self.ind();
        try self.write("        defer _key_value.deinitSelected(@This().KEY_FIELD_MASK, allocator.*);\n");
        try self.ind();
        try self.write("        @This().deserializeSelected(&_reader, @This().KEY_FIELD_MASK, &_key_value, allocator.*) catch return std.mem.zeroes([16]u8);\n");
        try self.ind();
        try self.write("        return @This().computeKeyHash(&_key_value);\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// Emit key-only CDR and project complete samples into the same XCDR version.
    fn emitKeyCdrFns(self: *Generator, s: *const ir.Struct) !void {
        const header = switch (s.annotations.extensibility) {
            .final => "writeEncapHeader",
            .appendable => "writeEncapHeaderDelimited",
            .mutable => "writeEncapHeaderMutable",
        };
        try self.write("\n");
        try self.ind();
        try self.write("    /// This value's key-only CDR with its encapsulation header.\n");
        try self.ind();
        try self.write("    pub fn keyCdr(value: *const @This(), xcdr2: bool, allocator: std.mem.Allocator) ![]u8 {\n");
        try self.ind();
        try self.write("        const _Self = @This();\n");
        try self.ind();
        try self.write("        const _Enc = struct {\n");
        try self.ind();
        try self.write("            fn x2(w: anytype, v: *const _Self) !void {\n");
        try self.ind();
        try self.print("                try w.{s}();\n", .{header});
        try self.ind();
        try self.write("                try _Self.serializeKey(w, v.*);\n");
        try self.ind();
        try self.write("            }\n");
        try self.ind();
        try self.write("            fn x1(w: anytype, v: *const _Self) !void {\n");
        try self.ind();
        try self.write("                try w.writeEncapHeader();\n");
        try self.ind();
        try self.write("                try _Self.serializeKey(w, v.*);\n");
        try self.ind();
        try self.write("            }\n");
        try self.ind();
        try self.write("        };\n");
        try self.ind();
        try self.write("        if (xcdr2) return zidl_cdr.serializeAlloc(_cdr_fast, .xcdr2, .little, allocator, value, _Enc.x2);\n");
        try self.ind();
        try self.write("        return zidl_cdr.serializeAlloc(_cdr_fast, .xcdr1, .little, allocator, value, _Enc.x1);\n");
        try self.ind();
        try self.write("    }\n");
        try self.write("\n");
        try self.ind();
        try self.write("    /// A complete sample's key-only CDR, or null.\n");
        try self.ind();
        try self.write("    pub fn projectKeyFromCdr(ctx: *anyopaque, _sample: []const u8, allocator: std.mem.Allocator) ?[]u8 {\n");
        try self.ind();
        try self.write("        _ = ctx;\n");
        try self.ind();
        try self.write("        var _reader = zidl_cdr.CdrReader.init(_sample) catch return null;\n");
        try self.ind();
        try self.write("        var _key_value: @This() = .{};\n");
        try self.ind();
        try self.write("        defer _key_value.deinitSelected(@This().KEY_FIELD_MASK, allocator);\n");
        try self.ind();
        try self.write("        @This().deserializeSelected(&_reader, @This().KEY_FIELD_MASK, &_key_value, allocator) catch return null;\n");
        try self.ind();
        try self.write("        return _key_value.keyCdr(_reader.isXcdr2(), allocator) catch null;\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// Emit `computeKeyHashFromCdrKeyOnly`, the narrow sibling of
    /// `computeKeyHashFromCdr` above for a genuine key-only wire payload --
    /// RTPS DISPOSE/UNREGISTER (the DATA submessage K flag case), where
    /// `payload` contains *only* the `@key` members, back to back, nothing
    /// else. Uses `deserializeKeyInto`, which assumes exactly that shape and
    /// is correct for it regardless of where the `@key` members sit in the
    /// struct's declared member order -- `serializeKey` never writes non-key
    /// bytes, so there is nothing to skip. Do not call this with a full ALIVE
    /// sample; use `computeKeyHashFromCdr` for that.
    fn emitComputeKeyHashFromCdrKeyOnly(self: *Generator, s: *const ir.Struct) !void {
        const needs_cleanup = self.structNeedsCleanup(s);
        try self.write("\n");
        try self.ind();
        try self.write("    pub fn computeKeyHashFromCdrKeyOnly(ctx: *anyopaque, payload: []const u8) [16]u8 {\n");
        try self.ind();
        try self.write("        const allocator: *const std.mem.Allocator = @ptrCast(@alignCast(ctx));\n");
        try self.ind();
        try self.write("        var _reader = zidl_cdr.CdrReader.init(payload) catch return std.mem.zeroes([16]u8);\n");
        try self.ind();
        try self.write("        var _key_value: @This() = .{};\n");
        if (needs_cleanup) {
            try self.ind();
            try self.write("        defer _key_value.deinit(allocator.*);\n");
        }
        try self.ind();
        try self.write("        @This().deserializeKeyInto(&_key_value, &_reader, allocator.*) catch return std.mem.zeroes([16]u8);\n");
        try self.ind();
        try self.write("        return @This().computeKeyHash(&_key_value);\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// Emit the selective-parse family for a Topic struct:
    ///
    ///   pub const FieldMask = u64;                  // member index -> bit
    ///   pub const KEY_FIELD_MASK: FieldMask = ...;  // bits of the @key members
    ///   pub fn fieldIndex(name) ?u6                 // "temp" -> 3
    ///   pub fn deserializeSelected(reader, want, out, allocator) !void
    ///   pub fn deinitSelected(self, want, alloc) void
    ///
    /// `deserializeSelected` walks the members in declaration order, decoding
    /// the ones whose bit is set in `want` and *skipping* (not decoding) the
    /// rest -- so `get_key_value` and a ContentFilteredTopic/QueryCondition
    /// only pay for the fields they reference, never a full decode of a large
    /// non-key/non-referenced member. `deinitSelected` frees exactly the
    /// wanted heap members (mirrors `deinit`, gated by the mask). `out` is
    /// zeroed first, so a plain `deinit` on the result is also safe (every
    /// heap free is `len`/`_release`-guarded), but `deinitSelected` is the
    /// precise path, incl. for an `errdefer` around a failed parse.
    ///
    /// Fallbacks (mask ignored, behaves like `deserializeInto`/`deinit`):
    /// a struct with a base type, or with more than 64 members. `@mutable`
    /// never reaches here (not a Topic type).
    fn emitSelectiveFns(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{ "FieldMask", "KEY_FIELD_MASK", "fieldIndex", "deserializeSelected", "deinitSelected" }, "field selection declaration");
        const ext = s.annotations.extensibility;
        const appendable = ext == .appendable;
        const fallback = !interface.usesFieldMask(s);
        const needs_cleanup = self.structNeedsCleanup(s);
        const needs_alloc = blk: {
            for (s.members) |m| if (memberNeedsAllocator(m)) break :blk true;
            break :blk false;
        };

        // FieldMask + KEY_FIELD_MASK
        try self.write("\n");
        try self.ind();
        try self.write("    pub const FieldMask = u64;\n");
        try self.ind();
        try self.write("    pub const KEY_FIELD_MASK: FieldMask = ");
        if (fallback) {
            try self.write("0"); // unused in the fallback path
        } else {
            var first = true;
            for (s.members, 0..) |m, idx| {
                if (!m.annotations.is_key) continue;
                if (!first) try self.write(" | ");
                try self.print("(1 << {d})", .{idx});
                first = false;
            }
            if (first) try self.write("0");
        }
        try self.write(";\n");

        // fieldIndex
        try self.ind();
        try self.write("    pub fn fieldIndex(name: []const u8) ?u6 {\n");
        if (fallback) {
            try self.ind();
            try self.write("        _ = name;\n");
            try self.ind();
            try self.write("        return null;\n");
        } else {
            for (s.members, 0..) |m, idx| {
                try self.ind();
                try self.print("        if (std.mem.eql(u8, name, \"{s}\")) return {d};\n", .{ m.name, idx });
            }
            try self.ind();
            try self.write("        return null;\n");
        }
        try self.ind();
        try self.write("    }\n");

        // deserializeSelected
        try self.ind();
        try self.write("    /// Field projection only; skipped content is not validated.\n    pub fn deserializeSelected(reader: anytype, want: FieldMask, out: *@This(), allocator: std.mem.Allocator) !void {\n");
        if (fallback) {
            try self.ind();
            try self.write("        _ = want;\n");
            try self.ind();
            try self.write("        out.* = .{};\n");
            try self.ind();
            try self.write("        try @This().deserializeInto(out, reader, allocator);\n");
            try self.ind();
            try self.write("    }\n");
        } else {
            if (!needs_alloc) {
                try self.ind();
                try self.write("        _ = allocator;\n");
            }
            try self.ind();
            try self.write("        out.* = .{};\n");
            if (appendable) {
                try self.emitReaderWindow("        ", "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
            }
            const absent_from = canonical.absentFromMembers(s.members);
            const framed = appendable and absent_from < s.members.len;
            // A missing optional is absent, though its field default may be set.
            if (framed) for (s.members[absent_from..]) |m| if (m.annotations.is_optional) {
                try self.ind();
                try self.print("        out.{s} = null;\n", .{m.name});
            };
            if (framed) try self.emitFrameEndOpen();
            for (s.members, 0..) |m, idx| {
                const out_expr = try std.fmt.allocPrint(self.alloc, "out.{s}", .{m.name});
                defer self.alloc.free(out_expr);
                if (framed and idx >= absent_from) try self.emitFrameEndCheck("        ");
                try self.ind();
                try self.print("        if (want & (1 << {d}) != 0) {{\n", .{idx});
                try self.emitReadMember(m, out_expr, "            ");
                try self.ind();
                try self.write("        } else {\n");
                try self.emitSkipMember(m, "            ");
                try self.ind();
                try self.write("        }\n");
            }
            if (framed) try self.emitFrameEndClose();
            try self.ind();
            try self.write("    }\n");
        }

        // deinitSelected
        try self.ind();
        try self.write("    pub fn deinitSelected(self: *@This(), want: FieldMask, alloc: std.mem.Allocator) void {\n");
        if (!needs_cleanup) {
            try self.ind();
            try self.write("        _ = self;\n");
            try self.ind();
            try self.write("        _ = want;\n");
            try self.ind();
            try self.write("        _ = alloc;\n");
        } else if (fallback) {
            try self.ind();
            try self.write("        _ = want;\n");
            try self.ind();
            try self.write("        self.deinit(alloc);\n");
        } else {
            for (s.members, 0..) |m, idx| {
                if (!self.memberNeedsCleanup(m)) continue;
                try self.ind();
                try self.print("        if (want & (1 << {d}) != 0) {{\n", .{idx});
                // A field not decoded yet may still hold its static default.
                if (memberHasBorrowedStringDefault(m)) {
                    try self.emitBorrowedDefaultFree(s, m, idx, "            ");
                } else if (m.annotations.is_external) {
                    try self.ind();
                    try self.print("            zidl_bindings.deinitExternal(&self.{s}, alloc);\n", .{m.name});
                } else if (m.annotations.is_optional) {
                    try self.ind();
                    try self.print("            zidl_bindings.deinitOwned(&self.{s}, alloc);\n", .{m.name});
                } else try self.emitFieldSeqDeinit(m.name, m.type_ref, m.dimensions, "            ");
                try self.ind();
                try self.write("        }\n");
            }
        }
        try self.ind();
        try self.write("    }\n");
    }

    /// Give each borrowed default one stable identity without introducing a
    /// hidden value field. Avoid collisions with user-declared field names.
    fn defaultLiteralName(self: *Generator, value: *const ir.Struct, index: usize) ![]u8 {
        var name = try std.fmt.allocPrint(self.alloc, "_zidl_default_{d}", .{index});
        errdefer self.alloc.free(name);
        while (true) {
            var collision = false;
            for (value.members) |m| if (std.mem.eql(u8, m.name, name)) {
                collision = true;
                break;
            };
            if (!collision) return name;
            const next = try std.fmt.allocPrint(self.alloc, "{s}_", .{name});
            self.alloc.free(name);
            name = next;
        }
    }

    /// Defaulted strings still own decoded/cloned data. Their deinitializer
    /// distinguishes that data from the named borrowed default literal.
    fn memberNeedsCleanup(self: *Generator, m: ir.StructMember) bool {
        // An external member's pointee is allocated: always freed.
        if (m.annotations.is_external) return true;
        if (self.usesGenericOwnership(m.type_ref, m.dimensions)) return true;
        if (typeRefNeedsSeqDeinit(m.type_ref)) return true;
        if (self.boundedSeqNeedsElementCleanup(m.type_ref)) return true;
        if (self.aggregateNeedsCleanup(m.type_ref)) return true;
        if (!typeRefHasUnboundedString(m.type_ref)) return false;
        return true;
    }

    /// True when `s` gets a generated `unknown_params: []zidl_cdr.RawParam` field
    /// and the matching retain/replay/free code: `@pl_retain_unknown` on a
    /// `@mutable` struct, with `--zig-pl-cdr` in effect.
    fn plRetainsUnknown(self: *const Generator, s: *const ir.Struct) bool {
        return self.opts.pl_cdr and
            s.annotations.extensibility == .mutable and
            s.annotations.pl_retain_unknown;
    }

    fn structNeedsCleanup(self: *Generator, s: *const ir.Struct) bool {
        return self.memoCleanup(s, structNeedsCleanupUncached);
    }

    /// `decide(self, decl)`, remembered unless the recursion guard cut it
    /// short.
    fn memoCleanup(self: *Generator, decl: anytype, comptime decide: fn (*Generator, @TypeOf(decl)) bool) bool {
        const key = @intFromPtr(decl);
        if (self.cleanup_memo.get(key)) |known| return known;
        const hits = self.cleanup_guard_hits;
        const result = decide(self, decl);
        if (self.cleanup_guard_hits == hits) self.cleanup_memo.put(self.alloc, key, result) catch {};
        return result;
    }

    fn structNeedsCleanupUncached(self: *Generator, s: *const ir.Struct) bool {
        if (self.plRetainsUnknown(s)) return true;
        if (s.base) |base| switch (base) {
            .struct_ => |bs| if (self.structNeedsCleanup(bs)) return true,
            else => {},
        };
        for (s.members) |m| {
            if (self.memberNeedsCleanup(m)) return true;
        }
        return false;
    }

    /// Union-case analog of `memberNeedsCleanup`.
    fn caseNeedsCleanup(self: *Generator, cas: ir.UnionCase) bool {
        if (cas.annotations.is_external) return true;
        if (self.usesGenericOwnership(cas.type_ref, cas.dimensions)) return true;
        if (typeRefNeedsSeqDeinit(cas.type_ref)) return true;
        if (self.boundedSeqNeedsElementCleanup(cas.type_ref)) return true;
        if (self.aggregateNeedsCleanup(cas.type_ref)) return true;
        if (!typeRefHasUnboundedString(cas.type_ref)) return false;
        if (typeRefIsDirectPlainString(cas.type_ref) and
            !self.opts.zig_generate_toml_config and
            caseHasNonEmptyStringDefault(cas))
        {
            return false;
        }
        return true;
    }

    /// True if a value of `tr` is a struct or union with generated
    /// `deinit()`/`clone()`, directly or through typedefs without array
    /// dimensions. Sequence elements and nested members of such a type
    /// delegate cleanup and deep copy to those functions. Plain string
    /// elements are not aggregates; the unbounded-sequence paths handle them.
    ///
    /// A type can refer to itself only through an unbounded sequence, which
    /// `memberNeedsCleanup`/`caseNeedsCleanup` classify before reaching here,
    /// so recursion normally terminates. The depth guard only protects the
    /// generator from malformed recursive IR.
    fn aggregateNeedsCleanup(self: *Generator, tr: ir.TypeRef) bool {
        if (self.cleanup_depth >= 64) {
            self.cleanup_guard_hits += 1;
            return false;
        }
        self.cleanup_depth += 1;
        defer self.cleanup_depth -= 1;
        return switch (tr) {
            .named => |td| switch (td) {
                .struct_ => |s| self.structNeedsCleanup(s),
                .union_ => |u| self.unionNeedsCleanup(u),
                .typedef => |t| t.dimensions.len == 0 and self.aggregateNeedsCleanup(t.type_ref),
                else => false,
            },
            else => false,
        };
    }

    /// True if `tr` is a bounded sequence (directly or through typedefs)
    /// whose elements need cleanup. Bounded storage is inline, so only its
    /// elements can own heap memory.
    fn boundedSeqNeedsElementCleanup(self: *Generator, tr: ir.TypeRef) bool {
        const seq = resolvedSequence(tr) orelse return false;
        return seq.bound != null and self.aggregateNeedsCleanup(seq.element.*);
    }

    /// Union analog of `structNeedsCleanup`: true if the union needs its own
    /// generated `deinit()`/`clone()` (see `emitUnionDeinitFn`/
    /// `emitUnionCloneFn`) -- and, via `unionNeedsSeqDeinit`/
    /// `unionHasUnboundedString`, whether a struct embedding this union as a
    /// field needs to call them.
    fn unionNeedsCleanup(self: *Generator, u: *const ir.Union) bool {
        return self.memoCleanup(u, unionNeedsCleanupUncached);
    }

    fn unionNeedsCleanupUncached(self: *Generator, u: *const ir.Union) bool {
        for (u.cases) |cas| {
            if (self.caseNeedsCleanup(cas)) return true;
        }
        return false;
    }

    /// Emit `pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void` for
    /// structs whose sequence fields may have been heap-allocated by
    /// `deserializeInto` (identified by `_release == true`), or whose unbounded
    /// string/wstring fields may have been (either via `deserializeInto`'s
    /// unconditional dupe, or — under `--zig-generate-toml-config` —
    /// `applyToml`'s). See `memberNeedsCleanup`.
    fn emitStructDeinitFn(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{ "clone", "deinit" }, "lifecycle method");
        try self.ind();
        try self.write("    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {\n");
        if (s.base) |base| switch (base) {
            .struct_ => |bs| if (self.structNeedsCleanup(bs)) {
                try self.ind();
                try self.write("        self._base.deinit(alloc);\n");
            },
            else => {},
        };
        for (s.members, 0..) |m, index| {
            if (!self.memberNeedsCleanup(m)) continue;
            if (memberHasBorrowedStringDefault(m)) {
                try self.emitBorrowedDefaultFree(s, m, index, "        ");
                continue;
            }
            if (m.annotations.is_external) {
                try self.ind();
                try self.print("        zidl_bindings.deinitExternal(&self.{s}, alloc);\n", .{m.name});
                continue;
            }
            if (m.annotations.is_optional) {
                // `x: ?T` — clean the payload through `.?`, guarded on presence.
                const fa = try std.fmt.allocPrint(self.alloc, "{s}.?", .{m.name});
                defer self.alloc.free(fa);
                try self.ind();
                try self.print("        if (self.{s} != null) {{\n", .{m.name});
                try self.emitFieldSeqDeinit(fa, m.type_ref, m.dimensions, "            ");
                try self.ind();
                try self.write("        }\n");
            } else {
                try self.emitFieldSeqDeinit(m.name, m.type_ref, m.dimensions, "        ");
            }
        }
        if (self.plRetainsUnknown(s)) {
            try self.ind();
            try self.write("        for (self.unknown_params) |_rp| alloc.free(_rp.bytes);\n");
            try self.ind();
            try self.write("        if (self.unknown_params.len != 0) alloc.free(self.unknown_params);\n");
            try self.ind();
            try self.write("        self.unknown_params = &.{};\n");
        }
        try self.ind();
        try self.write("    }\n");
    }

    /// Declares member `m` of `s`, whose `@default` is static
    /// (`memberHasBorrowedStringDefault`), to start as its named literal, the
    /// one `emitBorrowedDefaultFree` compares against.
    fn emitBorrowedDefaultField(self: *Generator, s: *const ir.Struct, m: ir.StructMember, index: usize) !void {
        const name = try self.defaultLiteralName(s, index);
        defer self.alloc.free(name);
        const mapped = try self.typeRefToZig(m.type_ref);
        defer self.alloc.free(mapped);
        try self.ind();
        try self.print("    {s}: {s}{s} = {s},\n", .{ m.name, if (m.annotations.is_optional) "?" else "", mapped, name });
    }

    /// Frees member `m` of `s`, whose `@default` is static, unless it still
    /// holds that default, and empties it.
    fn emitBorrowedDefaultFree(self: *Generator, s: *const ir.Struct, m: ir.StructMember, index: usize, indent: []const u8) !void {
        const name = try self.defaultLiteralName(s, index);
        defer self.alloc.free(name);
        try self.ind();
        if (m.annotations.is_optional) {
            try self.print("{s}if (self.{s}) |_text| {{ if (_text.len != 0 and _text.ptr != {s}.ptr) alloc.free(_text); }}\n", .{ indent, m.name, name });
            try self.ind();
            try self.print("{s}self.{s} = null;\n", .{ indent, m.name });
        } else {
            try self.print("{s}if (self.{s}.len != 0 and self.{s}.ptr != {s}.ptr) alloc.free(self.{s});\n", .{ indent, m.name, m.name, name, m.name });
            try self.ind();
            try self.print("{s}self.{s} = &.{{}};\n", .{ indent, m.name });
        }
    }

    /// Release an ordinary owned string and empty it for idempotent cleanup.
    /// Literal-default fields use their separate identity guard in struct deinit.
    fn emitPlainStringFreeStmt(self: *Generator, field_name: []const u8, indent: []const u8) !void {
        try self.ind();
        try self.print("{s}if (self.{s}.len != 0) alloc.free(self.{s});\n", .{ indent, field_name, field_name });
        try self.ind();
        try self.print("{s}self.{s} = \"\";\n", .{ indent, field_name });
    }

    /// Emit the cleanup snippet for a single struct field whose type is or
    /// contains an unbounded sequence, or an unbounded string.
    fn emitFieldSeqDeinit(self: *Generator, field_name: []const u8, tr: ir.TypeRef, dims: []const u64, indent: []const u8) !void {
        if (self.usesGenericOwnership(tr, dims)) {
            try self.ind();
            try self.print("{s}zidl_bindings.deinitOwned(&self.{s}, alloc);\n", .{ indent, field_name });
            return;
        }
        // A bounded sequence (direct or typedef'd) is an inline BoundedArray
        // with no methods of its own: release each element in place, then
        // empty it so a second deinit() is a no-op.
        if (resolvedSequence(tr)) |seq| if (seq.bound != null) {
            if (self.aggregateNeedsCleanup(seq.element.*)) {
                try self.ind();
                try self.print("{s}for (self.{s}.sliceMut()) |*_e| _e.deinit(alloc);\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}self.{s}.clearRetainingCapacity();\n", .{ indent, field_name });
            }
            return;
        };
        switch (tr) {
            .string => |bound| if (bound == null) {
                try self.emitPlainStringFreeStmt(field_name, indent);
            },
            .sequence => |seq| {
                // Anonymous extern struct field — inline the _release-guarded cleanup.
                try self.ind();
                try self.print("{s}if (self.{s}._release) {{\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}    if (self.{s}._buffer) |_buf| {{\n", .{ indent, field_name });
                if (self.aggregateNeedsCleanup(seq.element.*)) {
                    // An owned buffer also owns its elements' contents.
                    try self.ind();
                    try self.print("{s}        for (_buf[0..self.{s}._length]) |*_e| _e.deinit(alloc);\n", .{ indent, field_name });
                }
                if (isUnboundedString(seq.element.*)) {
                    try self.ind();
                    try self.print("{s}        for (_buf[0..self.{s}._length]) |_s| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}            const _sl = std.mem.span(_s);\n", .{indent});
                    try self.ind();
                    try self.print("{s}            alloc.free(_sl.ptr[0.._sl.len + 1]);\n", .{indent});
                    try self.ind();
                    try self.print("{s}        }}\n", .{indent});
                }
                try self.ind();
                try self.print("{s}        alloc.free(_buf[0..self.{s}._maximum]);\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}    }}\n", .{indent});
                try self.ind();
                try self.print("{s}    self.{s} = .{{}};\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}}}\n", .{indent});
            },
            .named => |td| switch (td) {
                .typedef => |t| if (typedefTargetsPlainString(t)) {
                    // A type alias for []const u8 has no .deinit() to delegate
                    // to — handle it exactly like a direct string field.
                    try self.emitPlainStringFreeStmt(field_name, indent);
                } else {
                    // Named sequence typedef — has its own generated .deinit().
                    try self.ind();
                    try self.print("{s}self.{s}.deinit(alloc);\n", .{ indent, field_name });
                },
                .struct_, .union_ => {
                    try self.ind();
                    try self.print("{s}self.{s}.deinit(alloc);\n", .{ indent, field_name });
                },
                else => {},
            },
            else => {},
        }
    }

    /// Emit `pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This()` for
    /// structs whose sequence fields need a deep copy.  Each field is cloned in
    /// declaration order; an errdefer is emitted after each clone so that partial
    /// failure frees whatever was already allocated.
    fn emitStructCloneFn(self: *Generator, s: *const ir.Struct) !void {
        try self.ind();
        try self.write("    pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {\n");
        try self.ind();
        try self.write("        var result = self;\n");
        if (s.base) |base| switch (base) {
            .struct_ => |bs| if (self.structNeedsCleanup(bs)) {
                // `var result = self;` above only shallow-copied _base — replace
                // it with a real deep clone so freeing one of self/result later
                // can't double-free the other's heap-owned base fields.
                try self.ind();
                try self.write("        result._base = try self._base.clone(alloc);\n");
                try self.ind();
                try self.write("        errdefer result._base.deinit(alloc);\n");
            },
            else => {},
        };
        for (s.members) |m| {
            if (!self.memberNeedsCleanup(m)) continue;
            if (m.annotations.is_external) {
                // A copy of the pointer: replace it with a copy of its value.
                try self.ind();
                try self.print("        result.{s} = try zidl_bindings.cloneExternal(self.{s}, alloc);\n", .{ m.name, m.name });
                try self.ind();
                try self.print("        errdefer zidl_bindings.deinitExternal(&result.{s}, alloc);\n", .{m.name});
                continue;
            }
            if (m.annotations.is_optional) {
                // `var result = self;` shallow-copied `result.<name>`; drop it
                // and deep-copy the payload through `.?` only when present.
                const fa = try std.fmt.allocPrint(self.alloc, "{s}.?", .{m.name});
                defer self.alloc.free(fa);
                try self.ind();
                try self.print("        result.{s} = null;\n", .{m.name});
                try self.ind();
                try self.print("        if (self.{s} != null) {{\n", .{m.name});
                try self.ind();
                const initial = try self.defaultForArrayRef(m.type_ref, m.dimensions);
                defer self.alloc.free(initial);
                try self.print("            result.{s} = {s};\n", .{ m.name, initial });
                try self.emitFieldSeqCloneStmt(fa, m.type_ref, m.dimensions, "            ");
                try self.ind();
                try self.write("        }\n");
                try self.ind();
                try self.write("        errdefer {\n");
                try self.ind();
                try self.print("            if (result.{s} != null) {{\n", .{m.name});
                try self.emitFieldSeqCloneErrdeferBody(fa, m.type_ref, m.dimensions, "            ");
                try self.ind();
                try self.write("            }\n");
                try self.ind();
                try self.write("        }\n");
            } else {
                try self.emitFieldSeqCloneStmt(m.name, m.type_ref, m.dimensions, "        ");
                try self.emitFieldSeqCloneErrdefer(m.name, m.type_ref, m.dimensions, "        ");
            }
        }
        if (self.plRetainsUnknown(s)) {
            try self.ind();
            try self.write("        result.unknown_params = &.{};\n");
            try self.ind();
            try self.write("        if (self.unknown_params.len != 0) {\n");
            try self.ind();
            try self.write("            const _up = try alloc.alloc(zidl_cdr.RawParam, self.unknown_params.len);\n");
            try self.ind();
            try self.write("            errdefer alloc.free(_up);\n");
            try self.ind();
            try self.write("            var _n: usize = 0;\n");
            try self.ind();
            try self.write("            errdefer for (_up[0.._n]) |_rp| alloc.free(_rp.bytes);\n");
            try self.ind();
            try self.write("            while (_n < self.unknown_params.len) : (_n += 1) {\n");
            try self.ind();
            try self.write("                _up[_n] = .{ .pid = self.unknown_params[_n].pid, .bytes = try alloc.dupe(u8, self.unknown_params[_n].bytes) };\n");
            try self.ind();
            try self.write("            }\n");
            try self.ind();
            try self.write("            result.unknown_params = _up;\n");
            try self.ind();
            try self.write("        }\n");
        }
        try self.ind();
        try self.write("        return result;\n");
        try self.ind();
        try self.write("    }\n");
    }

    /// Emit the copy snippet for a single struct field (the `result.field = ...` part).
    fn emitFieldSeqCloneStmt(self: *Generator, field_name: []const u8, tr: ir.TypeRef, dims: []const u64, indent: []const u8) !void {
        if (self.usesGenericOwnership(tr, dims)) {
            try self.ind();
            try self.print("{s}result.{s} = try zidl_bindings.cloneOwned(self.{s}, alloc);\n", .{ indent, field_name, field_name });
            return;
        }
        // Bounded sequence (direct or typedef'd): `var result = self;` copied
        // the inline elements shallowly. Rebuild the array from deep element
        // clones; a failure part-way releases the clones made so far.
        if (resolvedSequence(tr)) |seq| if (seq.bound != null) {
            if (self.aggregateNeedsCleanup(seq.element.*)) {
                try self.ind();
                try self.print("{s}result.{s} = .{{}};\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}{{\n", .{indent});
                try self.ind();
                try self.print("{s}    errdefer for (result.{s}.sliceMut()) |*_e| _e.deinit(alloc);\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}    for (self.{s}.slice()) |_src| result.{s}.appendAssumeCapacity(try _src.clone(alloc));\n", .{ indent, field_name, field_name });
                try self.ind();
                try self.print("{s}}}\n", .{indent});
            }
            return;
        };
        switch (tr) {
            // `var result = self;` above already shallow-copied the pointer —
            // this replaces it with an independent copy so freeing one of
            // self/result later can't double-free the other's buffer.
            .string => |bound| if (bound == null) {
                try self.ind();
                try self.print(
                    "{s}result.{s} = if (self.{s}.len != 0) try alloc.dupe(u8, self.{s}) else self.{s};\n",
                    .{ indent, field_name, field_name, field_name, field_name },
                );
            },
            .sequence => |seq| {
                const buf_elem = try self.seqBufElemZig(seq.element.*);
                defer self.alloc.free(buf_elem);
                // Reset before the clone attempt so the errdefer is a no-op if
                // _length == 0 (avoids freeing the original's buffer via the
                // shallow-copied _release flag).
                try self.ind();
                try self.print("{s}result.{s} = .{{}};\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}if (self.{s}._length > 0) {{\n", .{ indent, field_name });
                if (isUnboundedString(seq.element.*)) {
                    try self.ind();
                    try self.print("{s}    const _buf = try alloc.alloc({s}, self.{s}._length);\n", .{ indent, buf_elem, field_name });
                    try self.ind();
                    try self.print("{s}    var _n: u32 = 0;\n", .{indent});
                    try self.ind();
                    try self.print("{s}    errdefer {{\n", .{indent});
                    try self.ind();
                    try self.print("{s}        for (_buf[0.._n]) |_s| {{\n", .{indent});
                    try self.ind();
                    try self.print("{s}            const _sl = std.mem.span(_s);\n", .{indent});
                    try self.ind();
                    try self.print("{s}            alloc.free(_sl.ptr[0.._sl.len + 1]);\n", .{indent});
                    try self.ind();
                    try self.print("{s}        }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}        alloc.free(_buf);\n", .{indent});
                    try self.ind();
                    try self.print("{s}    }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    if (self.{s}._buffer) |_sb| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}        for (_sb[0..self.{s}._length]) |_src| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}            _buf[_n] = (try alloc.dupeSentinel(u8, std.mem.span(_src), 0)).ptr;\n", .{indent});
                    try self.ind();
                    try self.print("{s}            _n += 1;\n", .{indent});
                    try self.ind();
                    try self.print("{s}        }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    result.{s} = .{{ ._buffer = _buf.ptr, ._length = self.{s}._length, ._maximum = self.{s}._length, ._release = true }};\n", .{ indent, field_name, field_name, field_name });
                } else if (self.aggregateNeedsCleanup(seq.element.*)) {
                    // Heap-owning elements: clone each one, releasing the
                    // clones made so far if a later one fails.
                    try self.ind();
                    try self.print("{s}    const _buf = try alloc.alloc({s}, self.{s}._length);\n", .{ indent, buf_elem, field_name });
                    try self.ind();
                    try self.print("{s}    var _n: u32 = 0;\n", .{indent});
                    try self.ind();
                    try self.print("{s}    errdefer {{\n", .{indent});
                    try self.ind();
                    try self.print("{s}        for (_buf[0.._n]) |*_e| _e.deinit(alloc);\n", .{indent});
                    try self.ind();
                    try self.print("{s}        alloc.free(_buf);\n", .{indent});
                    try self.ind();
                    try self.print("{s}    }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    if (self.{s}._buffer) |_sb| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}        for (_sb[0..self.{s}._length]) |_src| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}            _buf[_n] = try _src.clone(alloc);\n", .{indent});
                    try self.ind();
                    try self.print("{s}            _n += 1;\n", .{indent});
                    try self.ind();
                    try self.print("{s}        }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}    result.{s} = .{{ ._buffer = _buf.ptr, ._length = self.{s}._length, ._maximum = self.{s}._length, ._release = true }};\n", .{ indent, field_name, field_name, field_name });
                } else {
                    try self.ind();
                    try self.print("{s}    const _buf = try alloc.alloc({s}, self.{s}._length);\n", .{ indent, buf_elem, field_name });
                    try self.ind();
                    try self.print("{s}    if (self.{s}._buffer) |_sb| @memcpy(_buf, _sb[0..self.{s}._length]);\n", .{ indent, field_name, field_name });
                    try self.ind();
                    try self.print("{s}    result.{s} = .{{ ._buffer = _buf.ptr, ._length = self.{s}._length, ._maximum = self.{s}._length, ._release = true }};\n", .{ indent, field_name, field_name, field_name });
                }
                try self.ind();
                try self.print("{s}}}\n", .{indent});
            },
            .named => |td| switch (td) {
                .typedef => |t| if (typedefTargetsPlainString(t)) {
                    try self.ind();
                    try self.print(
                        "{s}result.{s} = if (self.{s}.len != 0) try alloc.dupe(u8, self.{s}) else self.{s};\n",
                        .{ indent, field_name, field_name, field_name, field_name },
                    );
                } else {
                    try self.ind();
                    try self.print("{s}result.{s} = try self.{s}.clone(alloc);\n", .{ indent, field_name, field_name });
                },
                .struct_, .union_ => {
                    try self.ind();
                    try self.print("{s}result.{s} = try self.{s}.clone(alloc);\n", .{ indent, field_name, field_name });
                },
                else => {},
            },
            else => {},
        }
    }

    /// Emit the errdefer cleanup snippet for a field already cloned by
    /// `emitFieldSeqCloneStmt`.  Must be emitted immediately after the clone
    /// statement so that failures in subsequent fields trigger this cleanup.
    fn emitFieldSeqCloneErrdefer(self: *Generator, field_name: []const u8, tr: ir.TypeRef, dims: []const u64, indent: []const u8) !void {
        if (self.usesGenericOwnership(tr, dims)) {
            try self.ind();
            try self.print("{s}errdefer zidl_bindings.deinitOwned(&result.{s}, alloc);\n", .{ indent, field_name });
            return;
        }
        // Simple single-statement forms stay `errdefer <stmt>;`; the sequence
        // form needs a block. `emitFieldSeqCloneErrdeferBody` writes the body
        // targeting `result.<field_name>` — here always at function scope.
        if (resolvedSequence(tr)) |seq| if (seq.bound != null) {
            if (self.aggregateNeedsCleanup(seq.element.*)) {
                try self.ind();
                try self.print("{s}errdefer {{\n", .{indent});
                try self.emitFieldSeqCloneErrdeferBody(field_name, tr, dims, indent);
                try self.ind();
                try self.print("{s}}}\n", .{indent});
            }
            return;
        };
        switch (tr) {
            .string => |bound| if (bound == null) {
                try self.ind();
                try self.print("{s}errdefer ", .{indent});
                try self.emitFieldSeqCloneErrdeferBody(field_name, tr, dims, "");
            },
            .named => |td| switch (td) {
                .typedef, .struct_, .union_ => {
                    try self.ind();
                    try self.print("{s}errdefer ", .{indent});
                    try self.emitFieldSeqCloneErrdeferBody(field_name, tr, dims, "");
                },
                else => {},
            },
            .sequence => {
                try self.ind();
                try self.print("{s}errdefer {{\n", .{indent});
                try self.emitFieldSeqCloneErrdeferBody(field_name, tr, dims, indent);
                try self.ind();
                try self.print("{s}}}\n", .{indent});
            },
            else => {},
        }
    }

    /// The cleanup statements only (no `errdefer` keyword), operating on
    /// `result.<field_name>`. Callers wrap in `errdefer { ... }` (function
    /// scope) or `errdefer { if (result.<name> != null) { ... } }` for an
    /// `@optional` member whose `field_name` is `<name>.?`.
    fn emitFieldSeqCloneErrdeferBody(self: *Generator, field_name: []const u8, tr: ir.TypeRef, dims: []const u64, indent: []const u8) !void {
        if (self.usesGenericOwnership(tr, dims)) {
            if (indent.len != 0) try self.ind();
            try self.print("{s}zidl_bindings.deinitOwned(&result.{s}, alloc);\n", .{ indent, field_name });
            return;
        }
        // The single-statement forms are emitted inline after `errdefer ` when
        // `indent` is empty (function-scope caller), and on their own indented
        // line when it isn't (the `@optional` wrapper caller). The multi-line
        // `.sequence` form always indents, as does the bounded form below.
        if (resolvedSequence(tr)) |seq| if (seq.bound != null) {
            if (self.aggregateNeedsCleanup(seq.element.*)) {
                try self.ind();
                try self.print("{s}    for (result.{s}.sliceMut()) |*_e| _e.deinit(alloc);\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}    result.{s}.clearRetainingCapacity();\n", .{ indent, field_name });
            }
            return;
        };
        if (indent.len != 0 and tr != .sequence) try self.ind();
        switch (tr) {
            .string => |bound| if (bound == null) {
                try self.print("{s}if (result.{s}.len != 0) alloc.free(result.{s});\n", .{ indent, field_name, field_name });
            },
            .sequence => |seq| {
                try self.ind();
                try self.print("{s}    if (result.{s}._release) {{\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}        if (result.{s}._buffer) |_b| {{\n", .{ indent, field_name });
                if (self.aggregateNeedsCleanup(seq.element.*)) {
                    try self.ind();
                    try self.print("{s}            for (_b[0..result.{s}._length]) |*_e| _e.deinit(alloc);\n", .{ indent, field_name });
                }
                if (isUnboundedString(seq.element.*)) {
                    try self.ind();
                    try self.print("{s}            for (_b[0..result.{s}._length]) |_s| {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}                const _sl = std.mem.span(_s);\n", .{indent});
                    try self.ind();
                    try self.print("{s}                alloc.free(_sl.ptr[0.._sl.len + 1]);\n", .{indent});
                    try self.ind();
                    try self.print("{s}            }}\n", .{indent});
                }
                try self.ind();
                try self.print("{s}            alloc.free(_b[0..result.{s}._maximum]);\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}        }}\n", .{indent});
                try self.ind();
                try self.print("{s}        result.{s} = .{{}};\n", .{ indent, field_name });
                try self.ind();
                try self.print("{s}    }}\n", .{indent});
            },
            .named => |td| switch (td) {
                .typedef => |t| if (typedefTargetsPlainString(t)) {
                    try self.print("{s}if (result.{s}.len != 0) alloc.free(result.{s});\n", .{ indent, field_name, field_name });
                } else {
                    try self.print("{s}result.{s}.deinit(alloc);\n", .{ indent, field_name });
                },
                .struct_, .union_ => {
                    try self.print("{s}result.{s}.deinit(alloc);\n", .{ indent, field_name });
                },
                else => {},
            },
            else => {},
        }
    }

    // ── TOML config application (--zig-generate-toml-config) ─────────────────

    /// Emit `pub fn applyToml(self: *@This(), alloc: std.mem.Allocator, table: anytype) !void`.
    /// See the `zig_generate_toml_config` doc comment in `interface.zig` for the
    /// full contract `table` must satisfy and the supported field-type subset.
    ///
    /// Two things that aren't obvious from `emitTypeRefApplyToml` alone:
    ///   - Zig errors on both an unused parameter AND a "pointless" discard of
    ///     one that's genuinely used afterward — so `self`/`alloc`/`table` are
    ///     each discarded *only* when nothing else in the body will reference
    ///     them (no members at all, or — for `alloc` specifically — no member
    ///     needing it, e.g. an all-integer struct).
    ///   - if ANY member is unsupported, the whole body becomes a single
    ///     `@compileError` and nothing else. `@compileError` makes everything
    ///     textually after it in the same block "unreachable code" — itself a
    ///     hard error — so per-field statements can't be interspersed with it;
    ///     `memberApplyTomlSupported` below must keep recognizing exactly the
    ///     same cases `emitTypeRefApplyToml`'s dispatch handles.
    ///   - a `struct Derived : Base` field always delegates to
    ///     `self._base.applyToml(alloc, table)` first, passing the *same*
    ///     table rather than a nested sub-table — inheritance is an IS-A
    ///     relationship, so Base's fields are expected as peers of Derived's
    ///     own in one flat table, not nested under a `[base]`-style key
    ///     (unlike a genuine HAS-A struct-typed field, which does get its own
    ///     sub-table). This call is unconditional whenever a base exists,
    ///     regardless of whether the base happens to need heap cleanup — even
    ///     an all-scalar base still needs its own fields populated from TOML.
    ///     Base support-checking isn't duplicated here: an unsupported field
    ///     in the base already fails to compile when the base's own
    ///     `applyToml` is generated, independently of this struct.
    fn emitStructApplyTomlFn(self: *Generator, s: *const ir.Struct) !void {
        try self.checkNames(s, &.{"applyToml"}, "TOML method");
        try self.ind();
        try self.write("    pub fn applyToml(self: *@This(), alloc: std.mem.Allocator, table: anytype) !void {\n");

        var unsupported: ?*const ir.StructMember = null;
        for (s.members) |*m| {
            if (!memberApplyTomlSupported(m)) {
                unsupported = m;
                break;
            }
        }

        const has_base_call = if (s.base) |base| base == .struct_ else false;

        // self/table are used by every per-member statement (assignment target,
        // accessor receiver respectively) and by the base delegate call below —
        // nothing to discard for either one unless the body ends up truly empty
        // (no members, no base, or the single-compileError path, none of which
        // reference them).
        if (unsupported != null or (s.members.len == 0 and !has_base_call)) {
            try self.ind();
            try self.write("        _ = self;\n");
            try self.ind();
            try self.write("        _ = alloc;\n");
            try self.ind();
            try self.write("        _ = table;\n");
        } else {
            var needs_alloc = has_base_call; // the base delegate call always passes alloc through
            if (!needs_alloc) {
                for (s.members) |*m| {
                    if (memberApplyTomlNeedsAlloc(m)) {
                        needs_alloc = true;
                        break;
                    }
                }
            }
            if (!needs_alloc) {
                try self.ind();
                try self.write("        _ = alloc;\n");
            }
        }

        if (unsupported) |m| {
            try self.ind();
            try self.print(
                "        @compileError(\"--zig-generate-toml-config does not support this field type ('{s}.{s}')\");\n",
                .{ s.name, m.name },
            );
        } else {
            if (has_base_call) {
                try self.ind();
                try self.write("        try self._base.applyToml(alloc, table);\n");
            }
            for (s.members, 0..) |m, index| {
                const default_name: ?[]u8 = if (memberHasBorrowedStringDefault(m)) try self.defaultLiteralName(s, index) else null;
                defer if (default_name) |n| self.alloc.free(n);
                try self.emitTypeRefApplyToml(s.name, m.name, m.type_ref, default_name, "        ");
            }
        }
        try self.ind();
        try self.write("    }\n");
    }

    /// Strict authoring metadata is separate from legacy mutating applyToml.
    fn emitStructStrictToml(self: *Generator, s: *const ir.Struct) !void {
        try self.ind();
        try self.write("    pub const toml_fields: []const []const u8 = &.{");
        for (s.members) |m| try self.print("\"{s}\",", .{m.name});
        try self.write("};\n");
        try self.ind();
        try self.write("    pub fn tomlSpec(comptime field: []const u8) zidl_bindings.authoring.Spec {\n");
        if (s.members.len == 0) {
            try self.ind();
            try self.write("        _ = field;\n");
        }

        for (s.members) |m| {
            try self.ind();
            try self.print("        if (comptime std.mem.eql(u8, field, \"{s}\")) return ", .{m.name});
            try self.emitStrictTomlSpec(m.type_ref, m.dimensions);
            try self.write(";\n");
        }
        try self.ind();
        try self.write("        @compileError(\"unknown generated authoring field\");\n    }\n");
        try self.ind();
        try self.write("    pub fn decodeToml(alloc: std.mem.Allocator, table: anytype, options: zidl_bindings.authoring.Options, diagnostic: *zidl_bindings.authoring.Diagnostic) !zidl_bindings.authoring.Decoded(@This()) {\n        return zidl_bindings.authoring.decode(@This(), alloc, table, options, diagnostic);\n    }\n");
        try self.ind();
        try self.write("    pub fn decodeTomlFrom(alloc: std.mem.Allocator, base: @This(), table: anytype, options: zidl_bindings.authoring.Options, diagnostic: *zidl_bindings.authoring.Diagnostic) !zidl_bindings.authoring.Decoded(@This()) {\n        return zidl_bindings.authoring.decodeFrom(@This(), alloc, base, table, options, diagnostic);\n    }\n");
    }
    fn emitStrictTomlSpec(self: *Generator, tr_in: ir.TypeRef, dimensions: []const u64) anyerror!void {
        if (dimensions.len != 0) {
            try self.print(".{{ .kind = .array, .bound = {d}, .element = &", .{dimensions[0]});
            try self.emitStrictTomlSpec(tr_in, dimensions[1..]);
            return self.write(" }");
        }
        const tr = resolveTomlTypeRef(tr_in);
        switch (tr) {
            .string => |bound| {
                try self.write(".{ .kind = .string");
                if (bound) |n| try self.print(", .bound = {d}", .{n});
                try self.write(" }");
            },
            .sequence => |seq| {
                try self.write(".{ .kind = .sequence");
                if (seq.bound) |n| try self.print(", .bound = {d}", .{n});
                try self.write(", .element = &");
                try self.emitStrictTomlSpec(seq.element.*, &.{});
                try self.write(" }");
            },
            .base => |b| try self.write(switch (b) {
                .any, .object, .value_base => ".{ .kind = .unsupported }",
                else => ".{ .kind = .scalar }",
            }),
            .named => |decl| switch (decl) {
                .struct_ => try self.write(".{ .kind = .record }"),
                .enum_ => |e| {
                    try self.write(".{ .kind = .enumeration, .enumerators = &.{");
                    for (e.enumerators) |v| try self.print(".{{ .name = \"{s}\", .value = {d} }},", .{ v.name, v.value });
                    try self.write("} }");
                },
                .typedef => |t| try self.emitStrictTomlSpec(t.type_ref, t.dimensions),
                else => try self.write(".{ .kind = .unsupported }"),
            },
            else => try self.write(".{ .kind = .unsupported }"),
        }
    }

    /// True if this member's generated statement references `alloc` (a string
    /// dupe, a recursive `applyToml(alloc, ...)` call, or building a sequence).
    /// Must stay in sync with `emitTypeRefApplyToml` the same way
    /// `memberApplyTomlSupported` does.
    fn memberApplyTomlNeedsAlloc(m: *const ir.StructMember) bool {
        return switch (resolveTomlTypeRef(m.type_ref)) {
            .base => false,
            .string => true,
            .named => |td| switch (td) {
                .struct_ => true,
                else => false, // enum_: fromString needs no alloc
            },
            .sequence => true,
            else => false,
        };
    }

    /// Resolve through any typedef chain to the underlying representation
    /// (e.g. a `StringSeq` typedef field resolves to its `sequence<string>`).
    /// Shared by `memberApplyTomlSupported` and `emitTypeRefApplyToml` so the
    /// two can't independently drift on what a typedef chain resolves to.
    ///
    /// Stops (without unwrapping further) at a typedef that itself declares
    /// array dimensions (`typedef long V3[3];`) — the dimensions live on the
    /// typedef, not on a member referencing it, so a member of type `V3` would
    /// otherwise resolve straight through to `long` and be accepted as a plain
    /// scalar, silently mis-generating an assignment to what's actually a `[3]i32`
    /// array field. Leaving the result as `.named => .typedef` here means it
    /// falls into the ordinary `else => unsupported` arm both callers already
    /// have, the same as any other unsupported construct.
    fn resolveTomlTypeRef(tr_in: ir.TypeRef) ir.TypeRef {
        var tr = tr_in;
        while (tr == .named and tr.named == .typedef and tr.named.typedef.dimensions.len == 0) {
            tr = tr.named.typedef.type_ref;
        }
        return tr;
    }

    /// Must recognize exactly the field-type subset `emitTypeRefApplyToml`
    /// handles (see the note on `emitStructApplyTomlFn` for why this can't
    /// just be discovered by attempting to emit and catching a failure).
    fn memberApplyTomlSupported(m: *const ir.StructMember) bool {
        if (m.dimensions.len > 0) return false;
        return switch (resolveTomlTypeRef(m.type_ref)) {
            .base => |b| switch (b) {
                .any, .object, .value_base => false,
                else => true,
            },
            .string => |bound| bound == null,
            .named => |td| switch (td) {
                .struct_, .enum_ => true,
                else => false,
            },
            .sequence => |seq| seq.bound == null and isUnboundedString(seq.element.*),
            else => false,
        };
    }

    /// Emit the override statement(s) for a single field. Resolves through any
    /// typedef chain first (e.g. a `StringSeq` typedef field dispatches as its
    /// underlying `sequence<string>`), then dispatches on the resolved type.
    /// Only called once every member of the enclosing struct has already been
    /// confirmed supported by `memberApplyTomlSupported` — the `@compileError`
    /// branches below are an unreachable-in-practice safety net, not the
    /// primary way unsupported fields are handled.
    fn emitTypeRefApplyToml(
        self: *Generator,
        struct_name: []const u8,
        field_name: []const u8,
        tr_in: ir.TypeRef,
        /// The literal a static string `@default` starts as
        /// (`memberHasBorrowedStringDefault`), never freed.
        default_name: ?[]const u8,
        indent: []const u8,
    ) anyerror!void {
        const tr = resolveTomlTypeRef(tr_in);

        switch (tr) {
            .base => |b| switch (b) {
                .boolean => {
                    try self.ind();
                    try self.print("{s}if (try table.getBool(\"{s}\")) |_v| self.{s} = _v;\n", .{ indent, field_name, field_name });
                },
                .float, .double, .long_double => {
                    try self.ind();
                    try self.print("{s}if (try table.getFloat(\"{s}\")) |_v| self.{s} = @floatCast(_v);\n", .{ indent, field_name, field_name });
                },
                .any, .object, .value_base => {
                    try self.emitApplyTomlUnsupported(struct_name, field_name, indent);
                },
                else => {
                    try self.ind();
                    try self.print(
                        "{s}if (try table.getInt(\"{s}\")) |_v| self.{s} = std.math.cast({s}, _v) orelse return error.InvalidValue;\n",
                        .{ indent, field_name, field_name, baseToZigType(b) },
                    );
                },
            },
            .string => |bound| {
                if (bound != null) {
                    try self.emitApplyTomlUnsupported(struct_name, field_name, indent);
                } else {
                    // Dupe into a fresh buffer FIRST, from the still-valid
                    // current value — critically, BEFORE freeing anything,
                    // since the TOML-key-absent fallback (`orelse self.field`)
                    // reads from that same current value; freeing it first
                    // would make this a use-after-free read. Only once the new
                    // dupe has succeeded do we free the old buffer and assign.
                    try self.ind();
                    try self.print(
                        "{s}const _new_{s} = try alloc.dupe(u8, (try table.getString(\"{s}\")) orelse self.{s});\n",
                        .{ indent, field_name, field_name, field_name },
                    );
                    // Free the OLD value now: anything but empty or the
                    // static default it starts as is owned.
                    try self.ind();
                    if (default_name) |dn| {
                        try self.print(
                            "{s}if (self.{s}.len != 0 and self.{s}.ptr != {s}.ptr) alloc.free(self.{s});\n",
                            .{ indent, field_name, field_name, dn, field_name },
                        );
                    } else {
                        try self.print(
                            "{s}if (self.{s}.len != 0) alloc.free(self.{s});\n",
                            .{ indent, field_name, field_name },
                        );
                    }
                    try self.ind();
                    try self.print("{s}self.{s} = _new_{s};\n", .{ indent, field_name, field_name });
                    // If a LATER field's statement fails, release this dupe
                    // (already committed to self, which escapes even on error,
                    // unlike clone's local `result`) so a failed applyToml
                    // leaves no field half-applied.
                    try self.ind();
                    try self.print("{s}errdefer {{\n", .{indent});
                    try self.ind();
                    try self.print("{s}    if (self.{s}.len != 0) {{\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}        alloc.free(self.{s});\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}        self.{s} = \"\";\n", .{ indent, field_name });
                    try self.ind();
                    try self.print("{s}    }}\n", .{indent});
                    try self.ind();
                    try self.print("{s}}}\n", .{indent});
                }
            },
            .named => |td| switch (td) {
                .struct_ => {
                    // Unconditional, not `if (try table.getTable(...)) |_t| ...`:
                    // a nested struct must always run its own applyToml, even
                    // against a fresh, empty `@TypeOf(table){}` when this key
                    // is absent — otherwise, for a wholly empty root table,
                    // NO nested struct's fields (e.g. a deeply-nested unbounded
                    // string default) would ever get the unconditional-dupe
                    // pass at all, breaking the invariant deinit/clone rely on
                    // for anything more than one level deep.
                    try self.ind();
                    try self.print(
                        "{s}try self.{s}.applyToml(alloc, (try table.getTable(\"{s}\")) orelse @TypeOf(table){{}});\n",
                        .{ indent, field_name, field_name },
                    );
                },
                .enum_ => {
                    // Use the same qualified-name mapping as ordinary field-type
                    // references (qualNameToZig) rather than the bare enum name +
                    // type_prefix: an enum from another module (e.g. DDS::Foo) needs
                    // its module qualifier, since _fromString lives alongside the
                    // enum itself, not in the struct's own enclosing module.
                    const qual = try self.qualNameToZig(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qual);
                    try self.ind();
                    try self.print(
                        "{s}if (try table.getString(\"{s}\")) |_v| self.{s} = {s}_fromString(_v) orelse return error.InvalidValue;\n",
                        .{ indent, field_name, field_name, qual },
                    );
                },
                else => try self.emitApplyTomlUnsupported(struct_name, field_name, indent),
            },
            .sequence => |seq| {
                if (seq.bound == null and isUnboundedString(seq.element.*)) {
                    try self.emitStringSeqApplyToml(field_name, indent);
                } else {
                    try self.emitApplyTomlUnsupported(struct_name, field_name, indent);
                }
            },
            else => try self.emitApplyTomlUnsupported(struct_name, field_name, indent),
        }
    }

    fn emitApplyTomlUnsupported(self: *Generator, struct_name: []const u8, field_name: []const u8, indent: []const u8) !void {
        try self.ind();
        try self.print(
            "{s}@compileError(\"--zig-generate-toml-config does not support this field type ('{s}.{s}')\");\n",
            .{ indent, struct_name, field_name },
        );
    }

    /// Build a `{ ._buffer, ._length, ._maximum, ._release = true }` sequence value
    /// from a TOML string array — the same C-PSM sequence shape `clone`/`deinit`
    /// already use, so the anonymous struct literal coerces to whatever concrete
    /// named type (e.g. a `StringSeq` typedef) the field actually declares.
    fn emitStringSeqApplyToml(self: *Generator, field_name: []const u8, indent: []const u8) !void {
        try self.ind();
        try self.print("{s}if (try table.getStringArray(\"{s}\")) |_arr| {{\n", .{ indent, field_name });
        // Free any buffer this field already owns before replacing it — inlined
        // (matching emitFieldSeqDeinit's own sequence case) rather than
        // delegating to a `.deinit()` call, since this field's declared type
        // might be an anonymous inline sequence (no methods at all), not
        // necessarily a named typedef like `StringSeq` that has one.
        try self.ind();
        try self.print("{s}    if (self.{s}._release) {{\n", .{ indent, field_name });
        try self.ind();
        try self.print("{s}        if (self.{s}._buffer) |_ob| {{\n", .{ indent, field_name });
        try self.ind();
        try self.print("{s}            for (_ob[0..self.{s}._length]) |_os| {{\n", .{ indent, field_name });
        try self.ind();
        try self.print("{s}                const _osl = std.mem.span(_os);\n", .{indent});
        try self.ind();
        try self.print("{s}                alloc.free(_osl.ptr[0.._osl.len + 1]);\n", .{indent});
        try self.ind();
        try self.print("{s}            }}\n", .{indent});
        try self.ind();
        try self.print("{s}            alloc.free(_ob[0..self.{s}._maximum]);\n", .{ indent, field_name });
        try self.ind();
        try self.print("{s}        }}\n", .{indent});
        try self.ind();
        try self.print("{s}    }}\n", .{indent});
        // Reset immediately after freeing, before attempting the replacement —
        // if the allocation/dupe below fails, self.field must not be left
        // pointing at memory that was just freed above (a dangling _release =
        // true field, causing a use-after-free/double-free on a later deinit
        // or retry).
        try self.ind();
        try self.print("{s}    self.{s} = .{{}};\n", .{ indent, field_name });
        try self.ind();
        try self.print("{s}    const _buf = try alloc.alloc([*:0]const u8, _arr.len);\n", .{indent});
        try self.ind();
        try self.print("{s}    var _n: usize = 0;\n", .{indent});
        try self.ind();
        try self.print("{s}    errdefer {{\n", .{indent});
        try self.ind();
        try self.print("{s}        for (_buf[0.._n]) |_s| {{\n", .{indent});
        try self.ind();
        try self.print("{s}            const _sl = std.mem.span(_s);\n", .{indent});
        try self.ind();
        try self.print("{s}            alloc.free(_sl.ptr[0.._sl.len + 1]);\n", .{indent});
        try self.ind();
        try self.print("{s}        }}\n", .{indent});
        try self.ind();
        try self.print("{s}        alloc.free(_buf);\n", .{indent});
        try self.ind();
        try self.print("{s}    }}\n", .{indent});
        try self.ind();
        try self.print("{s}    for (_arr) |_s| {{\n", .{indent});
        try self.ind();
        try self.print("{s}        _buf[_n] = (try alloc.dupeSentinel(u8, _s, 0)).ptr;\n", .{indent});
        try self.ind();
        try self.print("{s}        _n += 1;\n", .{indent});
        try self.ind();
        try self.print("{s}    }}\n", .{indent});
        try self.ind();
        try self.print(
            "{s}    self.{s} = .{{ ._buffer = _buf.ptr, ._length = @intCast(_arr.len), ._maximum = @intCast(_arr.len), ._release = true }};\n",
            .{ indent, field_name },
        );
        try self.ind();
        try self.print("{s}}}\n", .{indent});
    }

    // ── TypeObject / TypeIdentifier constant emission ─────────────────────────

    /// Emit `type_information` and `type_objects`, then (unless the struct is
    /// recursive) `type_object`, `equivalence_hash` and `type_identifier`,
    /// in the struct's `_xtypes` namespace. IDL strips an identifier's leading
    /// underscore (IDL 4.2 §7.2.3), so no member can take its name. The bytes
    /// are computed at code-gen time.
    /// Nothing is emitted for a struct XTypes 1.3 cannot describe; the CLI
    /// warns about those (`xtypes.Registry.diagnostic`).
    fn emitStructTypeObjectConsts(self: *Generator, s: *const ir.Struct) !void {
        if (self.xtypes == null) self.xtypes = xtypes_mod.Registry.init(self.alloc);
        const td: ir.TypeDecl = .{ .struct_ = @constCast(s) };
        const md = self.xtypes.?.metadata(td) catch |err| switch (err) {
            error.Undescribable => return,
            else => |e| return e,
        };
        defer md.deinit(self.alloc);
        // A recursive type's identifier is its component's, not a hash of
        // its own object; type_information and type_objects describe it.
        const recursive = (try self.xtypes.?.get(.minimal, td)).ident == .scc;
        try self.write("\n");
        try self.ind();
        try self.write("    /// XTypes 1.3 type description, XCDR2 little-endian.\n");
        try self.ind();
        try self.write("    pub const _xtypes = struct {\n");

        // type_information — XCDR2 LE TypeInformation, the PID_TYPE_INFORMATION value
        try self.ind();
        try self.write("        pub const type_information: []const u8 = &[_]u8{");
        try emitByteSlice(self, md.type_information);
        try self.write(" };\n");

        // type_objects — XCDR2 LE TypeIdentifierTypeObjectPairSeq for the type and its dependencies
        try self.ind();
        try self.write("        pub const type_objects: []const u8 = &[_]u8{");
        try emitByteSlice(self, md.type_objects);
        try self.write(" };\n");

        if (recursive) return self.closeXTypesNamespace();
        const bytes = try zig_to.minimalObject(self.alloc, &self.xtypes.?, td);
        defer self.alloc.free(bytes);

        const eq_hash = zig_to.computeEquivalenceHash(bytes[zig_to.encap_header_len..]);
        const type_id = zig_to.computeTypeIdentifier(bytes);

        // type_object — full XCDR2 LE MinimalTypeObject CDR bytes
        try self.ind();
        try self.write("        pub const type_object: []const u8 = &[_]u8{");
        try emitByteSlice(self, bytes);
        try self.write(" };\n");

        // equivalence_hash — MD5[0..14] of type_object, the on-wire DDS EquivalenceHash
        try self.ind();
        try self.write("        pub const equivalence_hash: [14]u8 = [14]u8{");
        try emitByteSlice(self, &eq_hash);
        try self.write(" };\n");

        // type_identifier — SHA-256 of type_object, zidl project fingerprint
        try self.ind();
        try self.write("        pub const type_identifier: [32]u8 = [32]u8{");
        try emitByteSlice(self, &type_id);
        try self.write(" };\n");
        try self.closeXTypesNamespace();
    }

    fn closeXTypesNamespace(self: *Generator) !void {
        try self.ind();
        try self.write("    };\n");
    }

    /// Emit comma-separated `0xXX` hex literals for `bytes`.
    fn emitByteSlice(self: *Generator, bytes: []const u8) !void {
        for (bytes, 0..) |b, i| {
            if (i > 0) try self.write(",");
            try self.print(" 0x{X:0>2}", .{b});
        }
    }

    /// Emit a single CDR write statement for the given type.
    /// `access` is the value expression (e.g. "value.x").
    /// `extra` is the fixed indentation beyond `ind()` (e.g. "        " for method body).
    /// Collection-local name for the current nesting depth: `base` at depth 0
    /// (single-level output is unchanged), `base{depth}` inside nested
    /// collections so an inner loop never shadows an outer one.
    fn collName(self: *Generator, base: []const u8) ![]u8 {
        if (self.coll_depth == 0) return self.alloc.dupe(u8, base);
        return std.fmt.allocPrint(self.alloc, "{s}{d}", .{ base, self.coll_depth });
    }

    /// Array loop variable `{base}{dim}`, qualified by collection depth when
    /// nested so arrays inside sequence elements don't reuse the outer names.
    fn arrayVar(self: *Generator, base: []const u8, dim: usize) ![]u8 {
        if (self.coll_depth == 0) return std.fmt.allocPrint(self.alloc, "{s}{d}", .{ base, dim });
        return std.fmt.allocPrint(self.alloc, "{s}{d}_{d}", .{ base, self.coll_depth, dim });
    }

    /// Open `{ const _cdh = try writer.reserveDheaderMaybe();` for a collection
    /// that XCDR2 prefixes with a DHEADER; returns the DHEADER local's name
    /// (caller frees) or null when no DHEADER applies.
    fn openCollectionDheader(self: *Generator, needed: bool, extra: []const u8) !?[]u8 {
        if (self.canonical_key) return null;
        if (!needed) return null;
        const name = try self.collName("_cdh");
        try self.ind();
        try self.print("{s}{{\n", .{extra});
        try self.ind();
        try self.print("{s}    const {s} = try writer.reserveDheaderMaybe();\n", .{ extra, name });
        return name;
    }

    fn closeCollectionDheader(self: *Generator, name: ?[]u8, extra: []const u8) !void {
        const n = name orelse return;
        defer self.alloc.free(n);
        try self.ind();
        try self.print("{s}    try writer.patchDheaderMaybeChecked({s});\n", .{ extra, n });
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    /// True when a value of `tr` owns heap memory in its Zig representation.
    fn typeOwnsHeap(self: *Generator, tr: ir.TypeRef) bool {
        if (self.cleanup_depth >= 64) {
            self.cleanup_guard_hits += 1;
            return false;
        }
        self.cleanup_depth += 1;
        defer self.cleanup_depth -= 1;
        return switch (tr) {
            .string, .wstring => |b| b == null,
            .sequence => |seq| seq.bound == null or self.typeOwnsHeap(seq.element.*),
            .map => true,
            .named => |td| switch (td) {
                .typedef => |t| self.typeOwnsHeap(t.type_ref),
                .struct_ => |st| self.structNeedsCleanup(st),
                .union_ => |u| self.unionNeedsCleanup(u),
                else => false,
            },
            else => false,
        };
    }

    /// Sequence elements the per-shape field code doesn't release or copy
    /// itself: nested sequences, array typedefs, aliases of strings, and
    /// strings held inline by a bounded sequence. These go through
    /// `zidl_bindings.deinitOwned` / `zidl_bindings.cloneOwned`.
    fn elemUsesGenericOwnership(self: *Generator, elem: ir.TypeRef, bounded: bool) bool {
        if (!self.typeOwnsHeap(elem)) return false;
        const r = resolveAlias(elem);
        return switch (r) {
            .sequence, .wstring => true,
            .string => bounded or elem != .string,
            .named => |td| td == .typedef, // resolveAlias stops only at array typedefs
            else => false,
        };
    }

    /// A member or union case the per-shape field code doesn't cover: arrays
    /// (member dimensions or array typedefs) that own heap memory, and
    /// sequences whose elements need generic ownership.
    fn usesGenericOwnership(self: *Generator, tr: ir.TypeRef, dims: []const u64) bool {
        if (!self.typeOwnsHeap(tr)) return false;
        if (dims.len > 0 or arrayTypedefOf(tr) != null or resolveAlias(tr) == .map) return true;
        if (resolveAlias(tr) == .wstring) return true;
        const seq = resolvedSequence(tr) orelse return false;
        return self.elemUsesGenericOwnership(seq.element.*, seq.bound != null);
    }

    fn emitWriteForTypeRef(self: *Generator, tr: ir.TypeRef, access: []const u8, extra: []const u8) anyerror!void {
        switch (tr) {
            .base => |b| {
                const method = baseWriteMethod(b);
                try self.ind();
                try self.print("{s}try writer.{s}({s});\n", .{ extra, method, access });
            },
            .string => |bound| {
                if (self.canonical_key) if (bound) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.len > {d}) return error.StringTooLong;\n", .{ extra, access, n });
                };
                try self.ind();
                if (bound != null) {
                    try self.print("{s}try writer.writeString({s}.slice());\n", .{ extra, access });
                } else {
                    try self.print("{s}try writer.writeString({s});\n", .{ extra, access });
                }
            },
            .wstring => |bound| {
                if (self.canonical_key) if (bound) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.len > {d}) return error.StringTooLong;\n", .{ extra, access, n });
                };
                try self.ind();
                if (bound != null) {
                    try self.print("{s}try writer.{s}({s}.slice());\n", .{ extra, if (self.canonical_key) "writeKeyWstring" else "writeWstring", access });
                } else {
                    try self.print("{s}try writer.{s}({s});\n", .{ extra, if (self.canonical_key) "writeKeyWstring" else "writeWstring", access });
                }
            },
            .sequence => |seq| {
                const body_only = self.key_collection_body;
                self.key_collection_body = false;
                if (self.canonical_key and !body_only and !isPrimitiveElement(seq.element.*) and canonical.fixedCollectionElementWidth(seq.element.*) == null) {
                    try self.emitKeyCollection(tr, &.{}, access, extra);
                    return;
                }
                if (self.canonical_key) {
                    try self.ind();
                    if (seq.bound) |n| {
                        try self.print("{s}if ({s}.len > {d}) return error.SequenceTooLong;\n", .{ extra, access, n });
                    } else try self.print("{s}if ({s}._length != 0 and {s}._buffer == null) return error.InvalidSequence;\n", .{ extra, access, access });
                    if (canonical.fixedCollectionElementWidth(seq.element.*)) |width| {
                        const length = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ access, if (seq.bound != null) "len" else "_length" });
                        defer self.alloc.free(length);
                        try self.ind();
                        try self.print("{s}if ({s} > (std.math.maxInt(u32) - 4) / {d}) return error.Overflow;\n", .{ extra, length, width });
                        try self.ind();
                        try self.print("{s}try writer.writeU32(4 + @as(u32, @intCast({s})) * {d});\n", .{ extra, length, width });
                    }
                }
                if (!self.canonical_key and cdr_skip.copyBulkBase(seq.element.*) != null) {
                    if (seq.bound != null) {
                        try self.ind();
                        try self.print("{s}try writer.writeU32(@intCast({s}.slice().len));\n", .{ extra, access });
                        const slice = try std.fmt.allocPrint(self.alloc, "{s}.slice()", .{access});
                        defer self.alloc.free(slice);
                        try self.emitBulkWrite(seq.element.*, slice, extra);
                    } else {
                        try self.ind();
                        try self.print("{s}try writer.writeU32({s}._length);\n", .{ extra, access });
                        try self.ind();
                        try self.print("{s}if ({s}._length != 0) {{\n", .{ extra, access });
                        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                        defer self.alloc.free(inner);
                        const slice = try std.fmt.allocPrint(self.alloc, "({s}._buffer orelse return error.InvalidSequence)[0..{s}._length]", .{ access, access });
                        defer self.alloc.free(slice);
                        try self.emitBulkWrite(seq.element.*, slice, inner);
                        try self.ind();
                        try self.print("{s}}}\n", .{extra});
                    }
                    return;
                }
                // Ordinary XCDR2 collections reserve their DHEADER here.
                // Canonical headers use the known-size path above or the
                // shared counting/streaming collection-body helper.
                const cdh = try self.openCollectionDheader(!isPrimitiveElement(seq.element.*), extra);
                const body = if (cdh != null) try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra}) else try self.alloc.dupe(u8, extra);
                defer self.alloc.free(body);
                const sb = try self.collName("_sb");
                defer self.alloc.free(sb);
                const se = try self.collName("_se");
                defer self.alloc.free(se);
                self.coll_depth += 1;
                if (seq.bound != null) {
                    try self.ind();
                    try self.print("{s}try writer.writeU32(@intCast({s}.slice().len));\n", .{ body, access });
                    try self.ind();
                    try self.print("{s}for ({s}.slice()) |{s}| {{\n", .{ body, access, se });
                    const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{body});
                    defer self.alloc.free(inner);
                    try self.emitWriteForTypeRef(seq.element.*, se, inner);
                    try self.ind();
                    try self.print("{s}}}\n", .{body});
                } else {
                    // Unbounded extern struct: check _buffer before iterating.
                    try self.ind();
                    try self.print("{s}try writer.writeU32({s}._length);\n", .{ body, access });
                    try self.ind();
                    try self.print("{s}if ({s}._buffer) |{s}| {{\n", .{ body, access, sb });
                    const inner = try std.fmt.allocPrint(self.alloc, "{s}        ", .{body});
                    defer self.alloc.free(inner);
                    try self.ind();
                    try self.print("{s}    for ({s}[0..{s}._length]) |{s}| {{\n", .{ body, sb, access, se });
                    // String elements in C-ABI buffers are [*:0]const u8 (wide
                    // ones [*:0]const u16); span them for writeString.
                    const is_c_str_elem_w = switch (seq.element.*) {
                        .string => |b| b == null,
                        else => false,
                    };
                    const is_c_wstr_elem_w = switch (seq.element.*) {
                        .wstring => |b| b == null,
                        else => false,
                    };
                    if (is_c_str_elem_w) {
                        try self.ind();
                        try self.print("{s}try writer.writeString(std.mem.span({s}));\n", .{ inner, se });
                    } else if (is_c_wstr_elem_w) {
                        try self.ind();
                        try self.print("{s}try writer.writeWstring(std.mem.span({s}));\n", .{ inner, se });
                    } else {
                        try self.emitWriteForTypeRef(seq.element.*, se, inner);
                    }
                    try self.ind();
                    try self.print("{s}    }}\n", .{body}); // close for
                    try self.ind();
                    try self.print("{s}}}\n", .{body}); // close if
                }
                self.coll_depth -= 1;
                try self.closeCollectionDheader(cdh, extra);
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "writeU8",
                            '1' => "writeU16",
                            '3' => "writeU32",
                            '6' => "writeU64",
                            else => "writeU32",
                        },
                        else => "writeU32",
                    };
                    try self.ind();
                    try self.print("{s}try writer.{s}(@backingInt({s}));\n", .{ extra, method, access });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitWriteArray(t.type_ref, access, t.dimensions, extra, 0);
                    } else {
                        try self.emitWriteForTypeRef(t.type_ref, access, extra);
                    }
                },
                .bitmask => |bm| {
                    const stor = bitmaskStorageType(bm.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "writeU8",
                            '1' => "writeU16",
                            '3' => "writeU32",
                            '6' => "writeU64",
                            else => "writeU32",
                        },
                        else => "writeU32",
                    };
                    try self.ind();
                    try self.print("{s}try writer.{s}({s});\n", .{ extra, method, access });
                },
                .union_ => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.{s}(writer, {s});\n", .{ extra, zig_type, if (self.canonical_key) "serializeKeyHolder" else if (self.wire_key and td == .struct_) "serializeKeyValue" else "serialize", access });
                },
                .bitset => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.serialize(writer, {s});\n", .{ extra, zig_type, access });
                },
                else => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.{s}(writer, {s});\n", .{ extra, zig_type, if (self.canonical_key) "serializeKeyHolder" else if (self.wire_key and td == .struct_) "serializeKeyValue" else "serialize", access });
                },
            },
            .map => |m| {
                if (m.bound) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.count() > {d}) return error.MapTooLong;\n", .{ extra, access, n });
                }
                try self.ind();
                try self.print("{s}if ({s}.count() > std.math.maxInt(u32)) return error.MapTooLong;\n", .{ extra, access });
                const cdh = try self.openCollectionDheader(!(isPrimitiveElement(m.key.*) and isPrimitiveElement(m.value.*)), extra);
                const body = if (cdh != null) try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra}) else try self.alloc.dupe(u8, extra);
                defer self.alloc.free(body);
                const mk = try self.collName("_mk");
                defer self.alloc.free(mk);
                const mv = try self.collName("_mv");
                defer self.alloc.free(mv);
                try self.ind();
                try self.print("{s}try writer.writeU32(@intCast({s}.count()));\n", .{ body, access });
                try self.ind();
                try self.print("{s}for ({s}.keys(), {s}.values()) |{s}, {s}| {{\n", .{ body, access, access, mk, mv });
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{body});
                defer self.alloc.free(inner);
                self.coll_depth += 1;
                try self.emitWriteForTypeRef(m.key.*, mk, inner);
                try self.emitWriteForTypeRef(m.value.*, mv, inner);
                self.coll_depth -= 1;
                try self.ind();
                try self.print("{s}}}\n", .{body});
                try self.closeCollectionDheader(cdh, extra);
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}try writer.writeFixed({d}, {d}, {s});\n", .{ extra, fp.digits, fp.scale, access });
            },
        }
    }

    /// Emit CDR read statement(s) for the given type.
    /// `out_expr` is the lvalue expression (e.g. "out.x").
    fn emitReadForTypeRef(self: *Generator, tr: ir.TypeRef, out_expr: []const u8, extra: []const u8) anyerror!void {
        // `@try_construct(TRIM)` applies to this value, not to its elements.
        const trim = self.tc_trim;
        self.tc_trim = false;
        switch (tr) {
            .base => |b| {
                const method = baseReadMethod(b);
                try self.ind();
                try self.print("{s}{s} = try reader.{s}();\n", .{ extra, out_expr, method });
            },
            .string => |bound| {
                if (bound) |n| {
                    // Bounded: zero-copy read, then copy into BoundedArray
                    try self.ind();
                    try self.print("{s}{{\n", .{extra});
                    const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                    defer self.alloc.free(ii);
                    try self.ind();
                    if (trim) {
                        try self.print("{s}const _s = zidl_cdr.trimUtf8(try reader.readStringZeroCopy(), {d});\n", .{ ii, n });
                    } else {
                        try self.print("{s}const _s = try reader.readStringZeroCopy();\n", .{ii});
                        try self.ind();
                        try self.print("{s}if (_s.len > {d}) return error.StringTooLong;\n", .{ ii, n });
                    }
                    try self.ind();
                    try self.print("{s}{s} = zidl_cdr.BoundedArray(u8, {d}).fromSlice(_s) catch unreachable;\n", .{ ii, out_expr, n });
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                } else {
                    try self.ind();
                    try self.print("{s}{s} = try reader.readString(allocator);\n", .{ extra, out_expr });
                }
            },
            .wstring => |bound| {
                if (bound) |n| {
                    // Bounded: allocate temp slice, bound-check, copy into BoundedArray, free temp.
                    try self.ind();
                    try self.print("{s}{{\n", .{extra});
                    const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                    defer self.alloc.free(ii);
                    try self.ind();
                    try self.print("{s}const _ws = try reader.readWstring(allocator);\n", .{ii});
                    try self.ind();
                    try self.print("{s}defer allocator.free(_ws);\n", .{ii});
                    if (trim) {
                        try self.ind();
                        try self.print("{s}{s} = zidl_cdr.BoundedArray(u16, {d}).fromSlice(zidl_cdr.trimUtf16(_ws, {d})) catch unreachable;\n", .{ ii, out_expr, n, n });
                    } else {
                        try self.ind();
                        try self.print("{s}if (_ws.len > {d}) return error.StringTooLong;\n", .{ ii, n });
                        try self.ind();
                        try self.print("{s}{s} = zidl_cdr.BoundedArray(u16, {d}).fromSlice(_ws) catch unreachable;\n", .{ ii, out_expr, n });
                    }
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                } else {
                    try self.ind();
                    try self.print("{s}{s} = try reader.readWstring(allocator);\n", .{ extra, out_expr });
                }
            },
            .sequence => |seq| {
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(ii);
                const n = try self.collName("_n");
                defer self.alloc.free(n);
                const buf = try self.collName("_buf");
                defer self.alloc.free(buf);
                const se = try self.collName("_se");
                defer self.alloc.free(se);
                if (!isPrimitiveElement(seq.element.*)) {
                    try self.emitReaderWindow(ii, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
                }
                try self.ind();
                try self.print("{s}const {s} = try reader.readU32();\n", .{ ii, n });
                if (cdr_skip.copyBulkBase(seq.element.*)) |base| {
                    const ty = try self.typeRefToZig(seq.element.*);
                    defer self.alloc.free(ty);
                    if (seq.bound) |bound| {
                        // TRIM keeps the first `bound` elements and skips the rest.
                        const keep = if (trim) try self.collName("_keep") else try self.alloc.dupe(u8, n);
                        defer self.alloc.free(keep);
                        try self.ind();
                        if (trim) {
                            try self.print("{s}const {s} = @min({s}, {d});\n", .{ ii, keep, n, bound });
                        } else {
                            try self.print("{s}if ({s} > {d}) return error.SequenceTooLong;\n", .{ ii, n, bound });
                        }
                        const slice = try std.fmt.allocPrint(self.alloc, "{s}.buf[0..{s}]", .{ out_expr, keep });
                        defer self.alloc.free(slice);
                        try self.emitBulkRead(base, ty, slice, ii);
                        if (trim) {
                            try self.ind();
                            try self.print("{s}try reader.skipPrimitives({s} - {s}, {d});\n", .{ ii, n, keep, cdr_skip.baseWireSize(base).? });
                        }
                        try self.ind();
                        try self.print("{s}{s}.len = {s};\n", .{ ii, out_expr, keep });
                    } else {
                        if (base == .long_double) {
                            try self.ind();
                            try self.print("{s}if (@hasDecl(@TypeOf(reader.*), \"readF128Array\") and @hasDecl(@TypeOf(reader.*), \"skipPrimitives\")) {{\n", .{ii});
                        }
                        const probe_indent = if (base == .long_double) try std.fmt.allocPrint(self.alloc, "{s}    ", .{ii}) else try self.alloc.dupe(u8, ii);
                        defer self.alloc.free(probe_indent);
                        try self.ind();
                        try self.print("{s}var _bulk_probe = reader.*;\n", .{probe_indent});
                        try self.ind();
                        try self.print("{s}try _bulk_probe.skipPrimitives({s}, {d});\n", .{ probe_indent, n, cdr_skip.baseWireSize(base).? });
                        if (base == .long_double) {
                            try self.ind();
                            try self.print("{s}}}\n", .{ii});
                        }
                        try self.ind();
                        try self.print("{s}if ({s} > 0) {{\n", .{ ii, n });
                        try self.ind();
                        try self.print("{s}    const {s} = try allocator.alloc({s}, {s});\n", .{ ii, buf, ty, n });
                        try self.ind();
                        try self.print("{s}    errdefer allocator.free({s});\n", .{ ii, buf });
                        const body_indent = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ii});
                        defer self.alloc.free(body_indent);
                        try self.emitBulkRead(base, ty, buf, body_indent);
                        try self.ind();
                        try self.print("{s}    {s} = .{{ ._length = {s}, ._maximum = {s}, ._buffer = {s}.ptr, ._release = true }};\n", .{ ii, out_expr, n, n, buf });
                        try self.ind();
                        try self.print("{s}}} else {s} = .{{}};\n", .{ ii, out_expr });
                    }
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                    return;
                }
                self.coll_depth += 1;
                defer self.coll_depth -= 1;
                if (seq.bound) |bound| {
                    if (!trim) {
                        try self.ind();
                        try self.print("{s}if ({s} > {d}) return error.SequenceTooLong;\n", .{ ii, n, bound });
                    }
                    try self.ind();
                    try self.print("{s}{s}.clearRetainingCapacity();\n", .{ ii, out_expr });
                    const ti = try self.collName("_ti");
                    defer self.alloc.free(ti);
                    try self.ind();
                    try self.print("{s}for (0..{s}) |{s}| {{\n", .{ ii, n, if (trim) ti else "_" });
                    const iii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ii});
                    defer self.alloc.free(iii);
                    if (trim) {
                        // TRIM keeps the first `bound` elements and skips the rest.
                        try self.ind();
                        try self.print("{s}if ({s} >= {d}) {{\n", .{ iii, ti, bound });
                        const iv = try std.fmt.allocPrint(self.alloc, "{s}    ", .{iii});
                        defer self.alloc.free(iv);
                        try self.emitSkipForTypeRef(seq.element.*, iv);
                        try self.ind();
                        try self.print("{s}continue;\n", .{iv});
                        try self.ind();
                        try self.print("{s}}}\n", .{iii});
                    }
                    try self.emitSequenceElementRead(seq.element.*, out_expr, iii, seq.element_try_construct);
                    try self.ind();
                    try self.print("{s}}}\n", .{ii});
                } else {
                    // Unbounded sequence: allocate a buffer, then read elements
                    // into it. `_length` counts only fully read elements, so a
                    // failure part-way leaves the owner's deinit() visiting
                    // exactly what was decoded.
                    const buf_elem_raw = try self.seqBufElemZig(seq.element.*);
                    defer self.alloc.free(buf_elem_raw);
                    // An element type containing an anonymous unbounded sequence
                    // can't be spelled again (each `extern struct {...}` is a new
                    // type), so derive it from the field.
                    const buf_elem = if (std.mem.indexOf(u8, buf_elem_raw, "extern struct") != null)
                        try std.fmt.allocPrint(self.alloc, "zidl_bindings.SeqElem(@TypeOf({s}))", .{out_expr})
                    else
                        try self.alloc.dupe(u8, buf_elem_raw);
                    defer self.alloc.free(buf_elem);
                    // A wide string element is assigned last, from a value
                    // decoded whole (as a string element is), so it needs no
                    // destructible start or cleanup of its own: freeing the
                    // static empty start would be wrong.
                    const c_wstr_elem = switch (seq.element.*) {
                        .wstring => |sb| sb == null,
                        else => false,
                    };
                    const generic = self.elemUsesGenericOwnership(seq.element.*, false) and !c_wstr_elem;
                    try self.ind();
                    try self.print("{s}{s}._length = 0;\n", .{ ii, out_expr });
                    try self.ind();
                    try self.print("{s}{s}._maximum = {s};\n", .{ ii, out_expr, n });
                    try self.ind();
                    try self.print("{s}if ({s} > 0) {{\n", .{ ii, n });
                    const iii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ii});
                    defer self.alloc.free(iii);
                    try self.ind();
                    try self.print("{s}const {s} = try allocator.alloc({s}, {s});\n", .{ iii, buf, buf_elem, n });
                    try self.ind();
                    try self.print("{s}{s}._buffer = {s}.ptr;\n", .{ iii, out_expr, buf });
                    try self.ind();
                    try self.print("{s}{s}._release = true;\n", .{ iii, out_expr });
                    try self.ind();
                    try self.print("{s}for ({s}) |*{s}| {{\n", .{ iii, buf, se });
                    const iv = try std.fmt.allocPrint(self.alloc, "{s}    ", .{iii});
                    defer self.alloc.free(iv);
                    if (self.aggregateNeedsCleanup(seq.element.*) or generic or seq.element_try_construct == .use_default) {
                        // The element's decoder may release its own partial
                        // output on failure, and USE_DEFAULT frees it:
                        // start from a destructible value.
                        const dflt = try self.defaultForTypeRef(seq.element.*);
                        defer self.alloc.free(dflt);
                        try self.ind();
                        try self.print("{s}{s}.* = {s};\n", .{ iv, se, dflt });
                    }
                    if (generic or (self.wire_key and self.aggregateNeedsCleanup(seq.element.*))) {
                        try self.ind();
                        try self.print("{s}errdefer zidl_bindings.deinitOwned({s}, allocator);\n", .{ iv, se });
                    }
                    // String elements in C-ABI buffers are [*:0]const u8; use zero-copy
                    // read + dupeZ to produce a null-terminated allocation.
                    const is_c_str_elem = switch (seq.element.*) {
                        .string => |sb| sb == null,
                        else => false,
                    };
                    const is_c_wstr_elem = switch (seq.element.*) {
                        .wstring => |sb| sb == null,
                        else => false,
                    };
                    const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}.*", .{se});
                    defer self.alloc.free(elem_lval);
                    if (is_c_str_elem) {
                        const rs = try self.collName("_rs");
                        defer self.alloc.free(rs);
                        try self.ind();
                        try self.print("{s}const {s} = try reader.readStringZeroCopy();\n", .{ iv, rs });
                        try self.ind();
                        try self.print("{s}{s} = (try allocator.dupeSentinel(u8, {s}, 0)).ptr;\n", .{ iv, elem_lval, rs });
                    } else if (is_c_wstr_elem) {
                        // A wide string decodes into host-order units, which
                        // the element holds NUL-terminated: one with a zero
                        // unit inside cannot be held so, and is refused.
                        const rs = try self.collName("_rws");
                        defer self.alloc.free(rs);
                        try self.ind();
                        try self.print("{s}const {s} = try reader.readWstring(allocator);\n", .{ iv, rs });
                        try self.ind();
                        try self.print("{s}defer allocator.free({s});\n", .{ iv, rs });
                        try self.ind();
                        try self.print("{s}if (std.mem.indexOfScalar(u16, {s}, 0) != null) return error.InvalidString;\n", .{ iv, rs });
                        try self.ind();
                        try self.print("{s}{s} = (try allocator.dupeSentinel(u16, {s}, 0)).ptr;\n", .{ iv, elem_lval, rs });
                    } else {
                        const elem_default = try self.defaultForTypeRef(seq.element.*);
                        defer self.alloc.free(elem_default);
                        try self.emitContainedRead(seq.element.*, &.{}, elem_lval, iv, seq.element_try_construct, .{ .default = elem_default });
                    }
                    try self.ind();
                    try self.print("{s}{s}._length += 1;\n", .{ iv, out_expr });
                    try self.ind();
                    try self.print("{s}}}\n", .{iii});
                    try self.ind();
                    try self.print("{s}}}\n", .{ii});
                }
                try self.ind();
                try self.print("{s}}}\n", .{extra});
            },
            .map => |m| {
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(ii);
                const mn = try self.collName("_mn");
                defer self.alloc.free(mn);
                const mk = try self.collName("_mk");
                defer self.alloc.free(mk);
                const mv = try self.collName("_mv");
                defer self.alloc.free(mv);
                if (!(isPrimitiveElement(m.key.*) and isPrimitiveElement(m.value.*))) {
                    try self.emitReaderWindow(ii, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
                }
                try self.ind();
                try self.print("{s}const {s} = try reader.readU32();\n", .{ ii, mn });
                if (m.bound) |n| if (!trim) {
                    try self.ind();
                    try self.print("{s}if ({s} > {d}) return error.MapTooLong;\n", .{ ii, mn, n });
                };
                // TRIM keeps the first `bound` entries and skips the rest.
                const map_trim: ?u64 = if (trim) m.bound else null;
                // Probe extents with stack state before reserving an untrusted count.
                try self.ind();
                try self.print("{s}{{ const _saved_map_reader = reader.*; defer reader.* = _saved_map_reader;\n", .{ii});
                try self.ind();
                try self.print("{s}for (0..{s}) |_| {{\n", .{ ii, mn });
                self.coll_depth += 1;
                try self.emitSkipForTypeRef(m.key.*, ii);
                try self.emitSkipForTypeRef(m.value.*, ii);
                self.coll_depth -= 1;
                try self.ind();
                try self.print("{s}}} }}\n", .{ii});
                try self.ind();
                try self.print("{s}{s} = .{{}};\n", .{ ii, out_expr });
                try self.ind();
                try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ ii, out_expr });
                try self.ind();
                if (map_trim) |n| {
                    try self.print("{s}try {s}.ensureTotalCapacity(allocator, @min({s}, {d}));\n", .{ ii, out_expr, mn, n });
                } else {
                    try self.print("{s}try {s}.ensureTotalCapacity(allocator, {s});\n", .{ ii, out_expr, mn });
                }
                const mi = try self.collName("_mi");
                defer self.alloc.free(mi);
                try self.ind();
                try self.print("{s}for (0..{s}) |{s}| {{\n", .{ ii, mn, if (map_trim != null) mi else "_" });
                const iii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ii});
                defer self.alloc.free(iii);
                if (map_trim) |n| {
                    try self.ind();
                    try self.print("{s}if ({s} >= {d}) {{\n", .{ iii, mi, n });
                    const iv = try std.fmt.allocPrint(self.alloc, "{s}    ", .{iii});
                    defer self.alloc.free(iv);
                    self.coll_depth += 1;
                    try self.emitSkipForTypeRef(m.key.*, iv);
                    try self.emitSkipForTypeRef(m.value.*, iv);
                    self.coll_depth -= 1;
                    try self.ind();
                    try self.print("{s}continue;\n", .{iv});
                    try self.ind();
                    try self.print("{s}}}\n", .{iii});
                }
                self.coll_depth += 1;
                defer self.coll_depth -= 1;
                const key_zig = try self.typeRefToZig(m.key.*);
                defer self.alloc.free(key_zig);
                try self.ind();
                const key_default = try self.defaultForTypeRef(m.key.*);
                defer self.alloc.free(key_default);
                try self.print("{s}var {s}: {s} = {s};\n", .{ iii, mk, key_zig, key_default });
                try self.emitReadForTypeRef(m.key.*, mk, iii);
                if (self.typeOwnsHeap(m.key.*)) {
                    try self.ind();
                    try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ iii, mk });
                }
                const val_zig = try self.typeRefToZig(m.value.*);
                defer self.alloc.free(val_zig);
                try self.ind();
                const val_default = try self.defaultForTypeRef(m.value.*);
                defer self.alloc.free(val_default);
                try self.print("{s}var {s}: {s} = {s};\n", .{ iii, mv, val_zig, val_default });
                // A key it can't construct fails the map whatever its own
                // @try_construct (XTypes 1.3 Table 18); a value's contains.
                try self.emitContainedRead(m.value.*, &.{}, mv, iii, m.value_try_construct, .{ .default = val_default });
                try self.ind();
                if (self.typeOwnsHeap(m.value.*)) {
                    try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ iii, mv });
                    try self.ind();
                }
                try self.print("{s}if ({s}.contains({s})) return error.DuplicateMapKey;\n", .{ iii, out_expr, mk });
                try self.ind();
                try self.print("{s}try {s}.put(allocator, {s}, {s});\n", .{ iii, out_expr, mk, mv });
                try self.ind();
                try self.print("{s}}}\n", .{ii});
                try self.ind();
                try self.print("{s}}}\n", .{extra});
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    const enum_type = try self.qualNameToZig(e.qualified_name);
                    defer self.alloc.free(enum_type);
                    try self.ind();
                    try self.print("{s}{s} = try zidl_cdr.knownEnumerator({s}, try reader.{s}());\n", .{ extra, out_expr, enum_type, method });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitReadArray(t.type_ref, out_expr, t.dimensions, extra, 0);
                    } else {
                        self.tc_trim = trim;
                        try self.emitReadForTypeRef(t.type_ref, out_expr, extra);
                    }
                },
                .bitmask => |bm| {
                    const stor = bitmaskStorageType(bm.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    // Only the bits the reader's bitmask names (XTypes 1.3 Table 18).
                    try self.ind();
                    try self.print("{s}{s} = (try reader.{s}()) & 0x{x};\n", .{ extra, out_expr, method, cdr_skip.bitmaskMask(bm) });
                },
                .union_ => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", out_expr });
                },
                .bitset => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", out_expr });
                },
                else => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", out_expr });
                },
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}{s} = try reader.readFixed({d}, {d});\n", .{ extra, out_expr, fp.digits, fp.scale });
            },
        }
    }

    /// Emit read of one sequence element and append it.
    fn emitSequenceElementRead(self: *Generator, elem_tr: ir.TypeRef, seq_expr: []const u8, extra: []const u8, kind: ir.TryConstruct) anyerror!void {
        if (kind != .discard or (self.wire_key and self.typeOwnsHeap(elem_tr))) {
            try self.emitSequenceElementReadViaTemp(elem_tr, seq_expr, extra, kind);
            return;
        }
        switch (elem_tr) {
            .base => |b| {
                const method = baseReadMethod(b);
                try self.ind();
                try self.print("{s}{s}.appendAssumeCapacity(try reader.{s}());\n", .{ extra, seq_expr, method });
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    const enum_type = try self.qualNameToZig(e.qualified_name);
                    defer self.alloc.free(enum_type);
                    try self.ind();
                    try self.print("{s}{s}.appendAssumeCapacity(try zidl_cdr.knownEnumerator({s}, try reader.{s}()));\n", .{ extra, seq_expr, enum_type, method });
                },
                .typedef => |t| {
                    // Scalar and aggregate typedefs append like their target;
                    // array typedefs (and aliases of strings / sequences) are
                    // read through a temporary.
                    if (t.dimensions.len > 0) {
                        try self.emitSequenceElementReadViaTemp(elem_tr, seq_expr, extra, kind);
                    } else switch (t.type_ref) {
                        .base, .named => try self.emitSequenceElementRead(t.type_ref, seq_expr, extra, kind),
                        else => try self.emitSequenceElementReadViaTemp(elem_tr, seq_expr, extra, kind),
                    }
                },
                .bitmask => |bm| {
                    const stor = bitmaskStorageType(bm.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    try self.ind();
                    try self.print("{s}{s}.appendAssumeCapacity((try reader.{s}()) & 0x{x});\n", .{ extra, seq_expr, method, cdr_skip.bitmaskMask(bm) });
                },
                .union_ => {
                    const zig_type = try self.typeRefToZig(elem_tr);
                    defer self.alloc.free(zig_type);
                    const elem = try self.collName("_elem");
                    defer self.alloc.free(elem);
                    try self.ind();
                    try self.print("{s}var {s}: {s} = .{{}};\n", .{ extra, elem, zig_type });
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", elem });
                    try self.ind();
                    try self.print("{s}{s}.appendAssumeCapacity({s});\n", .{ extra, seq_expr, elem });
                },
                .bitset => {
                    const zig_type = try self.typeRefToZig(elem_tr);
                    defer self.alloc.free(zig_type);
                    const elem = try self.collName("_elem");
                    defer self.alloc.free(elem);
                    try self.ind();
                    try self.print("{s}var {s}: {s} = .{{}};\n", .{ extra, elem, zig_type });
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", elem });
                    try self.ind();
                    try self.print("{s}{s}.appendAssumeCapacity({s});\n", .{ extra, seq_expr, elem });
                },
                else => {
                    const zig_type = try self.typeRefToZig(elem_tr);
                    defer self.alloc.free(zig_type);
                    const elem = try self.collName("_elem");
                    defer self.alloc.free(elem);
                    try self.ind();
                    try self.print("{s}var {s}: {s} = .{{}};\n", .{ extra, elem, zig_type });
                    try self.ind();
                    try self.print("{s}try {s}.{s}(&{s}, reader, allocator);\n", .{ extra, zig_type, if (self.wire_key and td == .struct_) "deserializeKeyValueInto" else "deserializeInto", elem });
                    try self.ind();
                    try self.print("{s}{s}.appendAssumeCapacity({s});\n", .{ extra, seq_expr, elem });
                },
            },
            else => try self.emitSequenceElementReadViaTemp(elem_tr, seq_expr, extra, kind),
        }
    }

    /// Read a bounded-sequence element of any kind (string, nested sequence,
    /// array typedef, ...) into a temporary, then append it. A failure part-way
    /// releases the temporary's partial contents.
    fn emitSequenceElementReadViaTemp(self: *Generator, elem_tr: ir.TypeRef, seq_expr: []const u8, extra: []const u8, kind: ir.TryConstruct) anyerror!void {
        const ev = try self.collName("_ev");
        defer self.alloc.free(ev);
        const dflt = try self.defaultForTypeRef(elem_tr);
        defer self.alloc.free(dflt);
        try self.ind();
        try self.print("{s}var {s}: zidl_bindings.SeqElem(@TypeOf({s})) = {s};\n", .{ extra, ev, seq_expr, dflt });
        if (self.typeOwnsHeap(elem_tr)) {
            try self.ind();
            try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ extra, ev });
        }
        try self.emitContainedRead(elem_tr, &.{}, ev, extra, kind, .{ .default = dflt });
        try self.ind();
        try self.print("{s}{s}.appendAssumeCapacity({s});\n", .{ extra, seq_expr, ev });
    }

    /// Emit "read one element and `try seq.append(allocator, elem)`" for `@pl_repeated` fields.
    /// Unlike `emitSequenceElementRead` (which uses `appendAssumeCapacity` after
    /// `ensureTotalCapacity`), this path works without a prior element count.
    /// Emit code to grow an extern-struct sequence by one element for @pl_repeated.
    /// Uses alloc+memcpy to avoid a dependency on ArrayList — O(n) per append,
    /// acceptable for the small discovery-data sequences this path handles.
    fn emitPlRepeatedElementAppend(
        self: *Generator,
        elem_tr: ir.TypeRef,
        seq_expr: []const u8,
        extra: []const u8,
    ) anyerror!void {
        const buf_elem = try self.seqBufElemZig(elem_tr);
        defer self.alloc.free(buf_elem);
        const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(ii);

        // Emit the grow-by-one preamble
        try self.ind();
        try self.print("{s}{{\n", .{extra});
        try self.ind();
        try self.print("{s}const _plen = {s}._length;\n", .{ ii, seq_expr });
        try self.ind();
        try self.print("{s}const _pbuf = try allocator.alloc({s}, _plen + 1);\n", .{ ii, buf_elem });
        // errdefer frees _pbuf if the element read below fails, preventing a leak.
        try self.ind();
        try self.print("{s}errdefer allocator.free(_pbuf);\n", .{ii});
        try self.ind();
        try self.print("{s}if ({s}._buffer) |_ob| @memcpy(_pbuf[0.._plen], _ob[0.._plen]);\n", .{ ii, seq_expr });

        // Emit the element read into _pbuf[_plen] — must succeed before we touch seq_expr.
        // A heap-owning element's decoder may clean up its own output on failure,
        // so give it a safely destructible starting value.
        if (self.aggregateNeedsCleanup(elem_tr)) {
            try self.ind();
            try self.print("{s}_pbuf[_plen] = .{{}};\n", .{ii});
        }
        try self.emitReadForTypeRef(elem_tr, "_pbuf[_plen]", ii);

        // Read succeeded: now safe to release the old buffer and update the sequence.
        try self.ind();
        try self.print("{s}if ({s}._release) {{ if ({s}._buffer) |_ob| allocator.free(_ob[0..{s}._maximum]); }}\n", .{ ii, seq_expr, seq_expr, seq_expr });
        try self.ind();
        try self.print("{s}{s}._buffer = _pbuf.ptr;\n", .{ ii, seq_expr });
        try self.ind();
        try self.print("{s}{s}._length = _plen + 1;\n", .{ ii, seq_expr });
        try self.ind();
        try self.print("{s}{s}._maximum = _plen + 1;\n", .{ ii, seq_expr });
        try self.ind();
        try self.print("{s}{s}._release = true;\n", .{ ii, seq_expr });
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    /// Emit write loops for an IDL array (member dimensions or array typedef).
    /// XCDR flattens an array of array typedefs into one multi-dimensional
    /// array, so a single DHEADER covers the whole array when its innermost
    /// element type is non-primitive.
    fn emitWriteArray(self: *Generator, elem_tr: ir.TypeRef, access: []const u8, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        if (self.canonical_key and depth == 0 and !isPrimitiveElement(arrayInnermost(elem_tr)) and try canonical.fixedArrayDelimiterSize(elem_tr, dims) == null) {
            try self.emitKeyCollection(elem_tr, dims, access, extra);
            return;
        }
        if (self.canonical_key and depth == 0) {
            if (try canonical.fixedArrayDelimiterSize(elem_tr, dims)) |size| {
                try self.ind();
                try self.print("{s}try writer.writeU32({d});\n", .{ extra, size });
            }
        }
        const cdh = try self.openCollectionDheader(depth == 0 and !isPrimitiveElement(arrayInnermost(elem_tr)), extra);
        const body = if (cdh != null) try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra}) else try self.alloc.dupe(u8, extra);
        defer self.alloc.free(body);
        try self.emitWriteArrayDims(elem_tr, access, dims, body, depth);
        try self.closeCollectionDheader(cdh, extra);
    }

    fn emitBulkWrite(self: *Generator, elem: ir.TypeRef, slice: []const u8, extra: []const u8) anyerror!void {
        const ty = try self.typeRefToZig(elem);
        defer self.alloc.free(ty);
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        const binary128 = cdr_skip.copyBulkBase(elem) == .long_double;
        const method = if (binary128) "writeF128Array" else "writePrimitiveArray";
        try self.ind();
        try self.print("{s}if (@hasDecl(@TypeOf(writer.*), \"{s}\")) {{\n", .{ extra, method });
        try self.ind();
        if (binary128) {
            try self.print("{s}try writer.writeF128Array({s});\n", .{ inner, slice });
        } else {
            try self.print("{s}try writer.writePrimitiveArray({s}, {s});\n", .{ inner, ty, slice });
        }
        try self.ind();
        try self.print("{s}}} else {{\n", .{extra});
        try self.ind();
        try self.print("{s}for ({s}) |_bulk_element| {{\n", .{ inner, slice });
        const loop = try std.fmt.allocPrint(self.alloc, "{s}        ", .{extra});
        defer self.alloc.free(loop);
        try self.emitWriteForTypeRef(elem, "_bulk_element", loop);
        try self.ind();
        try self.print("{s}}}\n", .{inner});
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    fn emitWriteArrayDims(self: *Generator, elem_tr: ir.TypeRef, access: []const u8, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        if (dims.len == 0) {
            if (arrayTypedefOf(elem_tr)) |t| return self.emitWriteArrayDims(t.type_ref, access, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            try self.emitWriteForTypeRef(elem_tr, access, extra);
            return;
        }
        if (!self.canonical_key and dims.len == 1 and cdr_skip.copyBulkBase(elem_tr) != null) {
            const slice = try std.fmt.allocPrint(self.alloc, "{s}[0..]", .{access});
            defer self.alloc.free(slice);
            return self.emitBulkWrite(elem_tr, slice, extra);
        }
        const var_name = try self.arrayVar("_d", depth);
        defer self.alloc.free(var_name);
        try self.ind();
        try self.print("{s}for ({s}) |{s}| {{\n", .{ extra, access, var_name });
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        try self.emitWriteArrayDims(elem_tr, var_name, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    /// end_expr produces an optional absolute end. Stack windows preserve the
    /// alignment origin and restore the enclosing limit on every error path.
    /// Opens a mutable struct's or union's member list as `_mutable`: on
    /// XCDR2 the reader is bounded to its DHEADER's end.
    fn emitMutableReadOpen(self: *Generator) !void {
        try self.ind();
        try self.write("        const _mutable = try reader.beginMutableRead();\n");
        try self.emitReaderWindow("        ", "_mutable.end");
    }

    /// Opens the loop over `_mutable`'s members: each, `_emh`, is read
    /// within its own scope, which skips what isn't read.
    fn emitMutableMemberLoop(self: *Generator) !void {
        try self.ind();
        try self.write("        while (try reader.nextMember(_mutable)) |_emh| {\n");
        try self.ind();
        try self.write("            var _member = try reader.openMember(_emh);\n");
        try self.ind();
        try self.write("            defer _member.close();\n");
        try self.ind();
        try self.write("            errdefer _member.cancel();\n");
    }

    fn emitReaderWindow(self: *Generator, extra: []const u8, end_expr: []const u8) !void {
        const id = self.reader_window_id;
        self.reader_window_id += 1;
        try self.ind();
        // Typed: in a fast reader, `isXcdr2()` is compile-time known, so the
        // limit and the window would otherwise lose their optionality.
        try self.print("{s}var _read_window_{d}: ?@TypeOf(reader.*).Window = if (@as(?usize, {s})) |_limit| try reader.window(_limit) else null;\n", .{ extra, id, end_expr });
        try self.ind();
        try self.print("{s}defer if (_read_window_{d}) |*_window| _window.close();\n", .{ extra, id });
        try self.ind();
        try self.print("{s}errdefer if (_read_window_{d}) |*_window| _window.cancel();\n", .{ extra, id });
    }

    /// An appendable struct's members past the end of the writer's data keep
    /// their defaults (XTypes 1.3 §7.2.4.4.8, Table 19): the reader's type may
    /// have more members than the writer's. The frame ends at the DHEADER in
    /// XCDR2, and in XCDR1 at the enclosing parameter or the payload's end.
    /// Optionals the writer's data may leave out start absent: an
    /// `@optional @default` field defaults to present, and a missing one is
    /// absent (XTypes 1.3 §7.2.4.4.8).
    fn emitClearOptionals(self: *Generator, fields: []const canonical.Field) !void {
        for (fields) |field| {
            if (!field.member.annotations.is_optional) continue;
            const path = try canonical.zigMemberPath(self.alloc, field);
            defer self.alloc.free(path);
            try self.ind();
            try self.print("        out.{s} = null;\n", .{path});
        }
    }

    /// Opens the block a member check breaks out of; its contents indent one more level.
    fn emitFrameEndOpen(self: *Generator) !void {
        try self.ind();
        try self.write("        _frame: {\n");
        self.depth += 1;
    }

    fn emitFrameEndCheck(self: *Generator, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}if (reader.remaining() == 0) break :_frame;\n", .{extra});
    }

    fn emitFrameEndClose(self: *Generator) !void {
        self.depth -= 1;
        try self.ind();
        try self.write("        }\n");
    }

    /// Emit index-based read loops for an IDL array (see `emitWriteArray`).
    fn emitReadArray(self: *Generator, elem_tr: ir.TypeRef, base_access: []const u8, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        const framed = depth == 0 and !isPrimitiveElement(arrayInnermost(elem_tr));
        if (framed) {
            try self.ind();
            try self.print("{s}{{\n", .{extra});
            try self.emitReaderWindow(extra, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
        }
        try self.emitReadArrayDims(elem_tr, base_access, dims, extra, depth);
        if (framed) {
            try self.ind();
            try self.print("{s}}}\n", .{extra});
        }
    }

    fn emitBulkRead(self: *Generator, base: ast.BaseTypeSpec, ty: []const u8, slice: []const u8, extra: []const u8) anyerror!void {
        try self.ind();
        if (base != .long_double) {
            return self.print("{s}try reader.readPrimitiveArray({s}, {s});\n", .{ extra, ty, slice });
        }
        try self.print("{s}if (@hasDecl(@TypeOf(reader.*), \"readF128Array\")) {{\n", .{extra});
        try self.ind();
        try self.print("{s}    try reader.readF128Array({s});\n", .{ extra, slice });
        try self.ind();
        try self.print("{s}}} else {{\n", .{extra});
        try self.ind();
        try self.print("{s}    for ({s}) |*_bulk_element| _bulk_element.* = try reader.readF128();\n", .{ extra, slice });
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    fn emitReadArrayDims(self: *Generator, elem_tr: ir.TypeRef, base_access: []const u8, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        if (dims.len == 0) {
            if (arrayTypedefOf(elem_tr)) |t| return self.emitReadArrayDims(t.type_ref, base_access, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            try self.emitReadForTypeRef(elem_tr, base_access, extra);
            return;
        }
        if (dims.len == 1) {
            if (cdr_skip.copyBulkBase(elem_tr)) |base| {
                const ty = try self.typeRefToZig(elem_tr);
                defer self.alloc.free(ty);
                const slice = try std.fmt.allocPrint(self.alloc, "{s}[0..]", .{base_access});
                defer self.alloc.free(slice);
                return self.emitBulkRead(base, ty, slice, extra);
            }
        }
        const idx = try self.arrayVar("_i", depth);
        defer self.alloc.free(idx);
        try self.ind();
        try self.print("{s}for (0..{d}) |{s}| {{\n", .{ extra, dims[0], idx });
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        const indexed = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ base_access, idx });
        defer self.alloc.free(indexed);
        try self.emitReadArrayDims(elem_tr, indexed, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    /// Emit read of one struct member from final/appendable payload, including
    /// the XCDR2 optional presence flag when the member is @optional.
    /// Reads `tr`, or an array of it with `dims`, into `place`.
    fn emitValueRead(self: *Generator, tr: ir.TypeRef, dims: []const u64, place: []const u8, extra: []const u8) anyerror!void {
        if (dims.len > 0) return self.emitReadArray(tr, place, dims, extra, 0);
        return self.emitReadForTypeRef(tr, place, extra);
    }

    fn emitValueSkip(self: *Generator, tr: ir.TypeRef, dims: []const u64, extra: []const u8) anyerror!void {
        if (dims.len > 0) return self.emitSkipArray(tr, dims, extra, 0);
        return self.emitSkipForTypeRef(tr, extra);
    }

    /// What a value its reader can't construct takes under USE_DEFAULT
    /// (XTypes 1.3 Table 11): `default`; an optional member instead sets
    /// `absent`, which leaves it out.
    const Fallback = struct {
        default: []const u8,
        absent: ?[]const u8 = null,
    };

    /// Reads `tr` (an array of it with `dims`) into `place`, containing a
    /// failure to construct it as `kind` says (XTypes 1.3 Table 11). DISCARD
    /// lets the failure fail the read. TRIM keeps what fits a string's,
    /// sequence's or map's bound. USE_DEFAULT reads the value with a
    /// function of the type's own (`flushTryConstructReads`), so the failure
    /// can be caught; the value then takes its default and its bytes are
    /// skipped from where it started.
    fn emitContainedRead(self: *Generator, tr: ir.TypeRef, dims: []const u64, place: []const u8, extra: []const u8, kind: ir.TryConstruct, fallback: Fallback) anyerror!void {
        return self.emitContainedReadOf(tr, dims, null, place, extra, kind, fallback);
    }

    /// `emitContainedRead`, reading member `view` as its view type has it
    /// when given (`emitViewMemberRead`).
    fn emitContainedReadOf(self: *Generator, tr: ir.TypeRef, dims: []const u64, view: ?ir.StructMember, place: []const u8, extra: []const u8, kind: ir.TryConstruct, fallback: Fallback) anyerror!void {
        switch (kind) {
            .discard => return self.emitValueRead(tr, dims, place, extra),
            .trim => {
                self.tc_trim = true;
                defer self.tc_trim = false;
                return self.emitValueRead(tr, dims, place, extra);
            },
            .use_default => {},
        }
        const id = self.tc_count;
        self.tc_count += 1;
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(self.alloc);
        {
            const saved_out = self.out;
            const saved_depth = self.depth;
            self.out = &read;
            self.depth = 0;
            defer {
                self.out = saved_out;
                self.depth = saved_depth;
            }
            try self.print("    fn _zidlTryConstruct{d}(_tc_place: anytype, reader: anytype, allocator: std.mem.Allocator) anyerror!void {{\n", .{id});
            const body = read.items.len;
            if (view) |vm| {
                var plain = vm;
                plain.annotations.try_construct = .discard;
                try self.emitViewMemberRead(plain, "_tc_place.*", "        ", null);
            } else try self.emitValueRead(tr, dims, "_tc_place.*", "        ");
            if (!usesIdentifier(read.items[body..], "allocator")) try self.write("        _ = allocator;\n");
            try self.write("    }\n");
        }
        try self.tc_reads.appendSlice(self.alloc, read.items);
        const ii = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(ii);
        try self.ind();
        try self.print("{s}{{ const _tc_pos{d} = reader.pos;\n", .{ extra, id });
        try self.ind();
        try self.print("{s}_zidlTryConstruct{d}(&{s}, reader, allocator) catch |_tc_err| {{\n", .{ extra, id, place });
        try self.ind();
        try self.print("{s}if (!zidl_cdr.cannotConstruct(_tc_err)) return _tc_err;\n", .{ii});
        if (self.typeOwnsHeap(tr)) {
            try self.ind();
            try self.print("{s}zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ ii, place });
        }
        try self.ind();
        try self.print("{s}{s} = {s};\n", .{ ii, place, fallback.default });
        if (fallback.absent) |flag| {
            try self.ind();
            try self.print("{s}{s} = true;\n", .{ ii, flag });
        }
        try self.ind();
        try self.print("{s}reader.pos = _tc_pos{d};\n", .{ ii, id });
        try self.emitValueSkip(tr, dims, ii);
        try self.ind();
        try self.print("{s}}}; }}\n", .{extra});
    }

    /// Declares the USE_DEFAULT reads (`emitContainedRead`) of the type
    /// whose declaration is about to close.
    fn flushTryConstructReads(self: *Generator) !void {
        if (self.tc_reads.items.len == 0) return;
        try self.write("\n");
        try self.write(self.tc_reads.items);
        self.tc_reads.clearRetainingCapacity();
    }

    /// The value member `m` takes when its reader can't construct it under
    /// USE_DEFAULT: its `@default`, else its type's (Table 9).
    fn memberFallbackDefault(self: *Generator, m: ir.StructMember) ![]u8 {
        if (m.dimensions.len > 0) return self.defaultForArrayRef(m.type_ref, m.dimensions);
        if (memberDefault(m)) |dv| return self.fieldDefaultZig(dv, m.type_ref);
        return self.defaultForTypeRef(m.type_ref);
    }

    /// Reads non-optional member `m`'s value into `place`, as its
    /// `@try_construct` says.
    fn emitMemberValueRead(self: *Generator, m: ir.StructMember, place: []const u8, extra: []const u8) anyerror!void {
        const dflt = try self.memberFallbackDefault(m);
        defer self.alloc.free(dflt);
        try self.emitContainedRead(m.type_ref, m.dimensions, place, extra, m.annotations.try_construct, .{ .default = dflt });
    }

    /// Reads optional member `m`'s present value into `opt_var`; one its
    /// reader can't construct under USE_DEFAULT is left out, so `out_expr`
    /// becomes null.
    fn emitOptionalValueRead(self: *Generator, m: ir.StructMember, opt_var: []const u8, out_expr: []const u8, extra: []const u8) anyerror!void {
        if (m.annotations.try_construct != .use_default) {
            try self.emitContainedRead(m.type_ref, m.dimensions, opt_var, extra, m.annotations.try_construct, .{ .default = "" });
            try self.ind();
            try self.print("{s}{s} = {s};\n", .{ extra, out_expr, opt_var });
            return;
        }
        const dflt = try self.defaultForArrayRef(m.type_ref, m.dimensions);
        defer self.alloc.free(dflt);
        const absent = try std.fmt.allocPrint(self.alloc, "{s}_absent", .{opt_var});
        defer self.alloc.free(absent);
        try self.ind();
        try self.print("{s}var {s}: bool = false;\n", .{ extra, absent });
        try self.emitContainedRead(m.type_ref, m.dimensions, opt_var, extra, .use_default, .{ .default = dflt, .absent = absent });
        try self.ind();
        try self.print("{s}{s} = if ({s}) null else {s};\n", .{ extra, out_expr, absent, opt_var });
    }

    fn emitReadMember(self: *Generator, m: ir.StructMember, out_expr: []const u8, extra: []const u8) anyerror!void {
        try self.emitReadMemberInternal(m, out_expr, extra, true);
    }

    /// Emit read of one struct member whose presence is known from outer
    /// framing, e.g. an @mutable EMHEADER.  No optional presence byte is read.
    fn emitReadPresentMember(self: *Generator, m: ir.StructMember, out_expr: []const u8, extra: []const u8) anyerror!void {
        try self.emitReadMemberInternal(m, out_expr, extra, false);
    }

    fn emitReadMemberInternal(
        self: *Generator,
        m: ir.StructMember,
        out_expr: []const u8,
        extra: []const u8,
        optional_presence_flag: bool,
    ) anyerror!void {
        if (m.annotations.is_external) return self.emitReadExternalMember(m, out_expr, extra, optional_presence_flag);
        if (!m.annotations.is_optional) return self.emitMemberValueRead(m, out_expr, extra);

        const zig_type = try self.typeRefToZig(m.type_ref);
        defer self.alloc.free(zig_type);
        const opt_var = try std.fmt.allocPrint(self.alloc, "_opt_{s}", .{m.name[if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |i| i + 1 else 0..]});
        defer self.alloc.free(opt_var);
        const decl_type: []u8 = if (m.dimensions.len > 0)
            try self.makeArrayType(zig_type, m.dimensions)
        else
            try self.alloc.dupe(u8, zig_type);
        defer self.alloc.free(decl_type);
        const default_val: []u8 = if (m.dimensions.len > 0)
            try self.defaultForArrayRef(m.type_ref, m.dimensions)
        else
            try self.defaultForTypeRef(m.type_ref);
        defer self.alloc.free(default_val);

        if (optional_presence_flag) {
            try self.ind();
            try self.print("{s}{{ var _scope = try reader.beginOptionalMember({d});\n", .{ extra, m.annotations.memberId(0) });
            try self.ind();
            try self.print("{s}defer _scope.close();\n", .{extra});
            try self.ind();
            try self.print("{s}if (_scope.present) {{\n", .{extra});
            const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
            defer self.alloc.free(inner);
            try self.ind();
            try self.print("{s}var {s}: {s} = {s};\n", .{ inner, opt_var, decl_type, default_val });
            if (self.typeOwnsHeap(m.type_ref)) {
                try self.ind();
                try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ inner, opt_var });
            }
            try self.emitOptionalValueRead(m, opt_var, out_expr, inner);
            try self.ind();
            try self.print("{s}}} else {{\n", .{extra});
            try self.ind();
            try self.print("{s}    {s} = null;\n", .{ extra, out_expr });
            try self.ind();
            try self.print("{s}}} }}\n", .{extra});
            return;
        }

        try self.ind();
        try self.print("{s}var {s}: {s} = {s};\n", .{ extra, opt_var, decl_type, default_val });
        if (self.typeOwnsHeap(m.type_ref)) {
            try self.ind();
            try self.print("{s}errdefer zidl_bindings.deinitOwned(&{s}, allocator);\n", .{ extra, opt_var });
        }
        try self.emitOptionalValueRead(m, opt_var, out_expr, extra);
    }

    /// Reads an `@external` member: its value goes into a new allocation,
    /// which `out_expr` takes once the read has succeeded. An optional one
    /// reads its presence first, unless outer framing (`present_flag` false)
    /// already said it is there.
    fn emitReadExternalMember(self: *Generator, m: ir.StructMember, out_expr: []const u8, extra: []const u8, present_flag: bool) anyerror!void {
        const optional = m.annotations.is_optional and present_flag;
        var indent = extra;
        if (optional) {
            try self.ind();
            try self.print("{s}{{ var _scope = try reader.beginOptionalMember({d});\n", .{ extra, m.annotations.memberId(0) });
            try self.ind();
            try self.print("{s}defer _scope.close();\n", .{extra});
            try self.ind();
            try self.print("{s}if (_scope.present) {{\n", .{extra});
            indent = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        }
        defer if (optional) self.alloc.free(indent);
        const member_type = try std.fmt.allocPrint(self.alloc, "@TypeOf({s})", .{out_expr});
        defer self.alloc.free(member_type);
        const pointee = try self.externalPointeeOf(member_type);
        defer self.alloc.free(pointee);
        const default_val: []u8 = if (m.dimensions.len > 0)
            try self.defaultForArrayRef(m.type_ref, m.dimensions)
        else
            try self.defaultForTypeRef(m.type_ref);
        defer self.alloc.free(default_val);
        const ext_var = try std.fmt.allocPrint(self.alloc, "_ext_{s}", .{m.name[if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |i| i + 1 else 0..]});
        defer self.alloc.free(ext_var);
        const place = try std.fmt.allocPrint(self.alloc, "{s}.*", .{ext_var});
        defer self.alloc.free(place);
        try self.ind();
        try self.print("{s}{{ const {s} = try allocator.create({s});\n", .{ indent, ext_var, pointee });
        try self.ind();
        try self.print("{s}errdefer allocator.destroy({s});\n", .{ indent, ext_var });
        try self.ind();
        try self.print("{s}{s} = {s};\n", .{ indent, place, default_val });
        if (self.typeOwnsHeap(m.type_ref)) {
            try self.ind();
            try self.print("{s}errdefer zidl_bindings.deinitOwned({s}, allocator);\n", .{ indent, ext_var });
        }
        try self.emitMemberValueRead(m, place, indent);
        try self.ind();
        try self.print("{s}{s} = {s}; }}\n", .{ indent, out_expr, ext_var });
        if (optional) {
            try self.ind();
            try self.print("{s}}} else {{\n", .{extra});
            try self.ind();
            try self.print("{s}    {s} = null;\n", .{ extra, out_expr });
            try self.ind();
            try self.print("{s}}} }}\n", .{extra});
        }
    }

    fn emitSkipMember(self: *Generator, m: ir.StructMember, extra: []const u8) anyerror!void {
        if (m.annotations.is_optional) {
            try self.ind();
            try self.print("{s}{{ var _scope = try reader.beginOptionalMember({d});\n", .{ extra, m.annotations.memberId(0) });
            try self.ind();
            try self.print("{s}defer _scope.close();\n", .{extra});
            try self.ind();
            try self.print("{s}if (reader.isXcdr2() and _scope.present) {{\n", .{extra});
            const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
            defer self.alloc.free(inner);
            if (m.dimensions.len > 0) {
                try self.emitSkipArray(m.type_ref, m.dimensions, inner, 0);
            } else {
                try self.emitSkipForTypeRef(m.type_ref, inner);
            }
            try self.ind();
            try self.print("{s}}} }}\n", .{extra});
            return;
        }

        if (m.dimensions.len > 0) {
            try self.emitSkipArray(m.type_ref, m.dimensions, extra, 0);
        } else {
            try self.emitSkipForTypeRef(m.type_ref, extra);
        }
    }

    fn emitSkipArray(self: *Generator, elem_tr: ir.TypeRef, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        const framed = depth == 0 and !isPrimitiveElement(arrayInnermost(elem_tr));
        if (framed) {
            try self.ind();
            try self.print("{s}{{\n", .{extra});
            try self.emitReaderWindow(extra, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
        }
        try self.emitSkipArrayDims(elem_tr, dims, extra, depth);
        if (framed) {
            try self.ind();
            try self.print("{s}}}\n", .{extra});
        }
    }

    fn emitSkipArrayDims(self: *Generator, elem_tr: ir.TypeRef, dims: []const u64, extra: []const u8, depth: usize) anyerror!void {
        if (dims.len == 0) {
            if (arrayTypedefOf(elem_tr)) |t| return self.emitSkipArrayDims(t.type_ref, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            try self.emitSkipForTypeRef(elem_tr, extra);
            return;
        }
        // Fixed-size primitive element with all dims known → one bulk advance.
        if (typeRefPrimWireSize(elem_tr)) |sz| {
            var total: u64 = 1;
            for (dims) |d| total *= d;
            try self.ind();
            try self.print("{s}try reader.skipPrimitives({d}, {d});\n", .{ extra, total, sz });
            return;
        }
        try self.ind();
        try self.print("{s}for (0..{d}) |_| {{\n", .{ extra, dims[0] });
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        try self.emitSkipArrayDims(elem_tr, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    fn emitSkipForTypeRef(self: *Generator, tr: ir.TypeRef, extra: []const u8) anyerror!void {
        switch (tr) {
            .base => |b| {
                const method = baseReadMethod(b);
                try self.ind();
                if (std.mem.startsWith(u8, method, "//")) {
                    try self.print("{s}@compileError(\"zidl: unsupported IDL base type in skip\");\n", .{extra});
                } else {
                    try self.print("{s}_ = try reader.{s}();\n", .{ extra, method });
                }
            },
            .string => {
                try self.ind();
                try self.print("{s}try reader.skipString();\n", .{extra});
            },
            .wstring => {
                try self.ind();
                try self.print("{s}try reader.skipWstring();\n", .{extra});
            },
            .sequence => |seq| {
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(inner);
                const n = try self.collName("_n");
                defer self.alloc.free(n);
                if (!isPrimitiveElement(seq.element.*)) {
                    try self.emitReaderWindow(inner, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
                }
                try self.ind();
                try self.print("{s}const {s} = try reader.readU32();\n", .{ inner, n });
                if (typeRefPrimWireSize(seq.element.*)) |sz| {
                    // Fixed-size primitive element → one bulk advance, no loop.
                    try self.ind();
                    try self.print("{s}try reader.skipPrimitives({s}, {d});\n", .{ inner, n, sz });
                } else {
                    try self.ind();
                    try self.print("{s}for (0..{s}) |_| {{\n", .{ inner, n });
                    const inner2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner});
                    defer self.alloc.free(inner2);
                    self.coll_depth += 1;
                    defer self.coll_depth -= 1;
                    try self.emitSkipForTypeRef(seq.element.*, inner2);
                    try self.ind();
                    try self.print("{s}}}\n", .{inner});
                }
                try self.ind();
                try self.print("{s}}}\n", .{extra});
            },
            .map => |m| {
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(inner);
                const mn = try self.collName("_mn");
                defer self.alloc.free(mn);
                if (!(isPrimitiveElement(m.key.*) and isPrimitiveElement(m.value.*))) {
                    try self.emitReaderWindow(inner, "if (reader.isXcdr2()) try reader.readMutableDheader() else null");
                }
                try self.ind();
                try self.print("{s}const {s} = try reader.readU32();\n", .{ inner, mn });
                try self.ind();
                try self.print("{s}for (0..{s}) |_| {{\n", .{ inner, mn });
                const inner2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner});
                defer self.alloc.free(inner2);
                self.coll_depth += 1;
                defer self.coll_depth -= 1;
                try self.emitSkipForTypeRef(m.key.*, inner2);
                try self.emitSkipForTypeRef(m.value.*, inner2);
                try self.ind();
                try self.print("{s}}}\n", .{inner});
                try self.ind();
                try self.print("{s}}}\n", .{extra});
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const stor = enumStorageType(e.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    try self.ind();
                    try self.print("{s}_ = try reader.{s}();\n", .{ extra, method });
                },
                .bitmask => |bm| {
                    const stor = bitmaskStorageType(bm.annotations);
                    const method = switch (stor[0]) {
                        'u' => switch (stor[1]) {
                            '8' => "readU8",
                            '1' => "readU16",
                            '3' => "readU32",
                            '6' => "readU64",
                            else => "readU32",
                        },
                        else => "readU32",
                    };
                    try self.ind();
                    try self.print("{s}_ = try reader.{s}();\n", .{ extra, method });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitSkipArray(t.type_ref, t.dimensions, extra, 0);
                    } else {
                        try self.emitSkipForTypeRef(t.type_ref, extra);
                    }
                },
                .struct_, .union_, .bitset => {
                    const zig_type = try self.typeRefToZig(tr);
                    defer self.alloc.free(zig_type);
                    try self.ind();
                    try self.print("{s}try {s}.skip(reader);\n", .{ extra, zig_type });
                },
                else => {
                    try self.ind();
                    try self.print("{s}@compileError(\"zidl: unsupported named IDL type in skip\");\n", .{extra});
                },
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}_ = try reader.readFixed({d}, {d});\n", .{ extra, fp.digits, fp.scale });
            },
        }
    }

    // ── Type-ref → Zig type string ────────────────────────────────────────────

    /// Convert a `TypeRef` to its Zig type expression string.
    /// Named types use fully-qualified dot-separated paths (e.g. `Foo.Bar.Baz`).
    /// Caller owns the returned slice.
    fn typeRefToZig(self: *Generator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToZigType(b)),
            .named => |td| self.qualNameToZig(ir.typeDeclQualifiedName(td)),
            .sequence => |seq| blk: {
                if (seq.bound) |n| {
                    const elem = try self.typeRefToZig(seq.element.*);
                    defer self.alloc.free(elem);
                    break :blk std.fmt.allocPrint(self.alloc, "zidl_cdr.BoundedArray({s}, {d})", .{ elem, n });
                }
                // Unbounded sequences use a C-compatible extern struct matching the C PSM layout.
                const buf_elem = try self.seqBufElemZig(seq.element.*);
                defer self.alloc.free(buf_elem);
                break :blk std.fmt.allocPrint(self.alloc, "extern struct {{ _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]{s} = null, _release: bool = false }}", .{buf_elem});
            },
            .string => |bound| if (bound) |n|
                std.fmt.allocPrint(self.alloc, "zidl_cdr.BoundedArray(u8, {d})", .{n})
            else
                self.alloc.dupe(u8, "[]const u8"),
            .wstring => |bound| if (bound) |n|
                std.fmt.allocPrint(self.alloc, "zidl_cdr.BoundedArray(u16, {d})", .{n})
            else
                self.alloc.dupe(u8, "[]const u16"),
            .fixed_pt => self.alloc.dupe(u8, "f64"),
            .map => |m| blk: {
                // String keys need content-based equality; use StringArrayHashMapUnmanaged.
                // All other key types use AutoArrayHashMapUnmanaged (hash/eq from key type).
                const key_is_string = switch (resolveAlias(m.key.*)) {
                    .string => |bound| bound == null,
                    else => false,
                };
                if (key_is_string) {
                    const val_s = try self.typeRefToZig(m.value.*);
                    defer self.alloc.free(val_s);
                    break :blk std.fmt.allocPrint(self.alloc, "std.StringArrayHashMapUnmanaged({s})", .{val_s});
                }
                const key_s = try self.typeRefToZig(m.key.*);
                defer self.alloc.free(key_s);
                const val_s = try self.typeRefToZig(m.value.*);
                defer self.alloc.free(val_s);
                break :blk std.fmt.allocPrint(self.alloc, "std.AutoArrayHashMapUnmanaged({s}, {s})", .{ key_s, val_s });
            },
        };
    }

    /// Convert `Foo::Bar::Baz` → `Foo.Bar.Baz`.
    /// At file level, `Foo` is always accessible, so the full dotted path is
    /// valid from anywhere in the generated file.
    fn qualNameToZig(self: *Generator, qname: []const u8) ![]u8 {
        const pfx = self.opts.type_prefix;
        if (pfx.len == 0) {
            // Fast path: no prefix.
            var out = try self.alloc.alloc(u8, qname.len);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i < qname.len) {
                if (i + 1 < qname.len and qname[i] == ':' and qname[i + 1] == ':') {
                    out[out_i] = '.';
                    out_i += 1;
                    i += 2;
                } else {
                    out[out_i] = qname[i];
                    out_i += 1;
                    i += 1;
                }
            }
            return self.alloc.realloc(out, out_i);
        }
        // With prefix: apply it to the last segment (the type name).
        // E.g. "Foo::Bar::Baz" with "DDS_" → "Foo.Bar.DDS_Baz"
        const last_sep = std.mem.lastIndexOf(u8, qname, "::");
        if (last_sep == null) {
            return std.fmt.allocPrint(self.alloc, "{s}{s}", .{ pfx, qname });
        }
        const sep = last_sep.?;
        const module_part = qname[0..sep];
        const type_name = qname[sep + 2 ..];
        var mod_buf = try self.alloc.alloc(u8, module_part.len);
        defer self.alloc.free(mod_buf);
        var wi: usize = 0;
        var ri: usize = 0;
        while (ri < module_part.len) {
            if (ri + 1 < module_part.len and module_part[ri] == ':' and module_part[ri + 1] == ':') {
                mod_buf[wi] = '.';
                wi += 1;
                ri += 2;
            } else {
                mod_buf[wi] = module_part[ri];
                wi += 1;
                ri += 1;
            }
        }
        return std.fmt.allocPrint(self.alloc, "{s}.{s}{s}", .{ mod_buf[0..wi], pfx, type_name });
    }

    // ── Default value helpers ─────────────────────────────────────────────────

    /// Return the Zig default-value expression for a scalar `TypeRef`
    /// (no array dimensions — those are handled by `defaultForArrayType`).
    fn defaultForTypeRef(self: *Generator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, switch (b) {
                .boolean => "false",
                .float, .double, .long_double => "0.0",
                .any, .object, .value_base => "undefined",
                else => "0",
            }),
            .string => |bound| if (bound != null)
                self.alloc.dupe(u8, ".{}")
            else
                self.alloc.dupe(u8, "\"\""),
            .wstring => |bound| if (bound != null)
                self.alloc.dupe(u8, ".{}")
            else
                self.alloc.dupe(u8, "&.{}"),
            .sequence => self.alloc.dupe(u8, ".{}"), // BoundedArray and extern struct both use .{}
            .named => |td| switch (td) {
                .enum_ => |e| if (e.defaultEnumerator()) |def| blk: {
                    // In a type-inferred context (struct field), .Name resolves
                    // to the default enumerator of the field's declared enum type.
                    if (self.opts.zig_idiomatic_enums) {
                        const tag = try self.idiomaticEnumTag(def.name);
                        defer self.alloc.free(tag);
                        break :blk std.fmt.allocPrint(self.alloc, ".{s}", .{tag});
                    }
                    break :blk std.fmt.allocPrint(self.alloc, ".{s}", .{def.name});
                } else self.alloc.dupe(u8, "@fromBackingInt(0)"),
                .bitmask => self.alloc.dupe(u8, "0"),
                .native, .interface => self.alloc.dupe(u8, "undefined"),
                .typedef => |t| blk: {
                    // Follow the chain: array typedefs need zeroes, scalar ones recurse.
                    if (t.dimensions.len > 0) {
                        break :blk try self.defaultForArrayRef(t.type_ref, t.dimensions);
                    } else {
                        break :blk try self.defaultForTypeRef(t.type_ref);
                    }
                },
                // struct, union (as struct), exception, bitset → zero-init struct literal
                else => self.alloc.dupe(u8, ".{}"),
            },
            .fixed_pt => self.alloc.dupe(u8, "0.0"),
            .map => self.alloc.dupe(u8, ".{}"),
        };
    }

    /// Construct each array element using its mapping default, preserving
    /// nested union active fields and aggregate member initializers.
    fn defaultForArrayRef(self: *Generator, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        if (dims.len == 0) return self.defaultForTypeRef(tr);
        switch (tr) {
            // A struct literal type: spelled again it would be another type,
            // so the element takes the one the result has.
            .sequence, .map => {
                const inner = try self.defaultForArrayRef(tr, dims[1..]);
                defer self.alloc.free(inner);
                return std.fmt.allocPrint(self.alloc, "@splat({s})", .{inner});
            },
            else => {},
        }
        const elem = try self.typeRefToZig(tr);
        defer self.alloc.free(elem);
        const inner_type = try self.makeArrayType(elem, dims[1..]);
        defer self.alloc.free(inner_type);
        const inner = try self.defaultForArrayRef(tr, dims[1..]);
        defer self.alloc.free(inner);
        return std.fmt.allocPrint(self.alloc, "@as([{d}]{s}, @splat(@as({s}, {s})))", .{ dims[0], inner_type, inner_type, inner });
    }

    // ── Array type builder ────────────────────────────────────────────────────

    /// Build a Zig array type string for IDL array dimensions.
    ///
    /// IDL `T[d0][d1]` → Zig `[d0][d1]T` (same left-to-right order).
    /// Recursively wraps: `[d0](makeArrayType(T, dims[1..]))`.
    fn makeArrayType(self: *Generator, elem_type: []const u8, dims: []const u64) anyerror![]u8 {
        if (dims.len == 0) return self.alloc.dupe(u8, elem_type);
        const inner = try self.makeArrayType(elem_type, dims[1..]);
        defer self.alloc.free(inner);
        return std.fmt.allocPrint(self.alloc, "[{d}]{s}", .{ dims[0], inner });
    }
};

// ── Static helpers ────────────────────────────────────────────────────────────

fn escapeStringLiteral(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            0 => try buf.appendSlice(alloc, "\\x00"),
            else => if (c >= 0x20 and c <= 0x7e) {
                try buf.append(alloc, c);
            } else {
                var tmp: [4]u8 = undefined;
                const hex = std.fmt.bufPrint(&tmp, "\\x{X:0>2}", .{c}) catch unreachable;
                try buf.appendSlice(alloc, hex);
            },
        }
    }
    return buf.toOwnedSlice(alloc);
}

fn baseToZigType(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "f32",
        .double => "f64",
        .long_double => "f128",
        .short => "i16",
        .long => "i32",
        .long_long => "i64",
        .unsigned_short => "u16",
        .unsigned_long => "u32",
        .unsigned_long_long => "u64",
        .char => "u8",
        .wchar => "u16",
        .boolean => "bool",
        .octet => "u8",
        .int8 => "i8",
        .uint8 => "u8",
        .int16 => "i16",
        .int32 => "i32",
        .int64 => "i64",
        .uint16 => "u16",
        .uint32 => "u32",
        .uint64 => "u64",
        .any => "*anyopaque",
        .object => "*anyopaque",
        .value_base => "*anyopaque",
    };
}

fn bitmaskStorageType(annotations: ir.EnumAnnotations) []const u8 {
    const bound = annotations.bit_bound orelse 32;
    return if (bound <= 8)
        "u8"
    else if (bound <= 16)
        "u16"
    else if (bound <= 32)
        "u32"
    else
        "u64";
}

/// An IDL name as a Zig identifier: `@"…"` when Zig reserves it, as a
/// keyword (`error`) or a primitive (`type`, `u8`), which a parameter or
/// local can't shadow.
const zigId = std.zig.fmtId;

/// All reserved words in the Zig language.  Used by `idiomaticEnumTag` to
/// detect collisions and append a trailing `_` escape.
const zig_keywords = std.StaticStringMap(void).initComptime(.{
    .{ "addrspace", {} },   .{ "align", {} },          .{ "allowzero", {} },
    .{ "and", {} },         .{ "anyframe", {} },       .{ "anytype", {} },
    .{ "asm", {} },         .{ "async", {} },          .{ "await", {} },
    .{ "break", {} },       .{ "callconv", {} },       .{ "catch", {} },
    .{ "comptime", {} },    .{ "const", {} },          .{ "continue", {} },
    .{ "defer", {} },       .{ "else", {} },           .{ "enum", {} },
    .{ "errdefer", {} },    .{ "error", {} },          .{ "export", {} },
    .{ "extern", {} },      .{ "false", {} },          .{ "fn", {} },
    .{ "for", {} },         .{ "if", {} },             .{ "inline", {} },
    .{ "linksection", {} }, .{ "noalias", {} },        .{ "noinline", {} },
    .{ "nosuspend", {} },   .{ "null", {} },           .{ "opaque", {} },
    .{ "or", {} },          .{ "orelse", {} },         .{ "packed", {} },
    .{ "pub", {} },         .{ "resume", {} },         .{ "return", {} },
    .{ "struct", {} },      .{ "suspend", {} },        .{ "switch", {} },
    .{ "test", {} },        .{ "threadlocal", {} },    .{ "true", {} },
    .{ "try", {} },         .{ "undefined", {} },      .{ "union", {} },
    .{ "unreachable", {} }, .{ "usingnamespace", {} }, .{ "var", {} },
    .{ "volatile", {} },    .{ "while", {} },
});

fn enumStorageType(annotations: ir.EnumAnnotations) []const u8 {
    const bound = annotations.bit_bound orelse 32;
    return if (bound <= 8)
        "u8"
    else if (bound <= 16)
        "u16"
    else if (bound <= 32)
        "u32"
    else
        "u64";
}

fn baseWriteMethod(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "writeBool",
        .octet, .uint8 => "writeU8",
        .char => "writeChar",
        .wchar => "writeWchar",
        .int8 => "writeI8",
        .short, .int16 => "writeI16",
        .long, .int32 => "writeI32",
        .long_long, .int64 => "writeI64",
        .unsigned_short, .uint16 => "writeU16",
        .unsigned_long, .uint32 => "writeU32",
        .unsigned_long_long, .uint64 => "writeU64",
        .float => "writeF32",
        .double => "writeF64",
        .long_double => "writeF128",
        .any, .object, .value_base => "// unsupported",
    };
}

/// Fixed wire size (bytes) of a base type, or null for variable-size /
/// unsupported. Used to turn a per-element skip loop into one `skipPrimitives`
/// advance.
fn baseWireSize(b: ast.BaseTypeSpec) ?usize {
    return switch (b) {
        .boolean, .octet, .uint8, .char, .int8 => 1,
        .wchar, .short, .int16, .unsigned_short, .uint16 => 2,
        .long, .int32, .unsigned_long, .uint32, .float => 4,
        .long_long, .int64, .unsigned_long_long, .uint64, .double => 8,
        .long_double => 16,
        .any, .object, .value_base => null,
    };
}

/// Wire size of a type that skips as a flat run of fixed-size elements
/// (base primitive, or an enum/bitmask by its storage width), else null.
fn typeRefPrimWireSize(tr: ir.TypeRef) ?usize {
    return switch (tr) {
        .base => |b| baseWireSize(b),
        .named => |td| switch (td) {
            .enum_ => |e| storageWidth(enumStorageType(e.annotations)),
            .bitmask => |bm| storageWidth(bitmaskStorageType(bm.annotations)),
            else => null,
        },
        else => null,
    };
}

fn storageWidth(stor: []const u8) ?usize {
    if (std.mem.endsWith(u8, stor, "8")) return 1;
    if (std.mem.endsWith(u8, stor, "16")) return 2;
    if (std.mem.endsWith(u8, stor, "32")) return 4;
    if (std.mem.endsWith(u8, stor, "64")) return 8;
    return 4;
}

fn baseReadMethod(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "readBool",
        .octet, .uint8 => "readU8",
        .char => "readChar",
        .wchar => "readWchar",
        .int8 => "readI8",
        .short, .int16 => "readI16",
        .long, .int32 => "readI32",
        .long_long, .int64 => "readI64",
        .unsigned_short, .uint16 => "readU16",
        .unsigned_long, .uint32 => "readU32",
        .unsigned_long_long, .uint64 => "readU64",
        .float => "readF32",
        .double => "readF64",
        .long_double => "readF128",
        .any, .object, .value_base => "// unsupported",
    };
}

/// Returns true if deserializing this type may need an allocator
/// (unbounded strings, wstrings, or sequences; or any named struct/exception
/// which may transitively need one).
/// Returns true if a union case is the `default:` arm.
fn isDefaultUnionCase(cas: ir.UnionCase) bool {
    if (cas.labels.len == 0) return true;
    for (cas.labels) |lbl| {
        if (lbl == .default) return true;
    }
    return false;
}

/// Determine the EMHEADER LC value (0–3) for a fixed-size scalar type.
/// Returns null if the member requires LC=4 (NEXTINT) — i.e. variable-length
/// or complex (string, sequence, array, struct, union, typedef, etc.).
/// `lc` for `beginMember`: the member's fixed-size length code, or null.
fn lcLiteral(lc: ?u2) []const u8 {
    return if (lc) |code| switch (code) {
        0 => "0",
        1 => "1",
        2 => "2",
        3 => "3",
    } else "null";
}

fn lcForTypeRef(type_ref: ir.TypeRef, dimensions: []const u64) ?u2 {
    if (dimensions.len > 0) return null;
    return switch (type_ref) {
        .base => |b| switch (b) {
            .boolean, .octet, .char, .int8, .uint8 => 0,
            .short, .int16, .unsigned_short, .uint16, .wchar => 1,
            .long, .int32, .unsigned_long, .uint32, .float => 2,
            .long_long, .int64, .unsigned_long_long, .uint64, .double => 3,
            // long_double is 16 bytes — no matching LC; use LC=4.
            else => null,
        },
        .named => |td| switch (td) {
            .enum_ => |e| cdr_skip.enumLengthCode(e.annotations.bit_bound),
            // Everything else (struct, union, bitmask, bitset, typedef, …) → LC=4.
            else => null,
        },
        // string, wstring, sequence, map, fixed_pt — all variable / complex.
        else => null,
    };
}

/// Resolved XTypes ID; index supports manually constructed IR.
fn memberIdAt(m: ir.StructMember, idx: usize) u32 {
    return m.annotations.memberId(@intCast(idx));
}

/// Whether decoding struct member or union case `m` takes the allocator: an
/// external one always allocates its value.
fn memberNeedsAllocator(m: anytype) bool {
    return m.annotations.is_external or m.annotations.try_construct == .use_default or
        typeRefNeedsAllocator(m.type_ref) or typeRefContainsUseDefault(m.type_ref);
}

/// Whether reading `tr` takes a USE_DEFAULT read (`emitContainedRead`),
/// which passes the allocator: a sequence's element or a map's value with
/// `@try_construct(USE_DEFAULT)`, at any depth.
fn typeRefContainsUseDefault(tr: ir.TypeRef) bool {
    return switch (tr) {
        .sequence => |seq| seq.element_try_construct == .use_default or typeRefContainsUseDefault(seq.element.*),
        .map => |m| m.value_try_construct == .use_default or typeRefContainsUseDefault(m.value.*),
        .named => |td| switch (td) {
            .typedef => |t| typeRefContainsUseDefault(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn typeRefNeedsAllocator(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |bound| bound == null,
        .map => true,
        .wstring => true, // readWstring always allocates, even for bounded wstring
        // Bounded storage does not allocate, but its element decoder may
        // forward allocator. Match emitSequenceElementRead's supported shapes.
        .sequence => |seq| seq.bound == null or sequenceElementUsesAllocator(seq.element.*),
        .named => |td| switch (td) {
            // The nested deserializeInto signature takes an allocator even
            // for a bitset, whose codec never allocates.
            .struct_, .union_, .exception, .bitset => true,
            .typedef => |t| typeRefNeedsAllocator(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn sequenceElementUsesAllocator(tr: ir.TypeRef) bool {
    return switch (tr) {
        .wstring => true, // Even bounded wide values use a temporary read buffer.
        .sequence => |seq| seq.bound == null or sequenceElementUsesAllocator(seq.element.*),
        .named => |td| switch (td) {
            .enum_, .bitmask => false,
            .typedef => |t| if (t.dimensions.len == 0) sequenceElementUsesAllocator(t.type_ref) else typeRefNeedsAllocator(t.type_ref),
            else => true,
        },
        else => false,
    };
}

/// Returns true if `tr` maps to a C-ABI-compatible Zig type — one that may
/// legally appear as a field in an `extern struct`.
///
/// The key cases:
///   - Unbounded sequence → anonymous `extern struct { _maximum, _length, _buffer, _release }` — yes.
///   - Bounded sequence   → `zidl_cdr.BoundedArray(T, N)` — no (Zig runtime type).
///   - Unbounded string   → `[]const u8` (fat slice) — no.
///   - Bounded string     → `zidl_cdr.BoundedArray(u8, N)` — no.
///   - Named struct       → yes iff `structIsCExternCompatible`.
fn typeRefIsCExternCompatible(tr: ir.TypeRef) bool {
    return switch (tr) {
        .base => |b| b != .long_double, // long_double is 16-byte in Zig, 10-byte in C x86-64
        .string => false,
        .wstring => false, // wchar_t width is platform-dependent
        .sequence => |seq| seq.bound == null, // unbounded → extern struct; bounded → BoundedArray
        .fixed_pt => false, // emitted as f64; not a proper C fixed-point type
        .map => false,
        .named => |td| switch (td) {
            .enum_ => true,
            .bitmask => true,
            .bitset => false, // A packed struct with inferred backing cannot be an extern field.
            .struct_ => |s| structIsCExternCompatible(s),
            .exception => |e| blk: {
                for (e.members) |m| {
                    if (!typeRefIsCExternCompatible(m.type_ref)) break :blk false;
                }
                break :blk true;
            },
            .typedef => |t| typeRefIsCExternCompatible(t.type_ref),
            else => false, // interface, union, native
        },
    };
}

/// Returns true if every field of `s` is C-ABI compatible, meaning the struct
/// may be emitted as `extern struct` with a formally guaranteed memory layout.
fn structIsCExternCompatible(s: *const ir.Struct) bool {
    return memo.of(structIsCExternCompatibleUncached, s);
}

fn structIsCExternCompatibleUncached(s: *const ir.Struct) bool {
    if (s.base != null) return false; // inheritance adds a _base field with uncertain layout
    for (s.members) |m| {
        if (m.annotations.is_optional) return false; // @optional adds a companion bool field
        if (m.annotations.is_external) return false; // a Zig pointer, the C mapping's own
        if (!typeRefIsCExternCompatible(m.type_ref)) return false;
    }
    return true;
}

/// An unbounded `string` (a C string in C-PSM sequence buffers); bounded
/// strings are inline `BoundedArray`s.
fn isUnboundedString(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |b| b == null,
        else => false,
    };
}

/// The C character type of a string or wide string, as the C ABI holds it:
/// `u8` for `char`, `u16` for `uint16_t`. Null for any other type.
fn cApiStrChar(tr: ir.TypeRef) ?[]const u8 {
    return switch (tr) {
        .string => "u8",
        .wstring => "u16",
        else => null,
    };
}

/// An unbounded string or wide string: `char *` or `uint16_t *` in C.
fn isUnboundedCApiStr(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string, .wstring => |b| b == null,
        else => false,
    };
}

/// A bounded string or wide string: held inline in C, `char[N + 1]` or
/// `uint16_t[N + 1]`.
fn isBoundedCApiStr(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string, .wstring => |b| b != null,
        else => false,
    };
}

/// Follow dimension-less typedefs to the aliased type. Stops at an array
/// typedef, which is a distinct (array) type.
fn resolveAlias(tr: ir.TypeRef) ir.TypeRef {
    var t = tr;
    while (true) {
        switch (t) {
            .named => |td| switch (td) {
                .typedef => |td2| if (td2.dimensions.len == 0) {
                    t = td2.type_ref;
                    continue;
                },
                else => {},
            },
            else => {},
        }
        return t;
    }
}

/// The array typedef `tr` names (through dimension-less aliases), if any.
fn arrayTypedefOf(tr: ir.TypeRef) ?*const ir.Typedef {
    return switch (resolveAlias(tr)) {
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len > 0) t else null,
            else => null,
        },
        else => null,
    };
}

/// Innermost element of an array: XCDR flattens array typedefs used as array
/// elements into the enclosing array's dimensions.
fn arrayInnermost(tr: ir.TypeRef) ir.TypeRef {
    var t = tr;
    while (arrayTypedefOf(t)) |td| t = td.type_ref;
    return resolveAlias(t);
}

/// XCDR2 prefixes a sequence, array or map with a DHEADER unless its element
/// type is primitive: integers, floating point, boolean, char/octet and wchar.
/// Enums, bitmasks, strings, aggregates and collections all get one.
fn isPrimitiveElement(tr: ir.TypeRef) bool {
    return resolveAlias(tr) == .base;
}

const SequenceRef = @FieldType(ir.TypeRef, "sequence");

/// The sequence `tr` denotes, directly or through typedefs without array
/// dimensions, or null if it is not a sequence.
/// An anonymous unbounded sequence: a method-less `extern struct` literal,
/// a type of its own wherever it is written.
fn isAnonymousUnboundedSequence(tr: ir.TypeRef) bool {
    return tr == .sequence and tr.sequence.bound == null;
}

fn resolvedSequence(tr: ir.TypeRef) ?SequenceRef {
    return switch (tr) {
        .sequence => |seq| seq,
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len == 0) resolvedSequence(t.type_ref) else null,
            else => null,
        },
        else => null,
    };
}

/// Returns true if the type ref is an unbounded sequence (anonymous or via typedef),
/// or a named struct that transitively contains one — i.e., whether a `deinit`
/// helper can clean up heap memory allocated by `deserializeInto`.
/// String fields (`[]const u8`) are excluded: they have no `_release` guard so
/// we cannot distinguish allocated from static-literal storage here.
fn typeRefNeedsSeqDeinit(tr: ir.TypeRef) bool {
    return switch (tr) {
        .sequence => |seq| seq.bound == null,
        .named => |td| switch (td) {
            .typedef => |t| typeRefNeedsSeqDeinit(t.type_ref),
            .struct_ => |s| structNeedsSeqDeinit(s),
            .union_ => |u| unionNeedsSeqDeinit(u),
            else => false,
        },
        else => false,
    };
}

fn structNeedsSeqDeinit(s: *const ir.Struct) bool {
    return memo.of(structNeedsSeqDeinitUncached, s);
}

fn structNeedsSeqDeinitUncached(s: *const ir.Struct) bool {
    if (s.base) |base| switch (base) {
        .struct_ => |bs| if (structNeedsSeqDeinit(bs)) return true,
        else => {},
    };
    for (s.members) |m| {
        if (m.annotations.is_external or typeRefNeedsSeqDeinit(m.type_ref)) return true;
    }
    return false;
}

/// Union analog of `structNeedsSeqDeinit`: true if any case's type recursively
/// contains an unbounded sequence. A struct whose only heap-owning content is
/// a union member (rather than a sequence field of its own) previously fell
/// through `typeRefNeedsSeqDeinit`'s `.named` switch unhandled -- the union
/// case never counted toward the struct's own `structNeedsCleanup`, so
/// neither the struct's `deinit()`/`clone()` were generated at all, nor (even
/// where they were, for unrelated reasons) did they ever call into the
/// union's own cleanup.
fn unionNeedsSeqDeinit(u: *const ir.Union) bool {
    return memo.of(unionNeedsSeqDeinitUncached, u);
}

fn unionNeedsSeqDeinitUncached(u: *const ir.Union) bool {
    for (u.cases) |cas| {
        if (cas.annotations.is_external or typeRefNeedsSeqDeinit(cas.type_ref)) return true;
    }
    return false;
}

/// True if `t` (not through any further typedef with its own array dimensions)
/// ultimately resolves to a plain unbounded string — i.e. whether a field of
/// this typedef needs the same direct free/dupe handling as a bare `string`
/// field, rather than delegating to a `.deinit()`/`.clone()` a type alias for
/// `[]const u8` doesn't have. Shared by `typeRefHasUnboundedString` and the
/// three `emitFieldSeq*` generators so they can't independently drift on it.
fn typedefTargetsPlainString(t: *const ir.Typedef) bool {
    if (t.dimensions.len > 0) return false;
    return switch (Generator.resolveTomlTypeRef(t.type_ref)) {
        .string => |bound| bound == null,
        else => false,
    };
}

/// Returns true for a direct unbounded-`string` field, a named struct that
/// transitively contains one, or a `typedef` (through any chain) resolving to
/// *either* of those — the string-field analog of `typeRefNeedsSeqDeinit`
/// (see `Generator.memberNeedsCleanup`, which combines both and additionally
/// guards the direct-string case against an unsafe-to-free `@default`).
/// Recurses on the typedef's own target rather than delegating to
/// `typedefTargetsPlainString` (which only recognizes the plain-string case,
/// exactly right for its own narrow purpose of choosing inline-free/dupe vs.
/// delegate-to-.deinit() code shape in the `emitFieldSeq*` generators, but
/// wrong here: a `typedef SomeStruct Foo;` where `SomeStruct` itself owns an
/// unbounded string needs cleanup too, via delegation, same as a direct
/// `struct_` field — this function only answers "does it need cleanup at all,"
/// not "how.")
fn typeRefHasUnboundedString(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |bound| bound == null,
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len == 0) typeRefHasUnboundedString(t.type_ref) else false,
            .struct_ => |s| structHasUnboundedString(s),
            .union_ => |u| unionHasUnboundedString(u),
            else => false,
        },
        else => false,
    };
}

fn structHasUnboundedString(s: *const ir.Struct) bool {
    return memo.of(structHasUnboundedStringUncached, s);
}

fn structHasUnboundedStringUncached(s: *const ir.Struct) bool {
    for (s.members) |m| {
        // A pointer: what it points at is not held here.
        if (m.annotations.is_external) continue;
        if (typeRefHasUnboundedString(m.type_ref)) return true;
    }
    return false;
}

/// Whether `s`'s Zig layout differs from the C header's, so it crosses the C
/// ABI through a mirror: an unbounded string (a slice here, `char *` there),
/// an `@optional` member (`?T` here, a `_present` bit there), a `long double`,
/// a union (no Zig union has C's layout), or an empty struct (C's has a
/// placeholder byte), in it, in a member's type, or in a sequence's elements,
/// transitively.
fn structCApiLayoutDiffers(s: *const ir.Struct) bool {
    var walk: CLayoutWalk = .{};
    return walk.structDiffers(s);
}

/// The types `structCApiLayoutDiffers` has visited: one reached again, through
/// a sequence of itself, adds nothing new.
const CApiConversion = enum { from, to, free };

const CLayoutWalk = struct {
    seen: [512]usize = undefined,
    len: usize = 0,

    /// False when `p` was visited before. A walk too large to track gives a
    /// mirror, which is never laid out wrong, only needless.
    fn first(self: *CLayoutWalk, p: *const anyopaque) error{Overflow}!bool {
        const addr = @intFromPtr(p);
        for (self.seen[0..self.len]) |q| if (q == addr) return false;
        if (self.len == self.seen.len) return error.Overflow;
        self.seen[self.len] = addr;
        self.len += 1;
        return true;
    }

    fn structDiffers(self: *CLayoutWalk, s: *const ir.Struct) bool {
        if (!(self.first(s) catch return true)) return false;
        // C gives an empty struct a placeholder byte; Zig's is zero-sized.
        if (s.base == null and s.members.len == 0) return true;
        if (s.base) |base| if (self.typeDiffers(.{ .named = base })) return true;
        for (s.members) |m| {
            // A Zig pointer to the native value: C points at its C value,
            // and a struct holding one isn't `extern` here.
            if (m.annotations.is_external) return true;
            if (m.annotations.is_optional) return true;
            if (self.typeDiffers(m.type_ref)) return true;
        }
        return false;
    }

    /// A member's (or an array element's) type.
    fn typeDiffers(self: *CLayoutWalk, tr: ir.TypeRef) bool {
        return switch (tr) {
            // C holds a bounded string inline as `char[N + 1]` (a wide one as
            // `uint16_t[N + 1]`), and a bounded sequence as an unbounded one
            // is; Zig as a `BoundedArray`. An unbounded one is a pointer in C
            // and a slice in Zig.
            .string, .wstring => true,
            .base => |b| b == .long_double,
            .sequence => |seq| seq.bound != null or self.elementDiffers(seq.element.*),
            // A hash map in Zig; C holds a sequence of key/value entries.
            .map => true,
            .named => |td| switch (td) {
                .struct_ => |s| self.structDiffers(s),
                .union_ => true,
                .typedef => |t| self.typeDiffers(t.type_ref),
                // A fat pointer in Zig; C holds the entity's handle.
                .interface => |iface| !Generator.isCallbackInterface(iface),
                else => false,
            },
            else => false,
        };
    }

    /// A sequence's element type: an unbounded string (or wide string) is
    /// already a C one there.
    fn elementDiffers(self: *CLayoutWalk, tr: ir.TypeRef) bool {
        return switch (tr) {
            .string, .wstring => |bound| bound != null,
            .named => |td| switch (td) {
                .typedef => |t| if (t.dimensions.len == 0) self.elementDiffers(t.type_ref) else self.typeDiffers(t.type_ref),
                else => self.typeDiffers(tr),
            },
            else => self.typeDiffers(tr),
        };
    }
};

/// The entity interface `tr` names, through typedefs: C holds its handle.
fn entityInterfaceOf(tr: ir.TypeRef) ?*const ir.Interface {
    return switch (resolveAlias(tr)) {
        .named => |td| switch (td) {
            .interface => |iface| if (!Generator.isCallbackInterface(iface)) iface else null,
            else => null,
        },
        else => null,
    };
}

/// An unbounded sequence of entity interfaces: C holds their handles.
fn handleSequence(tr: ir.TypeRef) bool {
    const seq = resolvedSequence(tr) orelse return false;
    return seq.bound == null and entityInterfaceOf(seq.element.*) != null;
}

/// Whether a value of `tr` holds an entity interface anywhere: its
/// mirror's `FromCAbi` takes the provider (`comptime P: type`), whose nil
/// a NULL handle becomes, as for a NULL parameter.
fn cApiHoldsInterface(tr: ir.TypeRef) bool {
    var walk: CAbiInterfaceWalk = .{};
    return walk.holds(tr);
}

const CAbiInterfaceWalk = struct {
    seen: [512]usize = undefined,
    len: usize = 0,

    fn holds(self: *CAbiInterfaceWalk, tr: ir.TypeRef) bool {
        return switch (tr) {
            .sequence => |seq| self.holds(seq.element.*),
            .map => |m| self.holds(m.key.*) or self.holds(m.value.*),
            .named => |td| switch (td) {
                .interface => |iface| !Generator.isCallbackInterface(iface),
                .typedef => |t| self.holds(t.type_ref),
                .struct_ => |s| blk: {
                    if (!self.first(s)) break :blk false;
                    if (s.base) |b| if (self.holds(.{ .named = b })) break :blk true;
                    for (s.members) |m| if (self.holds(m.type_ref)) break :blk true;
                    break :blk false;
                },
                .union_ => |u| blk: {
                    if (!self.first(u)) break :blk false;
                    for (u.cases) |cas| if (self.holds(cas.type_ref)) break :blk true;
                    break :blk false;
                },
                else => false,
            },
            else => false,
        };
    }

    /// False when `p` was visited before, or the walk is too large to
    /// track (the generated code then fails to compile, rather than
    /// converting wrongly).
    fn first(self: *CAbiInterfaceWalk, p: *const anyopaque) bool {
        const addr = @intFromPtr(p);
        for (self.seen[0..self.len]) |q| if (q == addr) return false;
        if (self.len == self.seen.len) return false;
        self.seen[self.len] = addr;
        self.len += 1;
        return true;
    }
};

fn isBinary128Scalar(tr: ir.TypeRef) bool {
    const resolved = resolveAlias(tr);
    return resolved == .base and resolved.base == .long_double;
}

fn binary128Sequence(tr: ir.TypeRef) ?SequenceRef {
    const seq = resolvedSequence(tr) orelse return null;
    return if (isBinary128Scalar(seq.element.*)) seq else null;
}

fn namedBinary128Sequence(tr: ir.TypeRef) ?SequenceRef {
    if (tr != .named) return null;
    return binary128Sequence(tr);
}

fn structHasBinary128Sequence(s: *const ir.Struct) bool {
    return memo.of(structHasBinary128SequenceUncached, s);
}

fn structHasBinary128SequenceUncached(s: *const ir.Struct) bool {
    for (s.members) |m| {
        if (m.annotations.is_external) continue;
        if (binary128Sequence(m.type_ref) != null) return true;
        const resolved = resolveAlias(m.type_ref);
        if (resolved == .named and resolved.named == .struct_ and structHasBinary128Sequence(resolved.named.struct_)) return true;
    }
    return false;
}

fn structHasBinary128(s: *const ir.Struct) bool {
    return memo.of(structHasBinary128Uncached, s);
}

fn structHasBinary128Uncached(s: *const ir.Struct) bool {
    for (s.members) |m| {
        if (m.annotations.is_external) continue;
        if (isBinary128Scalar(m.type_ref) or
            @import("codec_validation.zig").isBinary128Array(m.type_ref, m.dimensions.len != 0)) return true;
        const resolved = resolveAlias(m.type_ref);
        if (resolved == .named and resolved.named == .struct_ and structHasBinary128(resolved.named.struct_)) return true;
    }
    return false;
}

fn structHasOptionalDeep(s: *const ir.Struct) bool {
    return memo.of(structHasOptionalDeepUncached, s);
}

fn structHasOptionalDeepUncached(s: *const ir.Struct) bool {
    for (s.members) |m| {
        if (m.annotations.is_optional) return true;
        if (m.annotations.is_external) continue;
        // An array member's type is its element's.
        switch (resolveAlias(m.type_ref)) {
            .named => |td| switch (td) {
                .struct_ => |inner| if (structHasOptionalDeep(inner)) return true,
                else => {},
            },
            else => {},
        }
    }
    return false;
}

/// Union analog of `structHasUnboundedString` -- see `unionNeedsSeqDeinit`.
fn unionHasUnboundedString(u: *const ir.Union) bool {
    return memo.of(unionHasUnboundedStringUncached, u);
}

fn unionHasUnboundedStringUncached(u: *const ir.Union) bool {
    for (u.cases) |cas| {
        if (cas.annotations.is_external) continue;
        if (typeRefHasUnboundedString(cas.type_ref)) return true;
    }
    return false;
}

/// True if `tr` is *itself* a plain unbounded string, or a typedef (through
/// any chain) resolving to one — as opposed to a named struct that merely
/// *contains* one somewhere inside (which delegates to that struct's own
/// `.deinit()`/`.clone()`, safely, regardless of this function). Distinguishes
/// the one shape whose own `@default` annotation (see
/// `memberHasNonEmptyStringDefault`) needs checking before treating it as
/// safe to free unconditionally.
fn typeRefIsDirectPlainString(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |bound| bound == null,
        .named => |td| switch (td) {
            .typedef => |t| typedefTargetsPlainString(t),
            else => false,
        },
        else => false,
    };
}

/// True if `m` has an explicit `@default("...")` with non-empty content.
fn memberHasNonEmptyStringDefault(m: ir.StructMember) bool {
    const dv = m.annotations.default_value orelse return false;
    return switch (dv) {
        .string => |s| s.len > 0,
        else => false,
    };
}

/// Union-case analog of `memberHasNonEmptyStringDefault`.
fn caseHasNonEmptyStringDefault(cas: ir.UnionCase) bool {
    const dv = cas.annotations.default_value orelse return false;
    return switch (dv) {
        .string => |s| s.len > 0,
        else => false,
    };
}

fn typeDeclHasKey(td: ir.TypeDecl) bool {
    return switch (td) {
        .struct_ => |s| structHasKey(s),
        .exception => |e| blk: {
            for (e.members) |m| {
                if (m.annotations.is_key) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn structHasKey(s: *const ir.Struct) bool {
    return memo.of(structHasKeyUncached, s);
}

fn structHasKeyUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        if (typeDeclHasKey(base)) return true;
    }
    for (s.members) |m| {
        if (m.annotations.is_key) return true;
    }
    return false;
}

fn structKeyNeedsAllocator(s: *const ir.Struct) bool {
    return memo.of(structKeyNeedsAllocatorUncached, s);
}

fn structKeyNeedsAllocatorUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        if (typeDeclHasKey(base)) return true; // conservatively assume base key members may need allocator
    }
    for (s.members) |m| {
        if (m.annotations.is_key and memberNeedsAllocator(m)) return true;
    }
    return false;
}

/// True if `iface` (a `@callback interface`) has at least one operation, own
/// or inherited. Mirrors `collectInterfaceMembers`'s recursion without needing
/// an allocator — this is only ever used for a non-emptiness check.
fn callbackInterfaceHasOperations(iface: *const ir.Interface) bool {
    if (iface.operations.len > 0) return true;
    for (iface.bases) |base| {
        if (base == .interface and callbackInterfaceHasOperations(base.interface)) return true;
    }
    return false;
}

/// True if `items` contains a `@callback interface` with at least one
/// (possibly inherited) operation. `emitInterface` only emits
/// `emitZigListenerHelpers` — the idiomatic Zig helper pair, whose thunks call
/// `zidl_bindings.unboxAs`/`zidl_bindings.boxEntity` for any entity-interface-typed
/// parameter — in that same case, so this is the matching condition for
/// whether the generated file needs the binding-support imports. Without this, a file
/// whose only callback interface happens to be the first one generated for
/// that module (no prior typesupport/pl_cdr/c-api need to trigger the import
/// some other way) otherwise lacks the binding support module.
fn itemsHaveCallbackInterfaceOperations(items: []const ir.ModuleItem) bool {
    for (items) |item| {
        switch (item) {
            .type_decl => |td| switch (td) {
                .interface => |iface| if (interface.isCallbackInterface(iface) and callbackInterfaceHasOperations(iface)) return true,
                else => {},
            },
            .module => |m| if (itemsHaveCallbackInterfaceOperations(m.items)) return true,
            else => {},
        }
    }
    return false;
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

/// Parse `source`, analyse, build IR, generate Zig source into a returned buffer.
/// Caller must call `.deinit(testing.allocator)` on the returned ArrayList.
fn testGen(source: []const u8, stem: []const u8) !std.ArrayList(u8) {
    return testGenOpts(source, stem, .{});
}

fn testGenOpts(source: []const u8, stem: []const u8, extra_opts: struct {
    diagnostic: ?*std.Io.Writer = null,
    no_typesupport: bool = false,
    no_typeobject_support: bool = false,
    generate_interfaces: bool = false,
    type_prefix: []const u8 = "",
    pl_cdr: bool = false,
    zig_generate_c_api: bool = false,
    zig_generate_c_api_cdr_allocator: bool = false,
    zig_provider_module: []const u8 = "",
    zig_idiomatic_enums: bool = false,
    zig_generate_toml_config: bool = false,
    zig_generate_authoring: bool = false,
    generate_views: bool = false,
    /// Module names to inject as if they came from `import "file.idl";` directives.
    imports: []const []const u8 = &.{},
}) !std.ArrayList(u8) {
    const alloc = testing.allocator;

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();

    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();

    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);

    var ir_spec = try ir.build(alloc, &spec, az.global_scope, extra_opts.imports);
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    const opts = interface.Options{
        .input_stem = stem,
        .diagnostic = extra_opts.diagnostic,
        .no_typesupport = extra_opts.no_typesupport,
        .no_typeobject_support = extra_opts.no_typeobject_support,
        .generate_interfaces = extra_opts.generate_interfaces,
        .type_prefix = extra_opts.type_prefix,
        .pl_cdr = extra_opts.pl_cdr,
        .generate_views = extra_opts.generate_views,
        .zig_generate_c_api = extra_opts.zig_generate_c_api,
        .zig_generate_c_api_cdr_allocator = extra_opts.zig_generate_c_api_cdr_allocator,
        .zig_provider_module = extra_opts.zig_provider_module,
        .zig_idiomatic_enums = extra_opts.zig_idiomatic_enums,
        .zig_generate_toml_config = extra_opts.zig_generate_toml_config,
        .zig_generate_authoring = extra_opts.zig_generate_authoring,
    };
    try generateFile(alloc, &ir_spec, opts, &out);
    return out;
}

test "zig_backend: declaration collisions identify the owner and keep specialized errors" {
    var detail: std.Io.Writer.Allocating = .init(testing.allocator);
    defer detail.deinit();
    try testing.expectError(error.GeneratedNameCollision, testGenOpts(
        "module clash { struct MaskName { long KEY_FIELD_MASK; }; };",
        "sample",
        .{ .diagnostic = &detail.writer },
    ));
    try testing.expect(has(detail.written(), "Zig: clash::MaskName.KEY_FIELD_MASK"));
    try testing.expect(has(detail.written(), "Rename the IDL member"));
    try testing.expectError(error.GeneratedNameCollision, testGen("struct S { long _default; };", "s"));
    try testing.expectError(error.GeneratedNameCollision, testGen("struct S { string x; long clone; };", "s"));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("struct S { string x; long deinit; };", "s", .{ .no_typesupport = true }));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("struct S { long commit; };", "s", .{ .generate_views = true }));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("struct S { long deinit; };", "s", .{ .generate_views = true }));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("struct S { long applyToml; };", "s", .{ .zig_generate_toml_config = true }));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("@mutable struct S { long serializePlCdr; };", "s", .{ .no_typesupport = true, .pl_cdr = true }));
    try testing.expectError(error.GeneratedNameCollision, testGenOpts("struct S { long serialize; };", "s", .{ .no_typesupport = true, .pl_cdr = true }));
    try testing.expectError(error.GeneratedNameCollision, testGen("struct B {long x;}; struct D : B { long KEY_FIELD_MASK; };", "s"));
    try testing.expectError(error.GeneratedNameCollision, testGen("struct S { @key long k; long projectKeyFromCdr; };", "s"));
    try testing.expectError(error.GeneratedNameCollision, testGen("struct S { @key long k; long KEY_HASH_FORCE_MD5; };", "s"));
}

test "zig_backend: names of omitted declarations remain legal" {
    var out = try testGenOpts("struct S { long serialize; long type_object; long KEY_FIELD_MASK; };", "s", .{ .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "KEY_FIELD_MASK: i32"));
    var plain = try testGen(
        \\struct S { long clone; long deinit; long View; long Builder; long commit; long computeKeyHash; long decodeToml; long applyToml; };
        \\@mutable struct M { @key long id; long fieldIndex; long projectKeyFromCdr; long serializePlCdr; };
        \\@nested struct N { long deserializeSelected; };
    , "s");
    defer plain.deinit(testing.allocator);
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "zig_backend: file header" {
    var out = try testGen("struct Dummy { long x; };", "types");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "Generated by zidl from types.idl"));
    try testing.expect(has(s, "const std = @import(\"std\");"));
}

test "zig_backend: simple struct" {
    var out = try testGen("struct Point { long x; long y; };", "point");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Point = extern struct {"));
    try testing.expect(has(s, "x: i32 = 0,"));
    try testing.expect(has(s, "y: i32 = 0,"));
    try testing.expect(has(s, "}; // Point"));
}

test "zig_backend: struct in module" {
    var out = try testGen(
        \\module Sensor { struct Reading { double value; }; };
    , "sensor");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Sensor = struct {"));
    try testing.expect(has(s, "pub const Reading = extern struct {"));
    try testing.expect(has(s, "value: f64 = 0.0,"));
    try testing.expect(has(s, "}; // Sensor"));
}

test "zig_backend: nested module" {
    var out = try testGen(
        \\module A { module B { struct C { long x; }; }; };
    , "nested");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const A = struct {"));
    try testing.expect(has(s, "pub const B = struct {"));
    try testing.expect(has(s, "pub const C = extern struct {"));
}

test "zig_backend: primitive type mapping" {
    var out = try testGen(
        \\struct Prims {
        \\  short a; long b; long long c;
        \\  unsigned short d; unsigned long e; unsigned long long f;
        \\  float g; double h; boolean i; octet j; char k; wchar l;
        \\};
    , "prims");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "a: i16 = 0,"));
    try testing.expect(has(s, "b: i32 = 0,"));
    try testing.expect(has(s, "c: i64 = 0,"));
    try testing.expect(has(s, "d: u16 = 0,"));
    try testing.expect(has(s, "e: u32 = 0,"));
    try testing.expect(has(s, "f: u64 = 0,"));
    try testing.expect(has(s, "g: f32 = 0.0,"));
    try testing.expect(has(s, "h: f64 = 0.0,"));
    try testing.expect(has(s, "i: bool = false,"));
    try testing.expect(has(s, "j: u8 = 0,"));
    try testing.expect(has(s, "k: u8 = 0,"));
    try testing.expect(has(s, "l: u16 = 0,"));
}

test "zig_backend: extended integer types" {
    var out = try testGen(
        \\struct Ext { int8 a; uint8 b; int16 c; int32 d; int64 e; };
    , "ext");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "a: i8 = 0,"));
    try testing.expect(has(s, "b: u8 = 0,"));
    try testing.expect(has(s, "c: i16 = 0,"));
    try testing.expect(has(s, "d: i32 = 0,"));
    try testing.expect(has(s, "e: i64 = 0,"));
}

test "zig_backend: string types" {
    var out = try testGen(
        \\struct S { string s; string<32> bs; wstring ws; };
    , "str");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "s: []const u8 = \"\","));
    try testing.expect(has(s, "bs: zidl_cdr.BoundedArray(u8, 32) = .{},"));
    try testing.expect(has(s, "ws: []const u16 = &.{},"));
}

test "zig_backend: sequence types" {
    var out = try testGen(
        \\struct S { sequence<long> unbounded; sequence<long, 10> bounded; };
    , "seq");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "unbounded: extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]i32 = null, _release: bool = false } = .{},"));
    try testing.expect(has(s, "bounded: zidl_cdr.BoundedArray(i32, 10) = .{},"));
}

test "zig_backend: map type integer key" {
    var out = try testGen("struct S { map<long, long> m; };", "map_test");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "m: std.AutoArrayHashMapUnmanaged(i32, i32) = .{},"));
}

test "zig_backend: map type string key" {
    var out = try testGen("struct S { map<string, long> m; };", "map_test");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "m: std.StringArrayHashMapUnmanaged(i32) = .{},"));
}

test "zig_backend: map cdr write" {
    var out = try testGen("struct S { map<long, long> m; };", "map_test");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU32(@intCast(value.m.count()));"));
    try testing.expect(has(s, "for (value.m.keys(), value.m.values()) |_mk, _mv|"));
    try testing.expect(has(s, "try writer.writeI32(_mk);"));
    try testing.expect(has(s, "try writer.writeI32(_mv);"));
}

test "zig_backend: map cdr read" {
    var out = try testGen("struct S { map<long, long> m; };", "map_test");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const _mn = try reader.readU32();"));
    try testing.expect(has(s, "try out.m.ensureTotalCapacity(allocator, _mn);"));
    try testing.expect(has(s, "var _mk: i32 = 0;"));
    try testing.expect(has(s, "var _mv: i32 = 0;"));
    try testing.expect(has(s, "if (out.m.contains(_mk)) return error.DuplicateMapKey;"));
}

test "zig_backend: array field" {
    var out = try testGen(
        \\struct Mat { long m[2][4]; };
    , "mat");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "m: [2][4]i32 = @as([2][4]i32, @splat(@as([4]i32, @as([4]i32, @splat(@as(i32, 0)))))),"));
}

test "zig_backend: optional field" {
    var out = try testGen(
        \\struct S { @optional long x; };
    , "opt");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "x: ?i32 = null,"));
}

test "zig_backend: idiomatic enums lowercase full name" {
    var out = try testGenOpts(
        \\enum DurabilityKind { DURABILITY_VOLATILE, DURABILITY_TRANSIENT_LOCAL };
    , "dk", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "durability_volatile = 0,"));
    try testing.expect(has(s, "durability_transient_local = 1,"));
    // IDL name must not appear as an enum tag (it may appear in string converters).
    try testing.expect(!has(s, "DURABILITY_VOLATILE = 0,"));
}

test "zig_backend: idiomatic enums keyword escape" {
    var out = try testGenOpts(
        \\enum DurabilityQosPolicyKind { DURABILITY_VOLATILE, DURABILITY_TRANSIENT_LOCAL };
    , "dk", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // DURABILITY_VOLATILE lowercases to durability_volatile — not a keyword, no escape needed.
    try testing.expect(has(s, "durability_volatile = 0,"));
    // Verify volatile alone (a direct keyword) gets escaped.
    var out2 = try testGenOpts(
        \\enum Mem { VOLATILE, CONST };
    , "mem", .{ .zig_idiomatic_enums = true });
    defer out2.deinit(testing.allocator);
    const s2 = out2.items;
    try testing.expect(has(s2, "volatile_ = 0,"));
    try testing.expect(has(s2, "const_ = 1,"));
}

test "zig_backend: idiomatic enums keyword escape for primitive values" {
    // true, false, null, undefined are Zig primitive values — using them as
    // identifiers produces a compile error, so they must get the _ suffix.
    // IDL keywords TRUE/FALSE are avoided; use mixed-case variants instead.
    var out = try testGenOpts(
        \\enum Flag { True, False, Null, Undefined };
    , "flag", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "true_ = 0,"));
    try testing.expect(has(s, "false_ = 1,"));
    try testing.expect(has(s, "null_ = 2,"));
    try testing.expect(has(s, "undefined_ = 3,"));
}

test "zig_backend: idiomatic enums toString uses IDL name" {
    var out = try testGenOpts(
        \\enum DurabilityKind { DURABILITY_VOLATILE, DURABILITY_TRANSIENT_LOCAL };
    , "dk", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // toString switch arm uses idiomatic tag but returns original IDL string.
    try testing.expect(has(s, ".durability_volatile => \"DURABILITY_VOLATILE\""));
    try testing.expect(has(s, ".durability_transient_local => \"DURABILITY_TRANSIENT_LOCAL\""));
}

test "zig_backend: idiomatic enums fromString uses IDL name key" {
    var out = try testGenOpts(
        \\enum DurabilityKind { DURABILITY_VOLATILE, DURABILITY_TRANSIENT_LOCAL };
    , "dk", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // fromString key is the IDL name; return value is the idiomatic tag.
    try testing.expect(has(s, "eqlIgnoreCase(s, \"DURABILITY_VOLATILE\")) return .durability_volatile"));
}

test "zig_backend: idiomatic enums struct field default uses idiomatic tag" {
    var out = try testGenOpts(
        \\enum Color { RED, GREEN, BLUE };
        \\struct S { Color c; };
    , "s", .{ .zig_idiomatic_enums = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "c: Color = .red,"));
}

test "zig_backend: idiomatic enums off by default" {
    var out = try testGen(
        \\enum DurabilityKind { DURABILITY_VOLATILE, DURABILITY_TRANSIENT_LOCAL };
    , "dk");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "DURABILITY_VOLATILE = 0,"));
    try testing.expect(!has(s, "durability_volatile"));
}

test "zig_backend: enum" {
    var out = try testGen("enum Color { RED, GREEN, BLUE };", "color");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Declaration
    try testing.expect(has(s, "pub const Color = enum(u32) {"));
    try testing.expect(has(s, "RED = 0,"));
    try testing.expect(has(s, "GREEN = 1,"));
    try testing.expect(has(s, "BLUE = 2,"));
    try testing.expect(has(s, "_,"));
    try testing.expect(has(s, "}; // Color"));
    // fromString
    try testing.expect(has(s, "pub fn Color_fromString(s: []const u8) ?Color {"));
    try testing.expect(has(s, "if (std.ascii.eqlIgnoreCase(s, \"RED\")) return .RED;"));
    try testing.expect(has(s, "if (std.ascii.eqlIgnoreCase(s, \"GREEN\")) return .GREEN;"));
    try testing.expect(has(s, "if (std.ascii.eqlIgnoreCase(s, \"BLUE\")) return .BLUE;"));
    try testing.expect(has(s, "return null;"));
    // toString
    try testing.expect(has(s, "pub fn Color_toString(v: Color) ?[]const u8 {"));
    try testing.expect(has(s, ".RED => \"RED\","));
    try testing.expect(has(s, ".GREEN => \"GREEN\","));
    try testing.expect(has(s, ".BLUE => \"BLUE\","));
    try testing.expect(has(s, "_ => null,"));
}

test "zig_backend: union" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Var = struct {"));
    try testing.expect(has(s, "_d: i32 = 0,"));
    try testing.expect(has(s, "_u: union {"));
    try testing.expect(has(s, "i: i32,"));
    try testing.expect(has(s, "s: []const u8,"));
    try testing.expect(has(s, "} = switch (@as(i32, 0)) {"));
}

test "zig_backend: union CDR serialize/deserialize" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const has_key = false;"));
    try testing.expect(has(s, "pub fn serialize(writer: anytype, value: @This()) !void {"));
    try testing.expect(has(s, "pub fn deserializeInto(out: *@This(), reader: anytype"));
    try testing.expect(has(s, "try writer.writeI32(value._d);"));
    try testing.expect(has(s, "_d = try reader.readI32();"));
    try testing.expect(has(s, "out._d = _d;"));
    try testing.expect(has(s, "switch (value._d) {"));
    try testing.expect(has(s, "0 => {"));
    try testing.expect(has(s, "else => {"));
}

test "zig_backend: union with an enum discriminator converts through the backing int" {
    var out = try testGen(
        \\enum Kind { NUM, TEXT };
        \\union Var switch (Kind) { case NUM: long i; case TEXT: string s; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU32(@backingInt(value._d));"));
    try testing.expect(has(s, "_d = try zidl_cdr.knownEnumerator("));
}

test "zig_backend: union CDR appendable adds DHEADER" {
    var out = try testGen(
        \\@appendable union Var switch (long) { case 0: long i; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const _dh = try writer.reserveDheaderMaybe();"));
    try testing.expect(has(s, "try reader.readMutableDheader()"));
}

test "zig_backend: union with a non-trivial case gets deinit/clone, every case gets its own arm" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {"));
    try testing.expect(has(s, "pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {"));
    // The int case (0) owns nothing, but still needs its own (empty) arm --
    // omitting it would let discriminant 0 fall through to `else` and wrongly
    // run the string case's free on the int's bit pattern. Same hazard, and
    // same fix, as the C backend's generated union `_free()`.
    try testing.expect(has(s,
        \\        switch (self._d) {
        \\            0 => {
        \\            },
        \\            else => {
        \\                if (self._u.s.len != 0) alloc.free(self._u.s);
        \\                self._u.s = "";
        \\            },
        \\        }
    ));
    try testing.expect(has(s, "result._u.s = if (self._u.s.len != 0) try alloc.dupe(u8, self._u.s) else self._u.s;"));
}

test "zig_backend: union with only trivial cases gets no deinit/clone" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; case 1: double d; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "pub fn deinit"));
    try testing.expect(!has(s, "pub fn clone"));
}

test "zig_backend: struct embedding a non-trivial union delegates deinit/clone to it" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
        \\struct Holder { @key long id; Var v; };
    , "holder_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // The union member alone must be enough to trigger Holder's own
    // deinit/clone -- before typeRefNeedsSeqDeinit's .named switch handled
    // .union_, a struct whose only owning content was a union member got no
    // deinit()/clone() of its own at all, and even where it did (for
    // unrelated reasons), never called into the union's.
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {\n        self.v.deinit(alloc);\n    }"));
    try testing.expect(has(s, "result.v = try self.v.clone(alloc);"));
    try testing.expect(has(s, "errdefer result.v.deinit(alloc);"));
}

test "zig_backend: union deserializeInto adopts a case via a whole-union-literal assign, not a direct field write" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // A direct `out._u.s = ...;` field write panics at runtime in Zig 0.16
    // safety-checked builds ("invalid enum value" from the union's hidden
    // active-field tag) unless that field is already active -- which it
    // never is starting from `out._u = undefined`. Reassigning the whole
    // union via a `.{ .case = value }` literal is what actually switches the
    // active field safely. This affected every generated Zig union, not just
    // ones with owning cases.
    try testing.expect(has(s, "out._u = .{ .i = _tmp };"));
    try testing.expect(has(s, "out._u = .{ .s = _tmp };"));
    try testing.expect(!has(s, "out._u.i ="));
    try testing.expect(!has(s, "out._u.s ="));
}

test "zig_backend: typedef scalar" {
    var out = try testGen("typedef long MyInt;", "types");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const MyInt = i32;"));
}

test "zig_backend: typedef array" {
    var out = try testGen("typedef long Matrix[2][4];", "types");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const Matrix = [2][4]i32;"));
}

test "zig_backend: bitmask" {
    var out = try testGen(
        \\bitmask Flags { READ, WRITE, EXECUTE };
    , "flags");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Flags = u32;"));
    try testing.expect(has(s, "pub const Flags_READ: Flags = 1 << 0;"));
    try testing.expect(has(s, "pub const Flags_WRITE: Flags = 1 << 1;"));
    try testing.expect(has(s, "pub const Flags_EXECUTE: Flags = 1 << 2;"));
}

test "zig_backend: bitmask in module uses qualified name" {
    var out = try testGen(
        \\module M { bitmask Flags { READ, WRITE }; };
    , "mod_flags");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const M = struct {"));
    try testing.expect(has(s, "pub const Flags = u32;"));
    // Bit constants must reference the qualified type so they compile inside
    // the module struct where 'Flags' may not be directly resolvable from a
    // nested inner struct.
    try testing.expect(has(s, "pub const Flags_READ: M.Flags = 1 << 0;"));
    try testing.expect(has(s, "pub const Flags_WRITE: M.Flags = 1 << 1;"));
}

test "zig_backend: bitset" {
    var out = try testGen(
        \\bitset Config { bitfield<3> mode; bitfield<1> flag; };
    , "cfg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Config = packed struct {"));
    try testing.expect(has(s, "mode: u3 = 0,"));
    try testing.expect(has(s, "flag: u1 = 0,"));
}

test "zig_backend: reserved bitset widths survive without codecs and avoid user names" {
    var out = try testGenOpts(
        "bitset P { bitfield<2>; bitfield<3>; bitfield<3> zidl_padding_0; };",
        "padding",
        .{ .no_typesupport = true },
    );
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "zidl_padding_1: u2 = 0,"));
    try testing.expect(has(out.items, "zidl_padding_2: u3 = 0,"));
    try testing.expect(has(out.items, "zidl_padding_0: u3 = 0,"));
}

test "zig_backend: native" {
    var out = try testGen("native Handle;", "native_t");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const Handle = opaque{};"));
}

test "zig_backend: exception" {
    var out = try testGen(
        \\exception MyError { long code; string message; };
    , "err");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "// IDL exception"));
    try testing.expect(has(s, "pub const MyError = struct {"));
    try testing.expect(has(s, "code: i32 = 0,"));
    try testing.expect(has(s, "message: []const u8 = \"\","));
}

test "zig_backend: interface placeholder" {
    var out = try testGen(
        \\interface Foo { long op(in long x); };
    , "iface");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "// IDL interface Foo"));
    try testing.expect(has(out.items, "--generate-interfaces"));
}

test "zig_backend: const integer" {
    var out = try testGen("const long MAX = 42;", "consts");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const MAX: i32 = 42;"));
}

test "zig_backend: const string" {
    var out = try testGen("const string VERSION = \"1.0\";", "consts");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const VERSION: []const u8 = \"1.0\";"));
}

test "zig_backend: const bool" {
    var out = try testGen("const boolean FLAG = TRUE;", "consts");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const FLAG: bool = true;"));
}

test "zig_backend: cross-module type ref" {
    var out = try testGen(
        \\module A { struct X { long val; }; };
        \\module B { struct Y { A::X ax; }; };
    , "cross");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const A = struct {"));
    try testing.expect(has(s, "pub const B = struct {"));
    // Cross-module reference must use the full dotted path.
    try testing.expect(has(s, "ax: A.X = .{},"));
}

test "zig_backend: struct with enum field default" {
    var out = try testGen(
        \\enum Color { RED, GREEN, BLUE };
        \\struct S { Color c; };
    , "enum_field");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Default for the enum field should use the first enumerator.
    try testing.expect(has(s, "c: Color = .RED,"));
}

test "zig_backend: struct inheritance embeds base" {
    var out = try testGen(
        \\struct Base { long x; };
        \\struct Derived : Base { long y; };
    , "inherit");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_base: Base = .{},"));
    try testing.expect(has(s, "y: i32 = 0,"));
}

// ── CDR serialization emission tests ─────────────────────────────────────────

test "zig_backend: no_typesupport suppresses serialize" {
    var out = try testGenOpts("struct Point { long x; long y; };", "p", .{ .no_typesupport = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "zidl_cdr"));
    try testing.expect(!has(s, "zidl_bindings"));
    try testing.expect(!has(s, "serialize"));
    try testing.expect(!has(s, "has_key"));
}

test "zig_backend: serialize @final struct primitives" {
    var out = try testGen("struct Point { long x; float y; boolean flag; };", "point");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Import present
    try testing.expect(has(s, "const zidl_cdr = @import(\"zidl_cdr\");\nconst zidl_bindings = @import(\"zidl_bindings\");"));
    // has_key = false (no @key members)
    try testing.expect(has(s, "pub const has_key = false;"));
    // serialize function present with correct write calls
    try testing.expect(has(s, "pub fn serialize(writer: anytype, value: @This()) !void {"));
    try testing.expect(has(s, "try writer.writeI32(value.x);"));
    try testing.expect(has(s, "try writer.writeF32(value.y);"));
    try testing.expect(has(s, "try writer.writeBool(value.flag);"));
    // No DHEADER for @final
    try testing.expect(!has(s, "reserveDheaderMaybe"));
    // deserializeInto present
    try testing.expect(has(s, "pub fn deserializeInto(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {"));
    try testing.expect(has(s, "out.x = try reader.readI32();"));
    try testing.expect(has(s, "out.y = try reader.readF32();"));
    try testing.expect(has(s, "out.flag = try reader.readBool();"));
    // No allocator needed for scalars only
    try testing.expect(has(s, "_ = allocator;"));
    // No value-returning deserialize convenience wrapper -- out-param only.
    try testing.expect(!has(s, "pub fn deserialize(reader"));
    // No serializeKey (no @key)
    try testing.expect(!has(s, "pub fn serializeKey("));
}

test "zig_backend: serialize @appendable struct has DHEADER" {
    var out = try testGen("@appendable struct Point { long x; long y; };", "pt");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const _dh = try writer.reserveDheaderMaybe();"));
    try testing.expect(has(s, "try writer.patchDheaderMaybeChecked(_dh);"));
    try testing.expect(has(s, "try reader.readMutableDheader()"));
}

test "zig_backend: serialize @key member emits serializeKey" {
    var out = try testGen("struct Msg { @key long id; string label; };", "msg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const has_key = true;"));
    try testing.expect(has(s, "pub fn serializeKey(writer: anytype, value: @This()) !void {"));
    // Key field included in serializeKey
    try testing.expect(has(s, "try writer.writeI32(value.id);"));
    // @final struct: no DHEADER in serializeKey
    try testing.expect(!has(s, "const _dh = try writer.reserveDheaderMaybe();"));
}

test "zig_backend: @appendable keyed struct emits DHEADER in serializeKey" {
    var out = try testGen("@appendable struct Msg { @key long id; string label; };", "msg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn serializeKey(writer: anytype, value: @This()) !void {"));
    // @appendable: serializeKey must bracket key fields with DHEADER so XCDR2
    // key-only wire payloads are symmetric with deserializeKeyInto.
    try testing.expect(has(s, "const _dh = try writer.reserveDheaderMaybe();"));
    try testing.expect(has(s, "try writer.patchDheaderMaybeChecked(_dh);"));
}

test "zig_backend: keyed struct emits deserializeKeyInto and computeKeyHash" {
    var out = try testGen("struct Msg { @key long id; string label; };", "msg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Out-param only -- no value-returning deserializeKey.
    try testing.expect(!has(s, "pub fn deserializeKey(reader"));
    try testing.expect(has(s, "pub fn deserializeKeyInto(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {"));
    try testing.expect(has(s, "out.id = try reader.readI32();"));
    try testing.expect(has(s, "pub fn computeKeyHash(value: *const @This()) [16]u8 {"));
    try testing.expect(has(s, "var _khw = zidl_cdr.KeyHashWriter.init();"));
}

test "zig_backend: @final struct with non-leading key compiles cleanly (no compileError)" {
    var out = try testGen("struct Msg { string label; @key long id; };", "msg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Non-leading @key on @final is legal: deserializeKeyInto's contract is
    // "key-only wire bytes", which is unambiguous regardless of member
    // position (serializeKey never emits non-key bytes to skip over). The
    // compile-time guard this used to trip was removed once the full-payload
    // path (computeKeyHashFromCdr) got its own correctly-skipping decoder.
    try testing.expect(!has(s, "@compileError(\"zidl: @final struct"));
    try testing.expect(has(s, "out.id = try reader.readI32();"));
    // serializeKey and computeKeyHash are still generated normally.
    try testing.expect(has(s, "pub fn serializeKey(writer: anytype, value: @This()) !void {"));
    try testing.expect(has(s, "pub fn computeKeyHash(value: *const @This()) [16]u8 {"));
}

test "zig_backend: keyless struct does not emit key helpers" {
    var out = try testGen("struct Msg { long id; string label; };", "msg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const has_key = false;"));
    try testing.expect(!has(s, "pub fn serializeKey("));
    try testing.expect(!has(s, "pub fn deserializeKeyInto("));
    try testing.expect(!has(s, "computeKeyHash"));
}

test "zig_backend: inherited key participates in key helpers" {
    var out = try testGen(
        \\struct Base { @key long id; string ignored; };
        \\struct Derived : Base { long value; };
    , "inh_key");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Derived = struct {"));
    try testing.expect(has(s, "pub const has_key = true;"));
    try testing.expect(has(s, "try writer.writeI32(value._base.id);"));
    try testing.expect(has(s, "out._base.id = try reader.readI32();"));
}

test "zig_backend: serialize string and sequence" {
    var out = try testGen("struct S { string label; sequence<long> values; };", "seq");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Unbounded string → writeString, readString(allocator)
    try testing.expect(has(s, "try writer.writeString(value.label);"));
    try testing.expect(has(s, "label = try reader.readString(allocator);"));
    // Sequence length and bulk body, with a scalar writer fallback.
    try testing.expect(has(s, "try writer.writeU32(value.values._length);"));
    try testing.expect(has(s, "if (value.values._length != 0)"));
    try testing.expect(has(s, "try writer.writePrimitiveArray(i32, (value.values._buffer orelse return error.InvalidSequence)[0..value.values._length]);"));
    try testing.expect(has(s, "try writer.writeI32(_bulk_element);"));
    // Preflight the wire body before allocation.
    try testing.expect(has(s, "const _n = try reader.readU32();"));
    try testing.expect(has(s, "const _buf = try allocator.alloc(i32, _n);"));
    try testing.expect(has(s, "try reader.readPrimitiveArray(i32, _buf);"));
    try testing.expect(has(s, "try _bulk_probe.skipPrimitives(_n, 4);"));
    // Needs allocator → no "_ = allocator"
    try testing.expect(!has(s, "_ = allocator;"));
}

test "zig_backend: bounded sequence deserialize is heap-free" {
    var out = try testGen("struct S { sequence<long, 4> values; };", "bounded_seq");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU32(@intCast(value.values.slice().len));"));
    try testing.expect(has(s, "try writer.writePrimitiveArray(i32, value.values.slice());"));
    try testing.expect(has(s, "if (_n > 4) return error.SequenceTooLong;"));
    try testing.expect(has(s, "try reader.readPrimitiveArray(i32, out.values.buf[0.._n]);"));
    try testing.expect(!has(s, "out.values.ensureTotalCapacity(allocator, _n);"));
    try testing.expect(!has(s, "value.values.items"));
}

test "zig_backend: serialize enum field" {
    var out = try testGen("enum Color { RED, GREEN }; struct S { Color c; };", "col");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU32(@backingInt(value.c));"));
    try testing.expect(has(s, "out.c = try zidl_cdr.knownEnumerator("));
}

test "zig_backend: serialize array field" {
    var out = try testGen("struct Mat { long m[2][4]; };", "mat");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Bulk each row and preserve the scalar writer fallback.
    try testing.expect(has(s, "for (value.m) |_d0|"));
    try testing.expect(has(s, "try writer.writePrimitiveArray(i32, _d0[0..]);"));
    try testing.expect(has(s, "try writer.writeI32(_bulk_element);"));
    // Read one bulk body per row.
    try testing.expect(has(s, "for (0..2) |_i0|"));
    try testing.expect(has(s, "try reader.readPrimitiveArray(i32, out.m[_i0][0..]);"));
}

test "zig_backend: serialize nested struct" {
    var out = try testGen("struct Inner { long x; }; struct Outer { Inner inner; long tag; };", "nest");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try Inner.serialize(writer, value.inner);"));
    try testing.expect(has(s, "try Inner.deserializeInto(&out.inner, reader, allocator);"));
}

// ── TypeObject constant emission tests ───────────────────────────────────────

test "zig_backend: typeobject constants present for struct" {
    var out = try testGen("struct Point { long x; long y; };", "point");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const type_object: []const u8 ="));
    try testing.expect(has(s, "pub const equivalence_hash: [14]u8 ="));
    try testing.expect(has(s, "pub const type_identifier: [32]u8 ="));
    // encap header bytes 0x00, 0x07 must appear in hex in type_object
    try testing.expect(has(s, "0x00, 0x07, 0x00, 0x00"));
    // EK_MINIMAL = 0xF1
    try testing.expect(has(s, "0xF1"));
    // TK_STRUCTURE = 0x51
    try testing.expect(has(s, "0x51"));
}

test "zig_backend: typeobject constants only for types with a hash identifier" {
    // F has no XTypes 1.3 description: no constants. Node's identifier is its
    // recursive component's: TypeInformation and objects, but no hash.
    var out = try testGen(
        \\struct F { fixed<9,2> amount; };
        \\struct Node; struct Node { long v; sequence<Node> kids; };
        \\struct User { Node n; };
    , "rec");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "pub const type_information: []const u8 ="));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "pub const type_objects: []const u8 ="));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "pub const equivalence_hash: [14]u8 ="));
    const node = std.mem.indexOf(u8, s, "pub const Node = ").?;
    const user = std.mem.indexOf(u8, s, "pub const User = ").?;
    try testing.expect(std.mem.indexOf(u8, s, "pub const type_information").? > node);
    try testing.expect(std.mem.indexOf(u8, s, "pub const equivalence_hash").? > user);
}

/// The generated `type_object` constant's line: EK_MINIMAL, TK_STRUCTURE and
/// the struct flags follow its header.
fn typeObjectLine(s: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, s, "pub const type_object: []const u8 =").?;
    return s[start .. std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len];
}

test "zig_backend: TypeObject constants live in _xtypes, so members may take their names" {
    var out = try testGen("struct S { long type_information; long type_objects; long type_object; long equivalence_hash; long type_identifier; };", "s");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "    pub const _xtypes = struct {\n        pub const type_information: []const u8 ="));
    try testing.expect(has(out.items, "    type_information: i32"));
}

test "zig_backend: typeobject no_typeobject_support suppresses constants" {
    var out = try testGenOpts("struct Point { long x; };", "p", .{ .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "type_object"));
    try testing.expect(!has(s, "type_information"));
    try testing.expect(!has(s, "equivalence_hash"));
    try testing.expect(!has(s, "type_identifier"));
}

test "zig_backend: typeobject IS_FINAL flag for default extensibility" {
    var out = try testGen("struct F { long x; };", "f");
    defer out.deinit(testing.allocator);
    // IS_FINAL = 0x0001, encoded LE as first u16 of struct_flags in type_object.
    try testing.expect(has(typeObjectLine(out.items), "0xF1, 0x51, 0x01, 0x00,"));
}

test "zig_backend: typeobject IS_APPENDABLE flag" {
    var out = try testGen("@appendable struct A { long x; };", "a");
    defer out.deinit(testing.allocator);
    // IS_APPENDABLE = 0x0002: the struct flags after the TK_STRUCTURE kind.
    try testing.expect(has(typeObjectLine(out.items), "0xF1, 0x51, 0x02, 0x00,"));
}

test "zig_backend: typeobject both typesupport and typeobject by default" {
    var out = try testGen("struct S { @key long id; string label; };", "s");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Both CDR and TypeObject constants must be present
    try testing.expect(has(s, "pub fn serialize("));
    try testing.expect(has(s, "pub const type_object"));
    try testing.expect(has(s, "pub const has_key = true;"));
}

test "zig_backend: typeobject suppressed independently of typesupport" {
    var out = try testGenOpts("struct S { long x; };", "s", .{ .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Serialize still present
    try testing.expect(has(s, "pub fn serialize("));
    // TypeObject absent
    try testing.expect(!has(s, "type_object"));
}

// ── Serialization fix tests: typedef / bitmask / union / bitset members ───────

test "zig_backend: serialize typedef-of-primitive member" {
    // typedef long resolves to i32; serialize must emit writeI32, not .serialize()
    var out = try testGen(
        \\typedef long MyInt;
        \\struct S { MyInt x; };
    , "td");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeI32(value.x);"));
    try testing.expect(has(s, "out.x = try reader.readI32();"));
    try testing.expect(!has(s, ".serialize(writer, value.x)"));
}

test "zig_backend: serialize typedef-of-string member" {
    // typedef string MyStr; struct S { MyStr label; }
    // resolves to unbounded string → writeString / readString(allocator)
    var out = try testGen(
        \\typedef string MyStr;
        \\struct S { MyStr label; };
    , "tds");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeString(value.label);"));
    try testing.expect(has(s, "label = try reader.readString(allocator);"));
}

test "zig_backend: serialize bitmask member" {
    // bitmask<32> Flags; struct S { Flags f; }
    // bitmask is u32 — serialize as writeU32/readU32
    var out = try testGen(
        \\bitmask Flags { flag1, flag2 };
        \\struct S { Flags f; };
    , "bm");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU32(value.f);"));
    try testing.expect(has(s, "out.f = (try reader.readU32()) & 0x3;"));
    try testing.expect(!has(s, ".serialize(writer, value.f)"));
}

test "zig_backend: serialize bitmask<16> member uses writeU16" {
    var out = try testGen(
        \\@bit_bound(16) bitmask SmallFlags { a, b };
        \\struct S { SmallFlags f; };
    , "bm16");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeU16(value.f);"));
    try testing.expect(has(s, "out.f = (try reader.readU16()) & 0x3;"));
}

test "zig_backend: union member in struct uses .serialize()/.deserializeInto()" {
    var out = try testGen(
        \\union U switch (long) { case 0: long x; };
        \\struct S { U u; };
    , "un");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try U.serialize(writer, value.u);"));
    try testing.expect(has(s, "try U.deserializeInto(&out.u, reader, allocator);"));
}

test "zig_backend: serialize bitset member" {
    // bitset BS { bitfield<3> a; bitfield<1> b; }; total=4 bits → u8
    var out = try testGen(
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
        \\struct S { BS bs; };
    , "bs");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // bitset itself has serialize/deserializeInto
    try testing.expect(has(s, "pub fn serialize(writer: anytype, value: @This()) !void {"));
    try testing.expect(has(s, "const _bs: u4 = @bitCast(value);"));
    try testing.expect(has(s, "try writer.writeU8(@intCast(_bs));"));
    try testing.expect(has(s, "pub fn deserializeInto(out: *@This(), reader: anytype, _: std.mem.Allocator) !void {"));
    try testing.expect(has(s, "out.* = @bitCast(@as(u4, @truncate(try reader.readU8())));"));
    // struct member dispatch calls .serialize / .deserializeInto
    try testing.expect(has(s, "try BS.serialize(writer, value.bs);"));
    try testing.expect(has(s, "try BS.deserializeInto(&out.bs, reader, allocator);"));
}

test "zig_backend: serialize bitset 32-bit member" {
    // bitset Cfg with 32 total bits → storage u32
    var out = try testGen(
        \\bitset Cfg { bitfield<16> a; bitfield<16> b; };
        \\struct S { Cfg c; };
    , "cfg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const _bs: u32 = @bitCast(value);"));
    try testing.expect(has(s, "try writer.writeU32(@intCast(_bs));"));
    try testing.expect(has(s, "out.* = @bitCast(@as(u32, @truncate(try reader.readU32())));"));
    try testing.expect(has(s, "try Cfg.serialize(writer, value.c);"));
    try testing.expect(has(s, "try Cfg.deserializeInto(&out.c, reader, allocator);"));
}

test "zig_backend: serialize bitset no_typesupport" {
    // --no-typesupport suppresses bitset CDR methods
    var out = try testGenOpts(
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "bs", .{ .no_typesupport = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const BS = packed struct {"));
    try testing.expect(!has(s, "pub fn serialize"));
    try testing.expect(!has(s, "pub fn deserializeInto"));
}

// ── Additional CDR serialization coverage ────────────────────────────────────

test "zig_backend: serialize struct inheritance deserializeInto" {
    var out = try testGen(
        \\struct Base { long x; };
        \\struct Derived : Base { long y; };
    , "inh");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // serialize: _base first
    try testing.expect(has(s, "try writer.writeI32(value._base.x);"));
    // deserializeInto: _base first
    try testing.expect(has(s, "out._base.x = try reader.readI32();"));
}

test "zig_backend: serialize wstring field" {
    var out = try testGen("struct S { wstring ws; };", "ws");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeWstring(value.ws);"));
    try testing.expect(has(s, "out.ws = try reader.readWstring(allocator);"));
}

test "zig_backend: serialize bounded string member" {
    // bounded string<32> → BoundedArray(u8,32); serialize uses .slice()
    var out = try testGen("struct S { string<32> label; };", "bs");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeString(value.label.slice());"));
    // Read: zero-copy read then copy into BoundedArray
    try testing.expect(has(s, "label"));
    // No allocator needed for bounded string
    try testing.expect(has(s, "_ = allocator;"));
}

test "zig_backend: serialize bounded wstring member" {
    var out = try testGen("struct S { wstring<16> label; };", "bws");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Write: use .slice() on BoundedArray(u16,16)
    try testing.expect(has(s, "try writer.writeWstring(value.label.slice());"));
    // Read: allocate temp, defer free, bound-check, fromSlice
    try testing.expect(has(s, "const _ws = try reader.readWstring(allocator);"));
    try testing.expect(has(s, "defer allocator.free(_ws);"));
    try testing.expect(has(s, "if (_ws.len > 16) return error.StringTooLong;"));
    try testing.expect(has(s, "zidl_cdr.BoundedArray(u16, 16).fromSlice(_ws) catch unreachable;"));
    // Bounded wstring needs allocator (readWstring always allocates)
    try testing.expect(!has(s, "_ = allocator;"));
}

test "zig_backend: serialize sequence of structs" {
    var out = try testGen(
        \\struct Item { long id; };
        \\struct S { sequence<Item> items; };
    , "seqstruct");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Write: length + if/for loop calling .serialize()
    try testing.expect(has(s, "try writer.writeU32(value.items._length);"));
    try testing.expect(has(s, "if (value.items._buffer) |_sb|"));
    try testing.expect(has(s, "for (_sb[0..value.items._length]) |_se|"));
    try testing.expect(has(s, "try Item.serialize(writer, _se);"));
    // Read: alloc buffer + loop + deserializeInto via pointer
    try testing.expect(has(s, "const _buf = try allocator.alloc(Item, _n);"));
    try testing.expect(has(s, "for (_buf) |*_se|"));
    try testing.expect(has(s, "try Item.deserializeInto(&_se.*, reader, allocator);"));
}

test "zig_backend: serialize sequence of enums" {
    var out = try testGen(
        \\enum Color { RED, GREEN, BLUE };
        \\struct S { sequence<Color> colors; };
    , "seqenum");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Write loop: enum backing integer
    try testing.expect(has(s, "try writer.writeU32(@backingInt(_se));"));
    // Read loop: direct assignment into buffer element
    try testing.expect(has(s, "_se.* = try zidl_cdr.knownEnumerator("));
}

test "zig_backend: typedef needsAllocator recurses correctly" {
    // typedef string MyStr — needs allocator (unbounded string)
    var out = try testGen(
        \\typedef string MyStr;
        \\struct S { MyStr s; };
    , "tda");
    defer out.deinit(testing.allocator);
    // allocator IS needed for the string read → must NOT emit "_ = allocator;"
    try testing.expect(!has(out.items, "_ = allocator;"));
}

test "zig_backend: bounded sequence elements forward allocator through typedefs" {
    var out = try testGen(
        \\struct Element { long value; };
        \\typedef Element ElementAlias;
        \\typedef sequence<ElementAlias, 4> Elements;
        \\struct Holder { Elements rows; };
    , "bounded_allocator");
    defer out.deinit(testing.allocator);
    const start = std.mem.indexOf(u8, out.items, "pub const Holder = struct").?;
    const holder = out.items[start..];
    try testing.expect(has(holder, "Element.deserializeInto"));
    try testing.expect(!has(holder, "_ = allocator;"));
}

test "zig_backend: sequences release and deep-copy heap-owning elements" {
    var out = try testGen(
        \\struct Named { string label; };
        \\typedef sequence<Named> NamedSeq;
        \\struct Bounded { sequence<Named, 3> items; };
        \\struct Unbounded { sequence<Named> items; };
    , "seq_elem_cleanup");
    defer out.deinit(testing.allocator);
    const s = out.items;

    // Bounded holders now get deinit/clone that visit each inline element.
    const bounded = s[std.mem.indexOf(u8, s, "pub const Bounded = struct").?..];
    try testing.expect(has(bounded, "for (self.items.sliceMut()) |*_e| _e.deinit(alloc);"));
    try testing.expect(has(bounded, "result.items.appendAssumeCapacity(try _src.clone(alloc));"));
    try testing.expect(has(bounded, "errdefer out.deinit(allocator);"));

    // Unbounded buffers release and clone their elements, and decode starts
    // every element at a destructible default before reading into it.
    const unbounded = s[std.mem.indexOf(u8, s, "pub const Unbounded = ").?..];
    try testing.expect(has(unbounded, "for (_buf[0..self.items._length]) |*_e| _e.deinit(alloc);"));
    try testing.expect(has(unbounded, "_buf[_n] = try _src.clone(alloc);"));
    // `_length` counts only fully decoded elements, and each element starts
    // from a destructible default its own decoder can clean up.
    try testing.expect(has(unbounded, "out.items._length = 0;"));
    try testing.expect(has(unbounded, "_se.* = .{};"));
    try testing.expect(has(unbounded, "out.items._length += 1;"));

    const typedef_seq = s[std.mem.indexOf(u8, s, "pub const NamedSeq = ").?..];
    try testing.expect(has(typedef_seq, "for (_buf[0..self._length]) |*_e| _e.deinit(alloc);"));
    try testing.expect(has(typedef_seq, "_buf[_n] = try _src.clone(alloc);"));
}

test "zig_backend: serialize @key member in serializeKey" {
    var out = try testGen("struct S { @key long id; long val; };", "key");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn serializeKey("));
    // serializeKey emits only the @key member
    try testing.expect(has(s, "try writer.writeI32(value.id);"));
}

// ── TypeObject coverage tests ─────────────────────────────────────────────────

test "zig_backend: typeobject struct with enum member uses recursive hash" {
    // A struct with an enum member: the member's TypeIdentifier must be
    // EK_MINIMAL + 14-byte hash, not TK_ENUM directly.
    var out = try testGen(
        \\enum Color { RED, GREEN };
        \\struct S { Color c; };
    , "toc");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // TypeObject must be present; equivalence_hash is 14 bytes.
    try testing.expect(has(s, "pub const type_object: []const u8 ="));
    try testing.expect(has(s, "pub const equivalence_hash: [14]u8 ="));
    // EK_MINIMAL (0xF1) must appear in the type_object bytes (for the enum TI)
    try testing.expect(has(s, "0xF1"));
}

test "zig_backend: typeobject struct with string member" {
    // string members use TI_STRING8_SMALL (0x70)
    var out = try testGen("struct S { string label; };", "tos");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const type_object: []const u8 ="));
    // TI_STRING8_SMALL = 0x70
    try testing.expect(has(out.items, "0x70"));
}

test "zig_backend: typeobject deterministic across two calls" {
    // Calling generate twice for the same type must produce identical bytes.
    var out1 = try testGen("struct S { long x; float y; };", "det");
    defer out1.deinit(testing.allocator);
    var out2 = try testGen("struct S { long x; float y; };", "det");
    defer out2.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, out1.items, out2.items);
}

// ── --generate-interfaces tests ───────────────────────────────────────────────

test "zig_backend: interface placeholder without flag" {
    // Without --generate-interfaces, interface emits a comment.
    var out = try testGen(
        \\interface Greeter { string greet(in string name); };
    , "iface");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "// IDL interface Greeter"));
    try testing.expect(!has(s, "pub const Greeter = extern struct {"));
}

test "zig_backend: interface basic vtable struct" {
    var out = try testGenOpts(
        \\interface Greeter { string greet(in string name); };
    , "iface", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Greeter = extern struct {"));
    try testing.expect(has(s, "ptr: *anyopaque,"));
    try testing.expect(has(s, "vtable: *const Vtable,"));
    try testing.expect(has(s, "pub const Vtable = struct {"));
    try testing.expect(has(s, "deinit: *const fn (*anyopaque) void,"));
    try testing.expect(has(s, "get_c_abi_handle: *const fn (*anyopaque) *anyopaque,"));
}

test "zig_backend: interface operation vtable entry and forwarder" {
    var out = try testGenOpts(
        \\interface Calc { long add(in long a, in long b); };
    , "calc", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Vtable entry: fn ptr with self as first *anyopaque param
    try testing.expect(has(s, "add: *const fn (*anyopaque, a: i32, b: i32) i32,"));
    // Forwarding method
    try testing.expect(has(s, "pub fn add(self: @This(), a: i32, b: i32) i32 {"));
    try testing.expect(has(s, "return self.vtable.add(self.ptr, a, b);"));
}

test "zig_backend: interface void operation" {
    var out = try testGenOpts(
        \\interface Sink { void write(in long val); };
    , "sink", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "write: *const fn (*anyopaque, val: i32) void,"));
    try testing.expect(has(s, "pub fn write(self: @This(), val: i32) void {"));
    try testing.expect(has(s, "return self.vtable.write(self.ptr, val);"));
}

test "zig_backend: interface out/inout params become pointers" {
    var out = try testGenOpts(
        \\interface Io { void read(out long val, inout long count); };
    , "io", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "read: *const fn (*anyopaque, val: *i32, count: *i32) void,"));
    try testing.expect(has(s, "pub fn read(self: @This(), val: *i32, count: *i32) void {"));
}

test "zig_backend: interface readonly attribute" {
    var out = try testGenOpts(
        \\interface Named { readonly attribute string name; };
    , "named", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Vtable slot: [*:0]const u8 (C-ABI)
    try testing.expect(has(s, "get_name: *const fn (*anyopaque) [*:0]const u8,"));
    try testing.expect(!has(s, "set_name"));
    // Forwarding getter: idiomatic []const u8 via std.mem.span
    try testing.expect(has(s, "pub fn get_name(self: @This()) []const u8 {"));
    try testing.expect(has(s, "return std.mem.span(self.vtable.get_name(self.ptr));"));
}

test "zig_backend: interface read-write attribute" {
    var out = try testGenOpts(
        \\interface Counter { attribute long count; };
    , "counter", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Both getter and setter in vtable
    try testing.expect(has(s, "get_count: *const fn (*anyopaque) i32,"));
    try testing.expect(has(s, "set_count: *const fn (*anyopaque, i32) void,"));
    // Forwarding methods
    try testing.expect(has(s, "pub fn get_count(self: @This()) i32 {"));
    try testing.expect(has(s, "pub fn set_count(self: @This(), value: i32) void {"));
    try testing.expect(has(s, "self.vtable.set_count(self.ptr, value);"));
}

test "zig_backend: interface deinit forwarder" {
    var out = try testGenOpts(
        \\interface Foo { void noop(); };
    , "foo", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: @This()) void {"));
    try testing.expect(has(s, "self.vtable.deinit(self.ptr);"));
}

test "zig_backend: interface inheritance flattens base methods" {
    var out = try testGenOpts(
        \\interface Base { void base_op(); };
        \\interface Derived : Base { void derived_op(); };
    , "inh", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Derived vtable must contain both base_op and derived_op
    try testing.expect(has(s, "base_op: *const fn (*anyopaque) void,"));
    try testing.expect(has(s, "derived_op: *const fn (*anyopaque) void,"));
    // Forwarders for both
    try testing.expect(has(s, "pub fn base_op(self: @This()) void {"));
    try testing.expect(has(s, "pub fn derived_op(self: @This()) void {"));
}

test "zig_backend: interface nested const" {
    var out = try testGenOpts(
        \\interface Versioned { const long VERSION = 2; void noop(); };
    , "ver", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Nested const emitted inside struct body
    try testing.expect(has(s, "pub const VERSION: i32 = 2;"));
}

test "zig_backend: interface in module" {
    var out = try testGenOpts(
        \\module DDS { interface Entity { long get_id(); }; };
    , "dds", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Struct inside DDS namespace struct
    try testing.expect(has(s, "pub const DDS = struct {"));
    try testing.expect(has(s, "pub const Entity = extern struct {"));
    try testing.expect(has(s, "get_id: *const fn (*anyopaque) i32,"));
}

test "zig_backend: --zig-generate-c-api emits callconv(.c) wrappers for entity interfaces" {
    var out = try testGenOpts(
        \\interface Writer { long write_val(in long x, in string label); void reset(); };
    , "w", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Every entity crosses the C-ABI as a single boxed opaque pointer,
    // unboxed at the top of the export function before dispatch.
    try testing.expect(has(s, "fn Writer_write_val(self: ?*anyopaque, x: i32, label: [*:0]const u8) callconv(.c) i32"));
    try testing.expect(has(s, "const _self: Writer = if (self) |_h| zidl_bindings.unboxAs(Writer, _h) else _Provider.nil(Writer);"));
    try testing.expect(has(s, "return _self.vtable.write_val(_self.ptr, x, label);"));
    // No span conversion — vtable already uses C types
    try testing.expect(!has(s, "std.mem.span(label)"));
    // Void op
    try testing.expect(has(s, "fn Writer_reset(self: ?*anyopaque) callconv(.c) void"));
}

test "zig_backend: --zig-generate-c-api entity-returning op boxes the result via get_c_abi_handle" {
    var out = try testGenOpts(
        \\interface Writer {};
        \\interface Factory { Writer create_writer(in long qos); };
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Params (including a plain scalar) unbox self only — nothing to unbox
    // here since `qos` isn't an entity — but the result of the native call
    // must be boxed via the returned value's own vtable before returning,
    // never a hardcoded/assumed vtable, and no allocation call in generated
    // code at all (that's the concrete impl's own responsibility).
    try testing.expect(has(s, "fn Factory_create_writer(self: ?*anyopaque, qos: i32) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _self: Factory = if (self) |_h| zidl_bindings.unboxAs(Factory, _h) else _Provider.nil(Factory);"));
    try testing.expect(has(s, "const _r = _self.vtable.create_writer(_self.ptr, qos);"));
    try testing.expect(has(s, "if (_r.ptr == zidl_bindings.NIL_PTR) return null;"));
    try testing.expect(has(s, "return _r.vtable.get_c_abi_handle(_r.ptr);"));
    try testing.expect(!has(s, "zidl_bindings.boxEntity"));
    // The *native* vtable slot (used for internal Zig-to-Zig dispatch, e.g. a
    // concrete FactoryImpl's own implementation) must keep the real
    // fat-pointer Writer return type — only the export function's own
    // signature narrows to *anyopaque. Getting this wrong (making the vtable
    // slot itself *anyopaque) would break every native caller of this vtable.
    try testing.expect(has(s, "create_writer: *const fn (*anyopaque, qos: i32) Writer,"));
    try testing.expect(!has(s, "create_writer: *const fn (*anyopaque, qos: i32) *anyopaque,"));
    // Same for the idiomatic Zig forwarding method.
    try testing.expect(has(s, "pub fn create_writer(self: @This(), qos: i32) Writer {"));
}

test "zig_backend: --zig-generate-c-api entity-typed param unboxes before dispatch" {
    var out = try testGenOpts(
        \\interface Topic {};
        \\interface Publisher { long create_writer(in Topic a_topic); };
    , "p", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Topic-typed param arrives as a boxed, nullable *anyopaque (an in-param
    // entity interface may legitimately be absent, e.g. dcps.idl's raw op
    // family's `a_condition` -- see entity_box.zig's `NIL_PTR`); must be
    // unboxed to the native fat-pointer form before the vtable call,
    // uniformly — regardless of whether the parameter's interface has one
    // implementation or several. A null incoming pointer reconstructs as a
    // nil-sentinel native value instead of dereferencing a null box.
    try testing.expect(has(s, "fn Publisher_create_writer(self: ?*anyopaque, a_topic: ?*anyopaque) callconv(.c) i32 {"));
    try testing.expect(has(s, "return _self.vtable.create_writer(_self.ptr, if (a_topic) |_h| zidl_bindings.unboxAs(Topic, _h) else _Provider.nil(Topic));"));
    // Native vtable slot keeps the real Topic fat-pointer param type.
    try testing.expect(has(s, "create_writer: *const fn (*anyopaque, a_topic: Topic) i32,"));
    try testing.expect(!has(s, "create_writer: *const fn (*anyopaque, a_topic: *anyopaque) i32,"));
}

test "zig_backend: --zig-generate-c-api bare sequence<EntityInterface> param boxes each element (A12 regression)" {
    // Regression test for a real bug: a sequence<EntityInterface> typedef's
    // native Zig extern struct has full {ptr, vtable} fat-pointer elements
    // (16 bytes on 64-bit), but c.zig's independently-generated C header
    // declares a single opaque pointer per element (8 bytes) for the same
    // typedef. Passing the parameter straight through -- the way every
    // other sequence typedef (scalars/strings, naturally C-ABI compatible)
    // safely can -- corrupts memory the moment a caller inspects more than
    // the first element. First real caller: Java's Subscriber.get_datareaders(),
    // which crashed with SIGSEGV on any operation called on the returned
    // (corrupted) DataReader.
    var out = try testGenOpts(
        \\interface Reader {};
        \\typedef sequence<Reader> ReaderSeq;
        \\interface Sub { long get_readers(inout ReaderSeq readers); };
    , "s", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Export signature: the whole seq pointer is opaque, matching the C
    // header's own (independently-generated) single-opaque-pointer-per-
    // element layout, not the native fat-pointer-element one.
    try testing.expect(has(s, "fn Sub_get_readers(self: ?*anyopaque, readers: *anyopaque) callconv(.c) i32 {"));
    // Reinterprets the caller's buffer, frees any prior content, calls the
    // vtable through a native-shaped temporary (fat-pointer elements) --
    // never handing the caller's raw buffer straight to the vtable.
    try testing.expect(has(s, "const _cseq_readers: *extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]?*anyopaque = null, _release: bool = false } = @ptrCast(@alignCast(readers));"));
    try testing.expect(has(s, "if (_cseq_readers._release) { if (_cseq_readers._buffer) |_ob| zidlCAbiFreeAllocator().free(_ob[0.._cseq_readers._maximum]); }"));
    try testing.expect(has(s, "var _native_readers: ReaderSeq = .{};"));
    // The plain (non-entity, non-void) return is captured, not inlined into
    // the call statement -- the boxing loop still has to run afterward.
    try testing.expect(has(s, "const _ret_status = _self.vtable.get_readers(_self.ptr, &_native_readers);"));
    try testing.expect(!has(s, "return _self.vtable.get_readers(_self.ptr, &_native_readers);"));
    // Each native fat-pointer element is boxed via the same
    // `.vtable.get_c_abi_handle(.ptr)` convention used everywhere else an
    // entity crosses this boundary -- not passed through raw.
    try testing.expect(has(s, "for (_native_readers._buffer.?[0.._native_readers._length], 0..) |_e, _i| { _bb[_i] = if (_e.ptr == zidl_bindings.NIL_PTR) null else _e.vtable.get_c_abi_handle(_e.ptr); }"));
    try testing.expect(has(s, "_cseq_readers.* = .{ ._maximum = _native_readers._length, ._length = _native_readers._length, ._buffer = _boxed_readers, ._release = _native_readers._length > 0 };"));
    try testing.expect(has(s, "return _ret_status;"));
}

test "zig_backend: --zig-generate-c-api emits C_XxxListener and adapter for listener interfaces" {
    var out = try testGenOpts(
        \\struct Status { long count; };
        \\interface Source { long enable(); };
        \\@callback interface SourceListener { void on_change(in Source src, in Status st); };
    , "sl", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // @callback interfaces now produce C callback struct (no C_ prefix, no adapter).
    // Source is a leaf entity interface, so its field devirtualizes to
    // *anyopaque — matching the C header's single-pointer Source handle.
    try testing.expect(has(s, "pub const SourceListener = extern struct {"));
    try testing.expect(has(s, "on_change: ?*const fn (*anyopaque, *const Status, ?*anyopaque) callconv(.c) void"));
    try testing.expect(has(s, "pub const noop_SourceListener: SourceListener = .{};"));
    // Trailing fields in the C struct's order: release hook, then identity.
    try testing.expect(has(s, "release_listener_data: ?*const fn (?*anyopaque) callconv(.c) void = null,\n    listener_identity: ?*anyopaque = null,\n    retain_listener_data: ?*const fn (?*anyopaque) callconv(.c) void = null,\n};"));
    // No fat-pointer SourceListener, no adapter
    try testing.expect(!has(s, "pub const CSourceListenerAdapter"));
    try testing.expect(!has(s, "pub fn asZigListener"));
}

test "zig_backend: @callback interface emits Zig listener helpers" {
    var out = try testGenOpts(
        \\struct OfferedStatus { long count; };
        \\interface DataWriter { long write(); };
        \\@callback interface WriterListener {
        \\    void on_offered(in DataWriter dw, in OfferedStatus status);
        \\    void on_alive(in DataWriter dw);
        \\};
    , "wl", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // C callback struct emitted as before
    try testing.expect(has(s, "pub const WriterListener = extern struct {"));
    try testing.expect(has(s, "pub const noop_WriterListener: WriterListener = .{};"));
    // Handlers type (idiomatic Zig surface): plain Zig signatures, no callconv(.c),
    // status by value, DataWriter still the native fat-pointer handle.
    try testing.expect(has(s, "pub fn WriterListenerHandlers(comptime Ctx: type) type {"));
    try testing.expect(has(s, "on_offered: ?*const fn (*Ctx, DataWriter, OfferedStatus) void = null,"));
    try testing.expect(has(s, "on_alive: ?*const fn (*Ctx, DataWriter) void = null,"));
    // Builder function: lowercase-first name
    try testing.expect(has(s, "pub fn writerListener(ctx: anytype, comptime cbs: WriterListenerHandlers(@TypeOf(ctx.*))) WriterListener {"));
    // Thunks (C-ABI surface): DataWriter is a leaf interface, so the thunk
    // parameter devirtualizes to *anyopaque — matching the C header's
    // single-pointer DataWriter handle in the callback struct field — and the
    // body reconstructs the fat-pointer handle before calling the idiomatic
    // Zig handler.
    try testing.expect(has(s, "fn __thunk(_dw: *anyopaque, _status: *const OfferedStatus, __ld: ?*anyopaque) callconv(.c) void {"));
    try testing.expect(has(s, "__h(@ptrCast(@alignCast(__ld)), zidl_bindings.unboxAs(DataWriter, _dw), _status.*);"));
    // on_alive has no status — no dereference
    try testing.expect(has(s, "fn __thunk(_dw: *anyopaque, __ld: ?*anyopaque) callconv(.c) void {"));
    try testing.expect(has(s, "__h(@ptrCast(@alignCast(__ld)), zidl_bindings.unboxAs(DataWriter, _dw));"));
}

test "zig_backend: @callback thunk wraps string params with std.mem.span" {
    var out = try testGenOpts(
        \\@callback interface LogListener {
        \\    void on_message(in string msg, in long level);
        \\};
    , "ll", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Handlers type uses idiomatic []const u8, not the C-ABI [*:0]const u8
    try testing.expect(has(s, "on_message: ?*const fn (*Ctx, []const u8, i32) void = null,"));
    // Thunk receives the C-ABI sentinel pointer
    try testing.expect(has(s, "fn __thunk(_msg: [*:0]const u8, _level: i32, __ld: ?*anyopaque) callconv(.c) void {"));
    // Thunk converts [*:0]const u8 → []const u8 via std.mem.span before calling _h
    try testing.expect(has(s, "__h(@ptrCast(@alignCast(__ld)), std.mem.span(_msg), _level);"));
}

test "zig_backend: --zig-generate-c-api entity wrappers use C_XxxListener and adapter" {
    var out = try testGenOpts(
        \\@callback interface WriterListener { void on_miss(); };
        \\interface Pub {
        \\    long create_writer(in long qos, in WriterListener a_listener);
        \\    long set_listener(in WriterListener a_listener, in long mask);
        \\};
    , "pw", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Vtable and export both use ?*const WriterListener (the callback struct)
    try testing.expect(has(s, "a_listener: ?*const WriterListener"));
    // Trivial forwarder after unboxing self — no adapter allocation
    try testing.expect(has(s, "return _self.vtable.create_writer(_self.ptr, qos, a_listener);"));
    try testing.expect(!has(s, "std.heap.c_allocator.create(C"));
}

test "zig_backend: --zig-generate-c-api struct in-params use ?*const T (null = default)" {
    var out = try testGenOpts(
        \\struct TopicQos { long depth; };
        \\interface Topic {
        \\    long set_qos(in TopicQos qos);
        \\    long create_with_qos(in TopicQos qos, in long mask);
        \\};
    , "tq", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Export signature: optional pointer so C callers can pass null for default QoS.
    try testing.expect(has(s, "fn Topic_set_qos(self: ?*anyopaque, qos: ?*const TopicQos) callconv(.c) i32"));
    try testing.expect(has(s, "fn Topic_create_with_qos(self: ?*anyopaque, qos: ?*const TopicQos, mask: i32) callconv(.c) i32"));
    // Vtable call: substitute default when null.
    try testing.expect(has(s, "return _self.vtable.set_qos(_self.ptr, qos orelse &.{});"));
    try testing.expect(has(s, "return _self.vtable.create_with_qos(_self.ptr, qos orelse &.{}, mask);"));
    // Vtable slot itself stays *const T (non-optional).
    try testing.expect(has(s, "set_qos: *const fn (*anyopaque, qos: *const TopicQos) i32,"));
}

test "zig_backend: --zig-generate-c-api emits C_XxxSeq and out-seq write-back" {
    var out = try testGenOpts(
        \\typedef long long Handle;
        \\typedef sequence<Handle> HandleSeq;
        \\interface Obj { long get_handles(out HandleSeq handles); };
    , "sq", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Sequence typedef is now the extern struct itself (no C_ prefix companion)
    try testing.expect(has(s, "pub const HandleSeq = extern struct {"));
    try testing.expect(has(s, "_buffer: ?[*]Handle = null,"));
    // out param is ?*HandleSeq (no C_ prefix)
    try testing.expect(has(s, "handles: ?*HandleSeq"));
    // Trivial forwarder after unboxing self — no write-back logic
    try testing.expect(has(s, "return _self.vtable.get_handles(_self.ptr, handles);"));
    try testing.expect(!has(s, "pub const C_HandleSeq"));
}

test "zig_backend: --zig-generate-c-api in-StringSeq allocates span conversion" {
    var out = try testGenOpts(
        \\typedef sequence<string> StringSeq;
        \\interface F { long filter(in StringSeq params); };
    , "sf", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // StringSeq typedef is the extern struct; [*:0]const u8 buffer (C strings)
    try testing.expect(has(s, "pub const StringSeq = extern struct {"));
    try testing.expect(has(s, "_buffer: ?[*][*:0]const u8 = null,"));
    // param type is nullable pointer to StringSeq (no C_ prefix)
    try testing.expect(has(s, "params: ?*const StringSeq"));
    // Trivial forwarder after unboxing self — no span conversion inside the export fn body.
    // (std.mem.span is legitimately used in StringSeq.deinit, but not in the forwarder.)
    try testing.expect(has(s, "return _self.vtable.filter(_self.ptr, params);"));
    try testing.expect(!has(s, "fn DDS_F_filter") or !has(s, "std.mem.span(params)"));
}

test "zig_backend: --zig-generate-c-api emits noop vtable for listener interfaces" {
    var out = try testGenOpts(
        \\interface Writer { long write_val(in long x); };
        \\@callback interface WriterListener { void on_change(in Writer w); };
    , "wl", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Listener gets a noop constant, not a free function
    try testing.expect(has(s, "pub const noop_WriterListener"));
    try testing.expect(!has(s, "fn WriterListener_on_change"));
    // Entity still gets free functions
    try testing.expect(has(s, "fn Writer_write_val"));
}

test "zig_backend: @callback thunk unwraps ?*const T params (seq typedef and callback struct)" {
    var out = try testGenOpts(
        \\typedef sequence<long> NumSeq;
        \\@callback interface StatusListener {
        \\    void on_missed(in NumSeq missed);
        \\};
    , "sl", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Thunk receives ?*const NumSeq (C-ABI for seq typedef in-param).
    try testing.expect(has(s, "_missed: ?*const NumSeq"));
    // Thunk body must unwrap the optional pointer, not pass it as-is.
    try testing.expect(has(s, "(if (_missed) |__q| __q.* else .{})"));
    // Handlers signature uses the plain Zig type (by value).
    try testing.expect(has(s, "on_missed: ?*const fn (*Ctx, NumSeq) void = null,"));
}

test "zig_backend: imported callback interface param is qualified in vtable" {
    var out = try testGenOpts(
        \\module DDS { @callback interface DomainParticipantListener {}; };
        \\module zzdds {
        \\    interface Factory {
        \\        void create(in DDS::DomainParticipantListener listener);
        \\    };
        \\};
    , "ext", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "listener: ?*const DDS.DomainParticipantListener"));
    try testing.expect(!has(s, "listener: ?*const DomainParticipantListener"));
}

test "zig_backend: --zig-generate-c-api with --type-prefix uses prefix in export name" {
    var out = try testGenOpts(
        \\interface Greeter { string greet(in string name); };
    , "g", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
        .type_prefix = "DDS_",
        // --c-api-impl keys are always the unprefixed qualified name — the
        // prefix only affects generated symbol *names*, not classification.
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Exported symbol must carry the prefix so it matches the C header's declaration
    try testing.expect(has(s, "fn DDS_Greeter_greet("));
    try testing.expect(!has(s, "fn Greeter_greet("));
}

test "zig_backend: --zig-generate-c-api string return uses ptrCast" {
    var out = try testGenOpts(
        \\interface Named { string get_name(); };
    , "n", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Vtable returns [*:0]const u8; trivial forwarder passes it through
    try testing.expect(has(s, "get_name: *const fn (*anyopaque) [*:0]const u8,"));
    try testing.expect(has(s, "callconv(.c) [*:0]const u8"));
    try testing.expect(has(s, "return _self.vtable.get_name(_self.ptr);"));
    // No ptrCast needed — vtable already returns the right type
    try testing.expect(!has(s, "@ptrCast(_r.ptr)"));
}

test "zig_backend: --zig-generate-c-api struct in-param passed by pointer" {
    var out = try testGenOpts(
        \\struct Qos { long depth; };
        \\interface Writer { long set_qos(in Qos qos); };
    , "sq", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Vtable slot: non-optional *const T (vtable always gets a valid pointer).
    try testing.expect(has(s, "set_qos: *const fn (*anyopaque, qos: *const Qos) i32,"));
    // C-ABI export: boxed self, ?*const T so C callers can pass null for defaults.
    try testing.expect(has(s, "fn Writer_set_qos(self: ?*anyopaque, qos: ?*const Qos) callconv(.c) i32"));
    // Forwarder substitutes type default when null.
    try testing.expect(has(s, "return _self.vtable.set_qos(_self.ptr, qos orelse &.{});"));
    try testing.expect(!has(s, "qos.*"));
}

test "zig_backend: cdr @optional scalar serialize scopes versioned framing" {
    var out = try testGen(
        \\struct Opt { @optional long maybe_x; long y; };
    , "opt");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Field type: ?i32
    try testing.expect(has(s, "maybe_x: ?i32 = null"));
    // Serialize: presence bool + conditional value.
    try testing.expect(has(s, "try writer.beginOptionalMember(0, false, value.maybe_x != null);"));
    try testing.expect(has(s, "if (value.maybe_x) |_opt_maybe_x| {"));
    try testing.expect(has(s, "try writer.writeI32(_opt_maybe_x);"));
    // Non-optional unaffected.
    try testing.expect(has(s, "try writer.writeI32(value.y);"));
}

test "zig_backend: cdr @optional scalar deserialize scopes framing and sets null" {
    var out = try testGen(
        \\struct Opt { @optional long maybe_x; long y; };
    , "opt");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Deserialize: read bool, branch on presence. The decode temp is typed
    // exactly as the field's payload (see emitOptionalMemberDecode) so an
    // anon-`extern struct` sequence or an array dimension can't be dropped.
    try testing.expect(has(s, "if (_scope.present) {"));
    try testing.expect(has(s, "var _opt_maybe_x: @typeInfo(@TypeOf(out.maybe_x)).optional.child ="));
    try testing.expect(has(s, "out.maybe_x = _opt_maybe_x;"));
    try testing.expect(has(s, "out.maybe_x = null;"));
}

// ── split-file tests ──────────────────────────────────────────────────────────

test "zig_backend split: module gets own file and root re-exports" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(tmp_path);

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(
        \\module M { struct S { long x; }; };
    , ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();

    const opts = interface.Options{
        .input_stem = "mymod",
        .output_dir = tmp_path,
        .no_typesupport = true,
        .no_typeobject_support = true,
    };
    try generateSplitFiles(alloc, io, &ir_spec, opts);

    // M.zig contains the struct definition.
    const m_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/M.zig", .{tmp.sub_path});
    defer alloc.free(m_path);
    const m_content = try std.Io.Dir.cwd().readFileAlloc(io, m_path, alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(m_content);
    try testing.expect(has(m_content, "pub const S = extern struct {"));

    // mymod.zig re-exports M.
    const root_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/mymod.zig", .{tmp.sub_path});
    defer alloc.free(root_path);
    const root_content = try std.Io.Dir.cwd().readFileAlloc(io, root_path, alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(root_content);
    try testing.expect(has(root_content, "pub const M = @import(\"M.zig\");"));
}

test "zig_backend split: non-module items go in root file" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(tmp_path);

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    // No module — just a bare struct at the top level.
    var p = parser_mod.Parser.init(
        \\struct Point { long x; long y; };
    , ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();

    const opts = interface.Options{
        .input_stem = "geo",
        .output_dir = tmp_path,
        .no_typesupport = true,
        .no_typeobject_support = true,
    };
    try generateSplitFiles(alloc, io, &ir_spec, opts);

    // geo.zig should contain the struct inline (no module split).
    const root_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/geo.zig", .{tmp.sub_path});
    defer alloc.free(root_path);
    const root_content = try std.Io.Dir.cwd().readFileAlloc(io, root_path, alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(root_content);
    try testing.expect(has(root_content, "pub const Point = extern struct {"));
    // No module re-export lines (those look like: pub const M = @import("M.zig")).
    try testing.expect(!has(root_content, ".zig\");"));
}

test "zig_backend split: imported module names re-exported in root and imported in module files" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(tmp_path);

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(
        \\module App { struct Msg { long id; }; };
    , ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    // Simulate `import "base.idl";` having resolved module "Base".
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{"Base"});
    defer ir_spec.deinit();

    const opts = interface.Options{
        .input_stem = "application",
        .output_dir = tmp_path,
        .no_typesupport = true,
        .no_typeobject_support = true,
    };
    try generateSplitFiles(alloc, io, &ir_spec, opts);

    var diagnostic: std.Io.Writer.Allocating = .init(alloc);
    defer diagnostic.deinit();
    var conflict = opts;
    conflict.diagnostic = &diagnostic.writer;
    for ([_][]const u8{ "Base", "App" }) |stem| {
        conflict.input_stem = stem;
        try testing.expectError(error.SplitOutputNameCollision, generateSplitFiles(alloc, io, &ir_spec, conflict));
    }
    try testing.expect(has(diagnostic.written(), "split root 'Base.zig'"));
    try testing.expect(has(diagnostic.written(), "split root 'App.zig'"));

    // Root re-exports both the imported module and the local one.
    const root_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/application.zig", .{tmp.sub_path});
    defer alloc.free(root_path);
    const root_content = try std.Io.Dir.cwd().readFileAlloc(io, root_path, alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(root_content);
    try testing.expect(has(root_content, "pub const Base = @import(\"Base.zig\");"));
    try testing.expect(has(root_content, "pub const App = @import(\"App.zig\");"));

    // App.zig imports Base so cross-module references resolve.
    const app_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/App.zig", .{tmp.sub_path});
    defer alloc.free(app_path);
    const app_content = try std.Io.Dir.cwd().readFileAlloc(io, app_path, alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(app_content);
    try testing.expect(has(app_content, "const Base = @import(\"Base.zig\");"));
}

test "zig_backend single-file: imported module names emitted as @import lines" {
    // In single-file mode the generated {stem}.zig emits `const X = @import("X.zig")`
    // for each imported module.  The caller is responsible for ensuring X.zig exists
    // alongside the output file (e.g. by co-locating split-files output from the
    // imported IDL into the same output directory).
    var out = try testGenOpts(
        \\module App { struct Msg { long id; }; };
    , "app", .{
        .no_typesupport = true,
        .no_typeobject_support = true,
        .imports = &.{"Base"},
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const Base = @import(\"Base.zig\");"));
    // The local module is still emitted inline (not re-exported via @import).
    try testing.expect(has(s, "pub const App = struct {"));
}

test "zig_backend type_prefix: struct declaration prefixed" {
    var out = try testGenOpts("struct Foo { long x; };", "t", .{
        .no_typesupport = true,
        .no_typeobject_support = true,
        .type_prefix = "DDS_",
    });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const DDS_Foo = extern struct {"));
    try testing.expect(!has(out.items, "pub const Foo = extern struct {"));
}

test "zig_backend type_prefix: enum declaration prefixed" {
    var out = try testGenOpts("enum Color { RED, GREEN };", "t", .{
        .no_typesupport = true,
        .no_typeobject_support = true,
        .type_prefix = "DDS_",
    });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const DDS_Color = enum("));
}

test "zig_backend type_prefix: field type reference prefixed" {
    var out = try testGenOpts(
        \\struct Point { long x; long y; };
        \\struct Line { Point start; Point end; };
    , "t", .{
        .no_typesupport = true,
        .no_typeobject_support = true,
        .type_prefix = "DDS_",
    });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const DDS_Line = extern struct {"));
    try testing.expect(has(out.items, "start: DDS_Point"));
}

test "zig_backend type_prefix: module name not prefixed" {
    var out = try testGenOpts("module M { struct S { long x; }; };", "t", .{
        .no_typesupport = true,
        .no_typeobject_support = true,
        .type_prefix = "DDS_",
    });
    defer out.deinit(testing.allocator);
    // Module M should NOT be prefixed.
    try testing.expect(has(out.items, "pub const M = struct {"));
    // But type S inside it should be.
    try testing.expect(has(out.items, "pub const DDS_S = extern struct {"));
}

// ── PL_CDR generation ─────────────────────────────────────────────────────────

test "zig_backend pl_cdr: not emitted without --zig-pl-cdr" {
    var out = try testGenOpts("@mutable struct S { long x; long y; };", "t", .{
        .no_typeobject_support = true,
    });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "serializePlCdr"));
    try testing.expect(!has(out.items, "deserializeFromPlCdr"));
}

test "zig_backend pl_cdr: not emitted for non-mutable struct" {
    var out = try testGenOpts("@appendable struct S { long x; long y; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "serializePlCdr"));
    try testing.expect(!has(out.items, "deserializeFromPlCdr"));
}

test "zig_backend pl_cdr: serializePlCdr emitted for @mutable struct" {
    var out = try testGenOpts("@mutable struct S { long x; long y; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn serializePlCdr(writer: anytype, value: @This()) !void {"));
    try testing.expect(has(s, "reservePlParam(0)"));
    try testing.expect(has(s, "reservePlParam(1)"));
    try testing.expect(has(s, "patchPlParam(_ph0)"));
    try testing.expect(has(s, "patchPlParam(_ph1)"));
    try testing.expect(has(s, "writePlSentinel()"));
}

test "zig_backend pl_cdr: deserializeFromPlCdr emitted for @mutable struct" {
    var out = try testGenOpts("@mutable struct S { long x; long y; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deserializeFromPlCdr(out: *@This(), reader: anytype, allocator: std.mem.Allocator, mode: zidl_cdr.PlMode) !void {"));
    try testing.expect(has(s, "readPlParam(mode)"));
    // Vendor-specific PIDs (bit 0x8000, RTPS 2.5 §9.6.4.2.1) must never alias a
    // standard @id: the switch discriminant routes them to `else` up front.
    try testing.expect(has(s, "const _stdpid: u32 = if ((_p.pid & 0x8000) != 0) 0x1_0000 else _p.pid;"));
    try testing.expect(has(s, "switch (_stdpid) {"));
    try testing.expect(has(s, "seekTo(_p.end_pos)"));
    // Unknown-PID must-understand check is always emitted, retention is not.
    try testing.expect(has(s, "mode == .strict and (_p.pid & 0x4000) != 0) return error.UnknownMustUnderstand"));
    try testing.expect(!has(s, "unknown_params"));
    // Repeated-singleton detection is always emitted.
    try testing.expect(has(s, "var _seen_pl: [2]bool = @splat(false);"));
    try testing.expect(has(s, "if (mode == .strict and _seen_pl[0]) return error.DuplicateParameter;"));
    // Per-parameter boundary check after each decoded member.
    try testing.expect(has(s, "if (mode == .strict and reader.pos > _p.end_pos) return error.TruncatedParameter;"));
}

test "zig_backend pl_cdr: a must-understand @id up to the 0x7FFF boundary is accepted" {
    var out = try testGenOpts("@mutable struct S { @id(0x4014) string<256> tag; @id(0x7FFF) long x; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "16404 => {"));
    try testing.expect(has(out.items, "32767 => {"));
}

test "zig_backend pl_cdr: an @id above 0x7FFF is rejected (unreachable, and would collide with the vendor-PID sentinel at 0x1_0000)" {
    try testing.expectError(error.PlCdrMemberIdOutOfRange, testGenOpts(
        "@mutable struct S { @id(0x8000) long x; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    ));
    try testing.expectError(error.PlCdrMemberIdOutOfRange, testGenOpts(
        "@mutable struct S { @id(0x10000) long x; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    ));
    // Not rejected when no PL_CDR deserializer is generated for it.
    {
        var out = try testGenOpts(
            "@mutable struct S { @id(0x10000) long x; };",
            "t",
            .{ .no_typeobject_support = true },
        );
        defer out.deinit(testing.allocator);
        try testing.expect(!has(out.items, "deserializeFromPlCdr"));
    }
}

test "zig_backend pl_cdr: @pl_retain_unknown emits unknown_params field + retain/replay" {
    var out = try testGenOpts(
        "@mutable @pl_retain_unknown struct S { @id(1) long x; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "unknown_params: []zidl_cdr.RawParam = &.{},"));
    // serialize replays before the sentinel
    try testing.expect(has(s, "for (value.unknown_params) |_rp| try writer.writeRawParam(_rp.pid, _rp.bytes);"));
    // deserialize retains in the else arm and publishes the owned slice
    try testing.expect(has(s, "try _unknown.append(allocator, .{ .pid = _p.pid, .bytes = _rv });"));
    try testing.expect(has(s, "out.unknown_params = try _unknown.toOwnedSlice(allocator);"));
    // deinit frees it
    try testing.expect(has(s, "for (self.unknown_params) |_rp| alloc.free(_rp.bytes);"));
    // a populated `out` is rejected rather than leaked or cross-allocator-freed
    try testing.expect(has(s, "if (out.unknown_params.len != 0) return error.RetainedOutputNotEmpty;"));
}

test "zig_backend pl_cdr: @pl_retain_unknown ignored without --zig-pl-cdr" {
    var out = try testGenOpts(
        "@mutable @pl_retain_unknown struct S { @id(1) long x; };",
        "t",
        .{ .no_typeobject_support = true },
    );
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "unknown_params"));
}

test "zig_backend pl_cdr: @pl_retain_unknown + member named unknown_params is rejected" {
    // Only where the field is actually emitted.
    try testing.expectError(error.PlRetainUnknownFieldCollision, testGenOpts(
        "@mutable @pl_retain_unknown struct S { @id(1) long unknown_params; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    ));
    // Not rejected when no field is generated: no --zig-pl-cdr...
    {
        var out = try testGenOpts(
            "@mutable @pl_retain_unknown struct S { @id(1) long unknown_params; };",
            "t",
            .{ .no_typeobject_support = true },
        );
        out.deinit(testing.allocator);
    }
    // ...or not @mutable.
    {
        var out = try testGenOpts(
            "@pl_retain_unknown struct S { long unknown_params; };",
            "t",
            .{ .no_typeobject_support = true, .pl_cdr = true },
        );
        out.deinit(testing.allocator);
    }
}

test "zig_backend pl_cdr: @optional member skips sentinel in serialize" {
    var out = try testGenOpts("@mutable struct S { @optional long x; long y; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // @optional x: emit PID only when present
    try testing.expect(has(s, "if (value.x) |_opt_x|"));
    // y: always emitted
    try testing.expect(has(s, "reservePlParam(1)"));
}

test "zig_backend pl_cdr: explicit @id used as PID" {
    var out = try testGenOpts("@mutable struct S { @id(42) long x; long y; };", "t", .{
        .no_typeobject_support = true,
        .pl_cdr = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "reservePlParam(42)"));
    // Sequential numbering follows the explicit ID.
    try testing.expect(has(s, "reservePlParam(43)"));
}

// ── @pl_repeated ──────────────────────────────────────────────────────────────

test "zig_backend pl_cdr: @pl_repeated serialize: per-element loop" {
    var out = try testGenOpts(
        "@mutable struct S { @id(10) @pl_repeated sequence<long> items; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Per-element loop: field `items` now uses extern struct _buffer/_length.
    try testing.expect(has(s, "if (value.items._buffer) |_sb|"));
    try testing.expect(has(s, "for (_sb[0..value.items._length]) |_elem|"));
    // One reservePlParam per element (no index suffix).
    try testing.expect(has(s, "const _ph = try writer.reservePlParam(10)"));
    try testing.expect(has(s, "try writer.patchPlParam(_ph)"));
    try testing.expect(!has(s, "const _ph0 = try writer.reservePlParam(10)"));
}

test "zig_backend pl_cdr: @pl_repeated deserialize: append per PID occurrence" {
    var out = try testGenOpts(
        "@mutable struct S { @id(10) @pl_repeated sequence<long> items; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Switch on PID 10.
    try testing.expect(has(s, "10 => {"));
    // Grow-by-one: alloc new buffer, memcpy, write element.
    try testing.expect(has(s, "const _plen = out.items._length;"));
    try testing.expect(has(s, "const _pbuf = try allocator.alloc(i32, _plen + 1);"));
    try testing.expect(has(s, "_pbuf[_plen] = try reader.readI32();"));
}

test "zig_backend pl_cdr: @pl_repeated + @optional serialize" {
    var out = try testGenOpts(
        "@mutable struct S { @id(5) @optional @pl_repeated sequence<long> vals; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    // @optional wrapper uses the captured sequence.
    try testing.expect(has(s, "if (value.vals) |_seq_0|"));
    try testing.expect(has(s, "if (_seq_0._buffer) |_sb|"));
    try testing.expect(has(s, "const _ph = try writer.reservePlParam(5)"));
}

test "zig_backend pl_cdr: @pl_repeated + @optional deserialize" {
    var out = try testGenOpts(
        "@mutable struct S { @id(5) @optional @pl_repeated sequence<long> vals; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Must initialise the optional on first occurrence.
    try testing.expect(has(s, "if (out.vals == null) out.vals = .{}"));
    // Must grow by one using alloc+memcpy pattern.
    try testing.expect(has(s, "const _plen = out.vals.?._length;"));
}

test "zig_backend pl_cdr: @pl_repeated with struct element type" {
    var out = try testGenOpts(
        \\struct Point { long x; long y; };
        \\@mutable struct S { @id(1) @pl_repeated sequence<Point> pts; };
    , "t", .{ .no_typeobject_support = true, .pl_cdr = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Serialize: iterate via _buffer/_length.
    try testing.expect(has(s, "if (value.pts._buffer) |_sb|"));
    try testing.expect(has(s, "for (_sb[0..value.pts._length]) |_elem|"));
    try testing.expect(has(s, "try Point.serialize(writer, _elem)"));
    // Deserialize: alloc + deserializeInto.
    try testing.expect(has(s, "const _pbuf = try allocator.alloc(Point, _plen + 1);"));
    try testing.expect(has(s, "try Point.deserializeInto(&_pbuf[_plen], reader, allocator);"));
}

test "zig_backend pl_cdr: @pl_repeated with string element type" {
    var out = try testGenOpts(
        "@mutable struct S { @id(3) @pl_repeated sequence<string> strs; };",
        "t",
        .{ .no_typeobject_support = true, .pl_cdr = true },
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Serialize: iterate via _buffer/_length.
    try testing.expect(has(s, "if (value.strs._buffer) |_sb|"));
    try testing.expect(has(s, "for (_sb[0..value.strs._length]) |_elem|"));
    try testing.expect(has(s, "try writer.writeString(_elem)"));
    // Deserialize: alloc + readString.
    try testing.expect(has(s, "const _pbuf = try allocator.alloc([*:0]const u8, _plen + 1);"));
}

test "zig_backend: fixed<5,2> field type is f64 with zero default" {
    var out = try testGen("struct S { fixed<5,2> price; };", "fp");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "price: f64 = 0.0,"));
}

test "zig_backend: fixed<5,2> serialize emits writeFixed(5,2)" {
    var out = try testGen("struct S { fixed<5,2> price; };", "fp");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeFixed(5, 2, value.price);"));
    try testing.expect(has(s, "out.price = try reader.readFixed(5, 2);"));
}

test "zig_backend: fixed<4,0> (even digits) serialize emits writeFixed(4,0)" {
    var out = try testGen("struct S { fixed<4,0> qty; };", "fp");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeFixed(4, 0, value.qty);"));
    try testing.expect(has(s, "out.qty = try reader.readFixed(4, 0);"));
}

// ── Typed DataWriter / DataReader tests ───────────────────────────────────────

test "zig_backend: no typed DataWriter/DataReader by default for keyed struct" {
    var out = try testGen(
        \\@appendable struct ShapeType { @key string<128> color; long x; long y; long shapesize; };
    , "shape");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "DataWriter"));
    try testing.expect(!has(s, "DataReader"));
    try testing.expect(!has(s, "const _zzdds ="));
    try testing.expect(has(s, "pub fn serialize"));
}

test "zig_backend: selective parse for a non-leading key" {
    var out = try testGenOpts(
        \\@appendable struct Msg {
        \\    string<64> label;
        \\    @key long id;
        \\    sequence<octet> payload;
        \\};
    , "msg", .{});
    defer out.deinit(testing.allocator);
    const s = out.items;
    // selective-parse family
    try testing.expect(has(s, "pub const KEY_FIELD_MASK: FieldMask = (1 << 1);"));
    try testing.expect(has(s, "pub fn fieldIndex(name: []const u8) ?u6 {"));
    try testing.expect(has(s, "if (std.mem.eql(u8, name, \"payload\")) return 2;"));
    try testing.expect(has(s, "pub fn deserializeSelected(reader: anytype, want: FieldMask, out: *@This(), allocator: std.mem.Allocator) !void {"));
    try testing.expect(has(s, "if (want & (1 << 0) != 0) {"));
    // key-only helpers still emitted (the disposed-sample take path needs them)
    try testing.expect(has(s, "pub fn deserializeKeyInto(out: *@This(), reader: anytype, allocator: std.mem.Allocator) !void {"));
    try testing.expect(has(s, "pub fn keyCdr(value: *const @This(), xcdr2: bool, allocator: std.mem.Allocator) ![]u8 {"));
    try testing.expect(has(s, "pub fn projectKeyFromCdr(ctx: *anyopaque, _sample: []const u8, allocator: std.mem.Allocator) ?[]u8 {"));
    try testing.expect(has(s, "return _key_value.keyCdr(_reader.isXcdr2(), allocator) catch null;"));
}

test "zig_backend: keyless struct has no standalone key helpers" {
    // Nested key-value projection does not add a key to a keyless topic.
    var out = try testGen("struct NoKey { long x; long y; };", "nk");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "computeKeyHash"));
    try testing.expect(!has(s, "pub fn serializeKey("));
    try testing.expect(!has(s, "pub fn deserializeKeyInto("));
}

test "zig_backend: plain unbounded string field gets deinit/clone, general case" {
    // Parity fix: unlike sequences, plain unbounded strings used to only get
    // cleanup under --zig-generate-toml-config. No flag here.
    var out = try testGen(
        \\struct Note { string body; long id; };
    , "note");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {"));
    try testing.expect(has(s, "if (self.body.len != 0) alloc.free(self.body);"));
    try testing.expect(!has(s, "_toml_applied")); // not a toml-config struct
    try testing.expect(has(s, "pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {"));
    try testing.expect(has(s, "result.body = if (self.body.len != 0) try alloc.dupe(u8, self.body) else self.body;"));
}

test "zig_backend: literal defaults remain borrowed while decoded strings get cleanup" {
    // Untouched literal storage stays borrowed; decoded and cloned strings
    // are owned and must participate in cleanup, including failure paths.
    var out = try testGen(
        \\struct Cfg {
        \\    @default("unknown") string label;
        \\    string note;
        \\};
    , "cfg");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {"));
    try testing.expect(has(s, "self.label.ptr != _zidl_default_0.ptr) alloc.free(self.label)"));
    try testing.expect(has(s, "if (self.note.len != 0) alloc.free(self.note);"));
    try testing.expect(has(s, "pub fn clone(self: @This(), alloc: std.mem.Allocator) !@This() {"));
    try testing.expect(has(s, "result.label ="));
    try testing.expect(has(s, "result.note = if (self.note.len != 0) try alloc.dupe(u8, self.note) else self.note;"));
}

test "zig_backend: empty @default string field still gets cleanup outside toml config" {
    // Empty defaults need no identity guard; ordinary cleanup remains valid.
    var out = try testGen(
        \\struct Cfg2 { @default("") string label; };
    , "cfg2");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {"));
    try testing.expect(has(s, "if (self.label.len != 0) alloc.free(self.label);"));
}

test "zig_backend: non-empty @default string field is freed unless still its default under --zig-generate-toml-config" {
    // applyToml dupes every string field, so deinit and applyToml's own
    // free of the old value both tell a copy from the default by identity.
    var out = try testGenOpts(
        \\struct Cfg3 { @default("unknown") string label; };
    , "cfg3", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "if (self.label.len != 0 and self.label.ptr != _zidl_default_0.ptr) alloc.free(self.label);"));
    try testing.expect(!has(s, "_toml_applied"));
}

test "zig_backend: @default on non-optional field sets initializer" {
    var h = try testGen(
        \\struct Cfg {
        \\    @default(7400) unsigned short base_port;
        \\    @default(TRUE) boolean active;
        \\    @default("hello") string label;
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "base_port: u16 = 7400,"));
    try testing.expect(has(s, "active: bool = true,"));
    try testing.expect(has(s, "label: []const u8 = _zidl_default_2,"));
    try testing.expect(has(s, "const _zidl_default_2: []const u8 = \"hello\";"));
}

test "zig_backend: @optional with @default sets typed optional initializer" {
    var h = try testGen(
        \\struct Cfg {
        \\    @optional @default(42) long val;
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "val: ?i32 = 42,"));
}

test "zig_backend: @optional without @default initializes to null" {
    var h = try testGen(
        \\struct Cfg {
        \\    @optional long val;
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "val: ?i32 = null,"));
}

test "zig_backend: @optional array member keeps its dimension and ignores a scalar @default" {
    var h = try testGen(
        \\struct Cfg {
        \\    @optional octet a[16];
        \\    @optional @default(7) octet b[4];
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    // `?[N]T`, not `?T`; a scalar @default is not assignable to an array, so
    // (like a non-optional array) it is ignored and the field is `null`.
    try testing.expect(has(h.items, "a: ?[16]u8 = null,"));
    try testing.expect(has(h.items, "b: ?[4]u8 = null,"));
    try testing.expect(!has(h.items, "?[4]u8 = 7"));
}

test "zig_backend: @default float field sets initializer" {
    var h = try testGen(
        \\struct Cfg { @default(3.14) float speed; };
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "speed: f32 = 3.14,"));
}

test "zig_backend: @default char field emits character literal" {
    var h = try testGen(
        \\struct Cfg { @default('A') char c; };
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "c: u8 = 'A',"));
}

test "zig_backend: @default scoped_name emits identifier" {
    var h = try testGen(
        \\const long MY_MAX = 100;
        \\struct Cfg { @default(MY_MAX) long limit; };
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "limit: i32 = MY_MAX,"));
}

test "zig_backend: @default enum scoped_name emits enum tag" {
    var h = try testGen(
        \\enum Kind { FIRST, SECOND };
        \\struct Cfg { @default(SECOND) Kind kind; };
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "kind: Kind = .SECOND,"));
}

test "zig_backend: @default bitmask scoped_name emits bit constant" {
    var h = try testGen(
        \\bitmask Flags { READ, WRITE };
        \\struct Cfg { @default(WRITE) Flags flags; };
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "flags: Flags = Flags_WRITE,"));
}

test "zig_backend: @default module bitmask scoped_name emits module bit constant" {
    var h = try testGen(
        \\module DDS {
        \\    bitmask Flags { READ, WRITE };
        \\    struct Cfg { @default(WRITE) Flags mask; };
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "mask: DDS.Flags = DDS.Flags_WRITE,"));
}

test "zig_backend: struct with sequence field gets _free export under zig_generate_c_api" {
    var h = try testGenOpts(
        \\struct Policy { sequence<octet> value; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer h.deinit(testing.allocator);
    // Export function uses C name (qualified) and frees via the process-wide
    // registered allocator (falling back to c_allocator), not a hardcoded one.
    try testing.expect(has(h.items, "Policy_free"));
    try testing.expect(has(h.items, "callconv(.c)"));
    try testing.expect(has(h.items, "v.deinit(zidlCAbiFreeAllocator())"));
}

test "zig_backend: struct without sequence fields has no _free export" {
    var h = try testGenOpts(
        \\struct Simple { long x; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer h.deinit(testing.allocator);
    try testing.expect(!has(h.items, "_free"));
}

test "zig_backend: sequence typedef gets _free export when zig_generate_c_api" {
    var h = try testGenOpts(
        \\typedef sequence<string> StringSeq;
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "pub export fn StringSeq_free("));
    try testing.expect(has(h.items, "v.deinit(zidlCAbiFreeAllocator())"));
}

test "zig_backend: entity-sequence typedef _free routes through the registered allocator, not raw c_allocator" {
    // Regression guard for the ConditionSeq bug (WaitSet::wait()'s boxed
    // handle-sequence output): this branch previously hardcoded
    // std.heap.c_allocator.free(), crashing under a per-entity custom
    // allocator (zzdds_create_factory_with_allocator) with no way to know
    // which allocator produced the buffer -- see
    // zzdds/docs/design/generated-class-lifecycle-design.md.
    var out = try testGenOpts(
        \\interface Foo { void noop(); };
        \\typedef sequence<Foo> FooSeq;
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub export fn FooSeq_free("));
    try testing.expect(has(s, "zidlCAbiFreeAllocator().free(@as([*]?*anyopaque, @ptrCast(_b))[0..v._maximum])"));
    try testing.expect(!has(s, "std.heap.c_allocator.free(@as([*]?*anyopaque"));
}

test "zig_backend: --zig-generate-c-api-cdr-allocator opt-in flag gates zidl_cdr_get_allocator dependency" {
    // The default generated free path must work without linking libzidl_cdr.
    // Opting in routes frees through its registered allocator instead.
    var without_flag = try testGenOpts(
        \\interface Foo { void noop(); };
        \\typedef sequence<Foo> FooSeq;
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer without_flag.deinit(testing.allocator);
    const s_off = without_flag.items;
    try testing.expect(!has(s_off, "zidl_cdr_get_allocator"));
    try testing.expect(has(s_off, "fn zidlCAbiFreeAllocator() std.mem.Allocator {\n    return std.heap.c_allocator;\n}"));

    var with_flag = try testGenOpts(
        \\interface Foo { void noop(); };
        \\typedef sequence<Foo> FooSeq;
    , "t", .{ .zig_generate_c_api = true, .zig_generate_c_api_cdr_allocator = true, .no_typesupport = true, .no_typeobject_support = true });
    defer with_flag.deinit(testing.allocator);
    const s_on = with_flag.items;
    try testing.expect(has(s_on, "extern fn zidl_cdr_get_allocator() callconv(.c) ?*const zidl_bindings.ZidlAllocator;"));
    try testing.expect(has(s_on, "if (zidl_cdr_get_allocator()) |za| return zidl_bindings.toAllocator(za);"));

    // Both configurations still route generated free call *sites* through
    // the same-named wrapper -- only zidlCAbiFreeAllocator()'s own
    // definition (in the preamble) differs; every call site elsewhere in
    // this file is unaffected by the flag, by construction.
    try testing.expect(has(s_off, "zidlCAbiFreeAllocator().free(@as([*]?*anyopaque, @ptrCast(_b))[0..v._maximum])"));
    try testing.expect(has(s_on, "zidlCAbiFreeAllocator().free(@as([*]?*anyopaque, @ptrCast(_b))[0..v._maximum])"));
}

// ── Allocator hygiene: structural CI guard ──────────────────────────────────
//
// The `key_hashes`, `ConditionSeq`, and C-ABI-mirror-struct bugs (see
// zzdds/docs/design/generated-class-lifecycle-design.md) all had the same shape: a generated
// C-ABI free/allocation body hardcoded `std.heap.c_allocator` instead of
// routing through `zidlCAbiFreeAllocator()` (no entity in scope) or
// `_self.vtable.get_allocator(_self.ptr)` (entity in scope) -- and each was
// found independently, by inspection or by crash, not by any structural
// check. This test is that structural check: it reads this backend's own
// source and fails if a NEW unconditional `std.heap.c_allocator` hardcode
// shows up anywhere this file emits C-ABI-facing generated code, other than
// the one documented, legitimate case (`zidlCAbiFreeAllocator()`'s own
// fallback for "nothing registered"). Deliberately pure Zig (`@embedFile` +
// string scanning), not a shell `grep` step, so it runs identically across
// this repo's whole CI matrix (Linux/macOS/**Windows**, which has no `grep`)
// via the same `zig build test` every platform already runs.
//
// Scope: this backend (`zig.zig`) only -- confirmed via a full audit this
// session that `c.zig`'s generated C already routes free bodies through
// `zidl_cdr_free_*` (Phase 5, allocator-strategy.md), `cpp.zig`'s only
// `std.heap`-adjacent-looking hits are placement-`new` (unrelated to
// allocator choice), and `java.zig`'s several `malloc()` calls are
// transient per-call JNI marshaling scratch, explicitly out of this
// project's C-ABI-allocator-injection scope (allocator-strategy.md scopes
// that work to "the C and C++ gaps" only).
test "allocator hygiene: this backend's only hardcoded-default-allocator line is the documented no-registration fallback" {
    // Self-reference note: this test's own source unavoidably contains the
    // needle string (as the thing it searches for, and in this comment) --
    // scanning would trivially match itself. Fixed by only scanning source
    // *before* this test's own `test "allocator hygiene..."` line, found via
    // a distinctive marker below, rather than trying to heuristically
    // exclude every mention of the needle within this function's own body.
    const src = @embedFile("zig.zig");
    const self_marker = "test \"allocator hygiene: this backend's";
    const self_start = std.mem.indexOf(u8, src, self_marker) orelse
        @panic("allocator hygiene guard: couldn't find its own marker -- did this test's name change? Update self_marker to match.");
    const scanned = src[0..self_start];

    var it = std.mem.splitScalar(u8, scanned, '\n');
    var line_no: usize = 0;
    var code_hits: usize = 0;
    while (it.next()) |line| {
        line_no += 1;
        if (std.mem.indexOf(u8, line, "std.heap.c_allocator") == null) continue;
        const trimmed = std.mem.trim(u8, line, " \t");
        // Doc/line comments discussing the pattern in prose, not emitting
        // it (e.g. a `///` explaining the fallback).
        if (std.mem.startsWith(u8, trimmed, "///") or std.mem.startsWith(u8, trimmed, "//")) continue;
        // A `\\`-continuation string line whose own payload is a `//`
        // comment *emitted into generated code* (prose explaining the
        // fallback to a reader of the generated file, not a hardcode this
        // backend's own logic performs) -- e.g. `emitCApiMirrorPreamble`'s
        // doc-comment-in-generated-output for `zidlCAbiFreeAllocator()`.
        if (std.mem.startsWith(u8, trimmed, "\\\\//")) continue;
        // Other tests' negative-assertion regression guards (e.g. the
        // ConditionSeq test above) -- checking the *absence* of the old
        // hardcode in generated output, not emitting a new one.
        if (std.mem.indexOf(u8, line, "testing.expect") != null) continue;
        code_hits += 1;
        // The two allowed lines, both inside `emitCApiMirrorPreamble`'s
        // conditional `zidlCAbiFreeAllocator()` emission (see
        // --zig-generate-c-api-cdr-allocator's doc comment): the
        // no-registration fallback when the flag *is* passed (the same
        // line this test originally allow-listed), and the entire function
        // body when the flag is *not* passed (opt-in default: no
        // zidl_cdr_get_allocator() dependency at all, matching every
        // consumer's pre-this-session behavior -- see the Greptile
        // link-failure finding this flag was added to fix, zidl PR #45).
        // Any other hit -- a new hardcode, or either of these two exact
        // lines moved/reworded -- fails loudly rather than silently
        // passing, so a deliberate change to the allow-list is required,
        // not assumed.
        if (!std.mem.eql(u8, trimmed, "\\\\    return std.heap.c_allocator;")) {
            std.debug.print(
                "allocator hygiene guard: unexpected hardcoded-default-allocator line at zig.zig:{d}: {s}\n" ++
                    "  If this is a new, deliberately-hardcoded case, add it to this test's allow-list with\n" ++
                    "  a comment explaining why it must never route through zidlCAbiFreeAllocator()/an entity's\n" ++
                    "  own get_allocator() -- don't just widen the check to make it pass silently.\n",
                .{ line_no, line },
            );
            return error.UnexpectedHardcodedAllocator;
        }
    }
    try testing.expectEqual(@as(usize, 2), code_hits);
}

test "zig_backend: sequence typedef has no _free export without zig_generate_c_api" {
    var h = try testGenOpts(
        \\typedef sequence<octet> OctetSeq;
    , "t", .{ .no_typesupport = true, .no_typeobject_support = true });
    defer h.deinit(testing.allocator);
    try testing.expect(!has(h.items, "_free"));
}

test "zig_backend: as_Base vtable slot emitted for every direct base, unconditionally" {
    // Entity is the first declared base, TopicDescription the second —
    // deliberately mirroring dcps.idl's `Topic : Entity, TopicDescription`.
    // The second base's fields land at a non-zero offset within Topic's own
    // flattened Vtable, which is exactly why a raw pointer-reinterpretation
    // upcast (instead of this dedicated vtable slot) would silently misread
    // the wrong fields for it.
    var out = try testGenOpts(
        \\interface Entity {};
        \\interface TopicDescription {};
        \\interface Topic : Entity, TopicDescription {};
    , "t", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Present even without --zig-generate-c-api, matching deinit/get_c_abi_handle.
    try testing.expect(has(s, "as_Entity: *const fn (*anyopaque) Entity,"));
    try testing.expect(has(s, "as_TopicDescription: *const fn (*anyopaque) TopicDescription,"));
    // No export wrappers without --zig-generate-c-api.
    try testing.expect(!has(s, "fn Topic_as_Entity"));
    try testing.expect(!has(s, "fn Topic_as_TopicDescription"));
}

test "zig_backend: --zig-generate-c-api generates an as_Base export per direct base" {
    var out = try testGenOpts(
        \\interface Entity {};
        \\interface TopicDescription {};
        \\interface Topic : Entity, TopicDescription {};
    , "t", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "fn Topic_as_Entity(self: ?*anyopaque) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _self: Topic = zidl_bindings.unboxAs(Topic, self orelse return null);"));
    try testing.expect(has(s, "const _r = _self.vtable.as_Entity(_self.ptr);"));
    // Two separate export functions share the unbox line pattern; check both
    // bodies dispatch through their own `as_*` slot and box via the result's
    // own vtable, never a hardcoded one.
    try testing.expect(has(s, "fn Topic_as_TopicDescription(self: ?*anyopaque) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _r = _self.vtable.as_TopicDescription(_self.ptr);"));
    try testing.expect(has(s, "return _r.vtable.get_c_abi_handle(_r.ptr);"));
}

test "zig_backend: interface with no bases gets no as_Base slot" {
    var out = try testGenOpts(
        \\interface Standalone {};
    , "t", .{ .generate_interfaces = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "as_"));
}

// ── C-ABI mirror structs (--zig-generate-c-api) ───────────────────────────────
//
// Regression coverage for the create_participant_ex/set_default_participant_
// config/get_default_participant_config C-ABI struct-layout bug (found
// 2026-08-20 building zzdds-examples' participant-config example): the `-b c`
// backend independently emits a public header struct with plain `char *`
// strings, while the exported Zig wrapper functions used to reuse the
// internal Zig-native layout directly ([]const u8 strings, then also a hidden
// ownership flag toml config no longer adds).
// `structCApiLayoutDiffers`/`emitStructCApiMirror` generate a separate,
// genuinely extern-compatible `{Name}CAbi` mirror type + conversion functions
// so the exported signature matches what a real C/C++/Java caller builds.

test "zig_backend: a toml-config struct without strings gets no C-ABI mirror" {
    // Toml config adds nothing to the layout, so a struct without a string
    // or an @optional member keeps the C header's layout.
    var out = try testGenOpts(
        \\struct Cfg { long x; };
    , "t", .{
        .zig_generate_c_api = true,
        .zig_generate_toml_config = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const Cfg = extern struct {"));
    try testing.expect(!has(s, "_toml_applied"));
    try testing.expect(!has(s, "CfgCAbi"));
    try testing.expect(has(s, "pub fn applyToml("));
}

test "zig_backend: an empty struct, and one holding it, cross the C ABI in mirrors with C's placeholder byte" {
    var out = try testGenOpts(
        \\struct E { }; struct H { long a; E e; }; struct P { long a; };
        \\interface I { H f(in E e); };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const ECAbi = extern struct {\n    _zidl_empty: u8 = 0,\n};"));
    try testing.expect(has(s, "pub const HCAbi = extern struct {\n    a: i32 = 0,\n    e: ECAbi = .{},\n};"));
    // One with members has C's layout as it is.
    try testing.expect(!has(s, "PCAbi"));
}

test "zig_backend: a toml-config struct with a string gets a mirror for the string alone" {
    var out = try testGenOpts(
        \\struct Cfg { long x; string name; };
    , "t", .{
        .zig_generate_c_api = true,
        .zig_generate_toml_config = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "_toml_applied"));
    try testing.expect(has(s, "pub const CfgCAbi = extern struct {"));
    try testing.expect(has(s, "pub fn CfgFromCAbi(c: *const CfgCAbi) Cfg {"));
}

test "zig_backend: an @optional member, directly or in a member struct, gets a C-ABI mirror" {
    // `?T` against the header's `_present` bit: the layouts differ with or
    // without toml config, and without a string to add the flag.
    for ([_]bool{ false, true }) |toml| {
        var out = try testGenOpts(
            \\struct Limits { @optional unsigned long max; };
            \\struct Outer { Limits limits; long n; };
        , "t", .{
            .zig_generate_c_api = true,
            .zig_generate_toml_config = toml,
            .no_typesupport = true,
            .no_typeobject_support = true,
        });
        defer out.deinit(testing.allocator);
        const s = out.items;
        try testing.expect(!has(s, "_toml_applied"));
        try testing.expect(has(s, "pub const LimitsCAbi = extern struct {"));
        try testing.expect(has(s, "_present: u64 = 0,"));
        try testing.expect(has(s, "pub const OuterCAbi = extern struct {"));
        try testing.expect(has(s, "limits: LimitsCAbi"));
    }
}

test "zig_backend: an @external member or case is a pointer in its C-ABI mirror, with no present bit" {
    var out = try testGenOpts(
        \\struct Tgt { long n; string s; };
        \\struct Lone { @optional @external Tgt only; long tail; };
        \\struct Both { @external long trio[3]; @optional long count; };
        \\union U switch (long) { case 1: @external Tgt et; case 2: long v; };
        \\interface I { Lone f(in Lone val, inout Both b); U g(in U uv); };
    , "t", .{
        .zig_generate_c_api = true,
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // C holds an absent @optional @external member as NULL: Lone has no
    // `_present` word, and Both's count takes bit 0.
    try testing.expect(has(s, "pub const LoneCAbi = extern struct {\n    only: ?*TgtCAbi = null,\n    tail: i32 = 0,\n};"));
    try testing.expect(has(s, "trio: ?*[3]i32 = null,"));
    try testing.expect(has(s, "if (c._present & (@as(u64, 1) << 0) != 0) out.count = c.count;"));
    try testing.expect(has(s, "out._present |= (@as(u64, 1) << 0);"));
    try testing.expect(!has(s, "<< 1)"));
    // Each pointee is allocated, zeroed (To) and freed through the C ABI's
    // allocator, and converted as a member of its type would be.
    try testing.expect(has(s, "if (zidlCAbiFreeAllocator().create(@TypeOf(out.only.?.*))) |_xp| {"));
    try testing.expect(has(s, "@memset(std.mem.asBytes(_xp), 0);"));
    try testing.expect(has(s, "TgtToCAbi(&_xs.*, &_xp.*);"));
    try testing.expect(has(s, "_xp.* = TgtFromCAbi(&_xs.*);"));
    try testing.expect(has(s, "TgtCAbiFree(&_xp.*);"));
    try testing.expect(has(s, "zidlCAbiFreeAllocator().destroy(_xp);"));
    // A case's pointer is the active field first.
    try testing.expect(has(s, "et: ?*TgtCAbi,"));
    try testing.expect(has(s, "out._u = .{ .et = null };"));
}

test "zig_backend: an array of a struct with an @optional member gets a mirror converted per element" {
    var out = try testGenOpts(
        \\struct Limits { @optional long max; };
        \\struct Outer { Limits limits[2][3]; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "limits: [2][3]LimitsCAbi = @splat(@splat(.{})),"));
    try testing.expect(has(s, "for (&out.limits, &c.limits) |*_o0, *_i0| {"));
    try testing.expect(has(s, "for (_o0, _i0) |*_o1, *_i1| {"));
    try testing.expect(has(s, "_o.* = LimitsFromCAbi(_i);"));
    try testing.expect(has(s, "LimitsToCAbi(_i, _o);"));
    try testing.expect(has(s, "LimitsCAbiFree(_o);"));
}

test "zig_backend: an @optional array of non-scalars crosses the C ABI element by element under its bit" {
    var out = try testGenOpts(
        \\struct E { }; struct Cfg { @optional string names[2]; @optional E items[2]; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "@compileError"));
    try testing.expect(has(s, "names: [2]?[*:0]const u8 = @splat(null),"));
    try testing.expect(has(s, "items: [2]ECAbi = @splat(.{}),"));
    try testing.expect(has(s, "for (&out.items.?, &c.items) |*_o0, *_i0| {"));
    try testing.expect(has(s, "_o.* = EFromCAbi(_i);"));
    try testing.expect(has(s, "for (&out.items, &v.items.?) |*_o0, *_i0| {"));
    try testing.expect(has(s, "EToCAbi(_i, _o);"));
    try testing.expect(has(s, "    if (out._present & (@as(u64, 1) << 0) != 0) {"));
    try testing.expect(has(s, "zidlCAbiFreeCStr(_o.*);"));
}

test "zig_backend: a toml-config struct holding one with a string delegates its cleanup" {
    var out = try testGenOpts(
        \\struct Inner { string label; };
        \\struct Outer { Inner inner; long n; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const outer = s[std.mem.indexOf(u8, s, "pub const Outer = ").?..];
    const inner = s[std.mem.indexOf(u8, s, "pub const Inner = ").?..std.mem.indexOf(u8, s, "pub const Outer = ").?];
    try testing.expect(!has(s, "_toml_applied"));
    try testing.expect(has(inner, "if (self.label.len != 0) alloc.free(self.label);"));
    // Outer's deinit and clone delegate to Inner's.
    try testing.expect(has(outer, "self.inner.deinit(alloc);"));
}

test "zig_backend: a union's string case is freed without a toml flag" {
    var out = try testGenOpts(
        \\union U switch (long) { case 1: string text; case 2: long n; };
        \\struct Holder { U u; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "_toml_applied"));
    try testing.expect(has(s, "if (self._u.text.len != 0) alloc.free(self._u.text);"));
}

test "zig_backend: C-ABI mirror generated for an unbounded-string struct without toml config" {
    // The string-layout half of the bug is independent of --zig-generate-
    // toml-config -- confirmed for real against dcps.idl's
    // TopicBuiltinTopicData, which never goes through toml config at all.
    var out = try testGenOpts(
        \\struct Named { string name; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const NamedCAbi = extern struct {"));
    try testing.expect(has(s, "name: ?[*:0]const u8 = null,"));
    try testing.expect(has(s, "out.name = if (c.name) |_p| (zidlCAbiFreeAllocator().dupe(u8, std.mem.span(_p)) catch \"\") else \"\";"));
    try testing.expect(has(s, "out.name = zidlCAbiDupeCStr(v.name);"));
    try testing.expect(has(s, "zidlCAbiFreeCStr(out.name);"));
    try testing.expect(!has(s, "out._toml_applied = true;"));
}

test "zig_backend: no C-ABI mirror for a plain scalar struct" {
    // The common case: neither trigger applies, so the exported wrapper
    // keeps using the internal type directly, same as before this feature.
    // (Not a bare "CAbi" substring check: --zig-generate-c-api's shared
    // preamble always emits zidlCAbiDupeCStr/zidlCAbiFreeCStr regardless of
    // whether this particular struct needs a mirror.)
    var out = try testGenOpts(
        \\struct Plain { long x; boolean y; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "PlainCAbi"));
    try testing.expect(!has(out.items, "FromCAbi"));
    try testing.expect(!has(out.items, "ToCAbi"));
}

test "zig_backend: standalone _free export routes through the C-ABI mirror when one exists" {
    // emitStructCApiFree is a separate export from emitCApiOp's operation
    // wrappers -- the exact site the fix's last bug lived in (found via a
    // real SIGSEGV in zzdds_DomainParticipantConfig_free, diagnosed with
    // `gdb bt full`): it must also take/free the mirror type, not call
    // `v.deinit()` directly against a mirror-shaped caller value.
    var out = try testGenOpts(
        \\struct Named { string name; sequence<long> nums; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub export fn Named_free(v: *NamedCAbi) callconv(.c) void { NamedCAbiFree(v); }"));
    try testing.expect(!has(s, "v.deinit(std.heap.c_allocator)"));
}

test "zig_backend: C-ABI mirror _present bit index follows optional-field declaration order" {
    var out = try testGenOpts(
        \\struct Cfg { string name; @optional long a; long mid; @optional long b; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_present: u64 = 0,"));
    try testing.expect(has(s, "if (c._present & (@as(u64, 1) << 0) != 0) out.a = c.a;"));
    try testing.expect(has(s, "if (c._present & (@as(u64, 1) << 1) != 0) out.b = c.b;"));
    try testing.expect(has(s, "if (v.a) |_val| { out.a = _val; out._present |= (@as(u64, 1) << 0); }"));
    try testing.expect(has(s, "if (v.b) |_val| { out.b = _val; out._present |= (@as(u64, 1) << 1); }"));
}

test "zig_backend: C-ABI mirror gives each optional scalar its own type's zero value" {
    var out = try testGenOpts(
        \\struct Cfg { string name; @optional boolean on; @optional double ratio; @optional long n; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "on: bool = false,"));
    try testing.expect(has(s, "ratio: f64 = 0.0,"));
    try testing.expect(has(s, "n: i32 = 0,"));
}

test "zig_backend: C-ABI mirror clones sequence fields instead of shallow-copying" {
    // Regression guard for a real bug found while implementing this: a plain
    // assignment here shallow-copies the buffer pointer, leaving the mirror
    // and the internal value sharing one allocation -- a double-free the
    // moment either side's deinit/CAbiFree runs. An anonymous sequence is a
    // type of its own on each side, so the preamble's generic clone copies it.
    var out = try testGenOpts(
        \\typedef sequence<long> Nums;
        \\struct Named { string name; sequence<long> nums; Nums named; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "out.nums = zidlCAbiSeqClone(@TypeOf(out.nums), &c.nums);"));
    try testing.expect(has(s, "out.nums = zidlCAbiSeqClone(@TypeOf(out.nums), &v.nums);"));
    try testing.expect(has(s, "zidlCAbiSeqDeinit(&out.nums);"));
    try testing.expect(has(s, "out.named = c.named.clone(zidlCAbiFreeAllocator()) catch .{};"));
    try testing.expect(has(s, "out.named.deinit(zidlCAbiFreeAllocator());"));
}

test "zig_backend: C-ABI mirror struct containing another mirror-needing struct converts recursively" {
    // A mirror-needing struct's field can itself be a struct that needs
    // its own mirror (e.g. a real dcps.idl builtin-topic-data struct
    // nesting a QoS policy that happened to grow an unbounded string) --
    // this is the one path where a bug (skipping the nested conversion,
    // double-freeing the nested struct, dropping its own _present bits)
    // wouldn't be caught by any of the single-level tests above, since
    // they all use flat structs. No existing zzdds.idl/dcps.idl struct
    // actually nests two mirror-needing structs today, but the generator
    // must still be correct for one that does.
    var out = try testGenOpts(
        \\struct Inner { string label; };
        \\struct Outer { Inner inner; string name; };
    , "t", .{ .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;

    // Both structs get their own mirror -- Inner because of its own
    // string field, Outer both for its own `name` and for containing Inner.
    try testing.expect(has(s, "pub const InnerCAbi = extern struct {"));
    try testing.expect(has(s, "pub const OuterCAbi = extern struct {"));
    // Outer's mirror field for `inner` is InnerCAbi, not the internal Inner
    // type -- otherwise OuterCAbi wouldn't be a genuinely extern-compatible
    // struct (Inner's own `[]const u8 label` field isn't C-ABI-safe).
    try testing.expect(has(s, "inner: InnerCAbi = .{},"));

    // All three directions recurse through Inner's own conversion
    // functions -- never a raw field copy (which would either not compile,
    // for InnerCAbi vs Inner type mismatch, or alias/double-free Inner's
    // owned string across the two sides).
    try testing.expect(has(s, "out.inner = InnerFromCAbi(&c.inner);"));
    try testing.expect(has(s, "InnerToCAbi(&v.inner, &out.inner);"));
    try testing.expect(has(s, "InnerCAbiFree(&out.inner);"));
}

test "zig_backend: --zig-generate-c-api struct in/inout params route through the C-ABI mirror" {
    var out = try testGenOpts(
        \\struct Named { string name; };
        \\interface Iface {
        \\    void set_val(in Named v);
        \\    void update_val(inout Named v);
        \\};
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // `in` mirror params are nullable (null == "use the type default"),
    // same convention as every other optional struct in-param.
    try testing.expect(has(s, "fn Iface_set_val(self: ?*anyopaque, v: ?*const NamedCAbi) callconv(.c) void {"));
    try testing.expect(has(s, "var _mir_v: Named = if (v) |_m| NamedFromCAbi(_m) else .{};"));
    try testing.expect(has(s, "_self.vtable.set_val(_self.ptr, &_mir_v);"));

    // `inout`: the caller's value is a real, meaningful input (read then
    // overwritten), so it's converted via FromCAbi same as `in`.
    try testing.expect(has(s, "fn Iface_update_val(self: ?*anyopaque, v: *NamedCAbi) callconv(.c) void {"));
    try testing.expect(has(s, "var _mir_v: Named = NamedFromCAbi(v);"));
    try testing.expect(has(s, "_self.vtable.update_val(_self.ptr, &_mir_v);"));
    try testing.expect(has(s, "NamedToCAbi(&_mir_v, v);"));
}

test "zig_backend: --zig-generate-c-api struct out mirror param starts from the type default, not FromCAbi'd garbage" {
    // Regression guard: a plain `out` param's caller-supplied storage is
    // uninitialized/write-only by IDL convention -- the callee doesn't need
    // to read it. FromCAbi-ing it anyway (as `inout` correctly does) would
    // interpret garbage bytes as a valid mirror value: a bad string
    // pointer scanned by std.mem.span, a corrupt sequence length driving an
    // out-of-bounds clone, etc.
    var out = try testGenOpts(
        \\struct Named { string name; };
        \\interface Iface {
        \\    void get_val(out Named v);
        \\};
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "fn Iface_get_val(self: ?*anyopaque, v: *NamedCAbi) callconv(.c) void {"));
    try testing.expect(has(s, "var _mir_v: Named = .{};"));
    try testing.expect(!has(s, "var _mir_v: Named = NamedFromCAbi(v);"));
    // The post-call write-back (`NamedToCAbi(&_mir_v, v)`) frees `v`'s
    // *existing* contents first, internally -- but `v` is the same
    // uninitialized caller storage `_mir_v` above was built to avoid
    // reading. It must be reset to the mirror type's zero value before
    // that write-back runs, so freeing it is a safe no-op instead of
    // scanning/freeing garbage pointers.
    try testing.expect(has(s, "v.* = .{};"));
    try testing.expect(has(s, "_self.vtable.get_val(_self.ptr, &_mir_v);"));
    try testing.expect(has(s, "NamedToCAbi(&_mir_v, v);"));
}

test "zig_backend: --zig-generate-c-api by-value struct return routes through the C-ABI mirror" {
    // Regression guard: cApiExportRetType previously fell through to the
    // internal (non-mirror) type for any non-entity return, leaving the
    // exported function's return type disagreeing with what `-b c`
    // independently declares for the same struct -- the exact mismatch
    // this whole mechanism exists to close, just on the return path
    // instead of a param. No real zzdds.idl/dcps.idl operation returns a
    // mirror-needing struct by value today (all six real cases pass it via
    // `inout`), but the generator must still be correct for one that does.
    var out = try testGenOpts(
        \\struct Named { string name; };
        \\interface Iface {
        \\    Named get_val();
        \\};
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "fn Iface_get_val(self: ?*anyopaque) callconv(.c) NamedCAbi {"));
    try testing.expect(has(s, "var _r = _self.vtable.get_val(_self.ptr);"));
    try testing.expect(has(s, "var _mir_ret: NamedCAbi = .{};"));
    try testing.expect(has(s, "NamedToCAbi(&_r, &_mir_ret);"));
    try testing.expect(has(s, "return _mir_ret;"));
    // Named has a string field, so structNeedsCleanup(Named) is true --
    // the internal by-value return must be freed after conversion, since
    // ToCAbi only reads it (converts into a fresh mirror copy). `_r` is the
    // entity's own operation return value (`_self.vtable.get_val(...)`
    // above), not conversion scratch -- per this codebase's allocator
    // convention, any owned fields on it were allocated via the entity's
    // own (possibly per-entity-custom) allocator, so freeing it must go
    // through that same entity's `get_allocator()`, not a hardcoded or
    // process-wide one -- same bug class as the ConditionSeq fix's root
    // cause, found here by design-review reading rather than a crash.
    try testing.expect(has(s, "_r.deinit(_self.vtable.get_allocator(_self.ptr));"));
    try testing.expect(!has(s, "_r.deinit(std.heap.c_allocator)"));
}

// ── --zig-generate-toml-config ────────────────────────────────────────────────
//
// Full functional correctness (compiles + runs against a hand-written duck-typed
// table, exercises every supported field kind plus both error paths) was verified
// out-of-tree during development; these are lightweight regression guards over
// the generated source shape.

test "toml config: scalar fields call the expected accessors" {
    var out = try testGenOpts(
        \\struct Cfg {
        \\    @default(TRUE) boolean enabled;
        \\    @default(5) unsigned short base;
        \\    @default(1.5) float gain;
        \\    @default("hi") string label;
        \\};
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn applyToml(self: *@This(), alloc: std.mem.Allocator, table: anytype) !void {"));
    try testing.expect(has(s, "if (try table.getBool(\"enabled\")) |_v| self.enabled = _v;"));
    try testing.expect(has(s, "if (try table.getInt(\"base\")) |_v| self.base = std.math.cast(u16, _v) orelse return error.InvalidValue;"));
    try testing.expect(has(s, "if (try table.getFloat(\"gain\")) |_v| self.gain = @floatCast(_v);"));
    try testing.expect(has(s, "const _new_label = try alloc.dupe(u8, (try table.getString(\"label\")) orelse self.label);"));
    try testing.expect(has(s, "if (self.label.len != 0 and self.label.ptr != _zidl_default_3.ptr) alloc.free(self.label);"));
    try testing.expect(has(s, "self.label = _new_label;"));
}

test "toml config: enum field dispatches through the generated fromString helper" {
    var out = try testGenOpts(
        \\enum Kind { KIND_A, KIND_B };
        \\struct Cfg { @default(KIND_A) Kind kind; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "if (try table.getString(\"kind\")) |_v| self.kind = Kind_fromString(_v) orelse return error.InvalidValue;"));
}

test "toml config: nested struct field recurses via getTable + applyToml" {
    var out = try testGenOpts(
        \\struct Inner { @default(1) unsigned short x; };
        \\struct Outer { Inner inner; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "try self.inner.applyToml(alloc, (try table.getTable(\"inner\")) orelse @TypeOf(table){});"));
}

test "toml config: sequence<string> field builds a released buffer from getStringArray" {
    var out = try testGenOpts(
        \\typedef sequence<string> StringSeq;
        \\struct Cfg { StringSeq items; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "if (try table.getStringArray(\"items\")) |_arr| {"));
    try testing.expect(has(s, "_buf[_n] = (try alloc.dupeSentinel(u8, _s, 0)).ptr;"));
    try testing.expect(has(s, "self.items = .{ ._buffer = _buf.ptr, ._length = @intCast(_arr.len), ._maximum = @intCast(_arr.len), ._release = true };"));
}

test "toml config: unsupported field kinds compile-error instead of silently mishandling" {
    var out = try testGenOpts(
        \\struct Cfg { long v[3]; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "@compileError(\"--zig-generate-toml-config does not support this field type ('Cfg.v')\");"));
}

test "toml config: optional field has no special-cased handling (plain assignment covers it)" {
    var out = try testGenOpts(
        \\struct Cfg { @optional unsigned long maybe; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "if (try table.getInt(\"maybe\")) |_v| self.maybe = std.math.cast(u32, _v) orelse return error.InvalidValue;"));
}

test "toml config: alloc is discarded for an all-integer struct (self/table are genuinely used, so not discarded)" {
    var out = try testGenOpts(
        \\struct Cfg { @default(1) unsigned short x; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_ = alloc;"));
    try testing.expect(!has(s, "_ = self;"));
    try testing.expect(!has(s, "_ = table;"));
}

test "toml config: alloc is NOT discarded when a string field needs it" {
    var out = try testGenOpts(
        \\struct Cfg { @default("") string name; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "_ = alloc;"));
}

test "toml config: a struct with no members discards all three parameters" {
    var out = try testGenOpts(
        \\struct Empty {};
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_ = self;"));
    try testing.expect(has(s, "_ = alloc;"));
    try testing.expect(has(s, "_ = table;"));
}

test "toml config: an empty-default string is freed whenever non-empty, without an ownership flag" {
    var out = try testGenOpts(
        \\struct Cfg { @default("") string name; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "_toml_applied"));
    // In deinit and in applyToml's free of the old value.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "if (self.name.len != 0) alloc.free(self.name);"));
}

test "toml config: deinit frees a string unless it is still its static default" {
    var out = try testGenOpts(
        \\struct Cfg { @default("default") string name; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const deinit_body = s[std.mem.indexOf(u8, s, "pub fn deinit(").?..];
    try testing.expect(std.mem.startsWith(u8, deinit_body[std.mem.indexOf(u8, deinit_body, "if (").?..], "if (self.name.len != 0 and self.name.ptr != _zidl_default_0.ptr) alloc.free(self.name);"));
}

test "toml config: sequence field is reset to .{} immediately after freeing the old buffer" {
    var out = try testGenOpts(
        \\typedef sequence<string> StringSeq;
        \\struct Cfg { StringSeq items; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // The reset must appear between the free-old-buffer block and the
    // allocation of the replacement, so a failure allocating the replacement
    // never leaves self.items pointing at freed memory.
    const free_stmt = std.mem.indexOf(u8, s, "alloc.free(_ob[0..self.items._maximum]);").?;
    const reset_stmt = std.mem.indexOf(u8, s, "self.items = .{};").?;
    const alloc_stmt = std.mem.indexOf(u8, s, "const _buf = try alloc.alloc([*:0]const u8, _arr.len);").?;
    try testing.expect(free_stmt < reset_stmt);
    try testing.expect(reset_stmt < alloc_stmt);
}

test "toml config: clone dupes a default string, so the result owns it" {
    var out = try testGenOpts(
        \\struct Cfg { @default("default") string name; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Even an untouched T{}'s default is copied: the result's string is not
    // the literal, so its deinit frees it.
    const clone_fn_body = s[std.mem.indexOf(u8, s, "pub fn clone(self: @This()").?..];
    try testing.expect(has(clone_fn_body, "result.name = if (self.name.len != 0) try alloc.dupe(u8, self.name) else self.name;"));
}

test "toml config: typedef-of-string field gets direct free/dupe handling, not a .deinit() delegate" {
    var out = try testGenOpts(
        \\typedef string Name;
        \\struct Cfg { @default("x") Name label; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // applyToml already dupes it like any other string (resolveTomlTypeRef
    // already unwrapped typedefs) — this test is about deinit/clone catching up.
    try testing.expect(has(s, "if (self.label.len != 0 and self.label.ptr != _zidl_default_0.ptr) alloc.free(self.label);"));
    try testing.expect(has(s, "result.label = if (self.label.len != 0) try alloc.dupe(u8, self.label) else self.label;"));
    try testing.expect(has(s, "errdefer if (result.label.len != 0) alloc.free(result.label);"));
    // Must NOT try to delegate to a .deinit()/.clone() a `[]const u8` alias doesn't have.
    try testing.expect(!has(s, "self.label.deinit(alloc)"));
    try testing.expect(!has(s, "self.label.clone(alloc)"));
}

test "toml config: typedef-of-struct-with-string gets lifecycle helpers via the existing delegate path" {
    var out = try testGenOpts(
        \\struct Inner { @default("x") string label; };
        \\typedef Inner InnerAlias;
        \\struct Outer { InnerAlias wrapped; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Outer must get deinit/clone at all (previously: typeRefHasUnboundedString
    // didn't recurse into a typedef's struct target, so structNeedsCleanup
    // never saw this field and Outer got no lifecycle helpers whatsoever).
    try testing.expect(has(s, "self.wrapped.deinit(alloc);"));
    try testing.expect(has(s, "result.wrapped = try self.wrapped.clone(alloc);"));
    try testing.expect(has(s, "errdefer result.wrapped.deinit(alloc);"));
}

test "toml config: inherited base struct is populated, cleaned up, and cloned" {
    var out = try testGenOpts(
        \\struct Base { @default("base-default") string base_label; };
        \\struct Derived : Base { @default(1) unsigned short extra; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const derived_start = std.mem.indexOf(u8, s, "pub const Derived").?;
    const derived = s[derived_start..];
    // applyToml: base delegate call must appear, using the SAME table (flat,
    // not nested — inheritance is IS-A, unlike a HAS-A struct field).
    try testing.expect(has(derived, "try self._base.applyToml(alloc, table);"));
    // deinit/clone must recurse into the base too (previously: structNeedsCleanup
    // only checked s.members, never s.base, so Derived got no lifecycle helpers
    // at all despite Base owning a heap string).
    try testing.expect(has(derived, "self._base.deinit(alloc);"));
    try testing.expect(has(derived, "result._base = try self._base.clone(alloc);"));
    try testing.expect(has(derived, "errdefer result._base.deinit(alloc);"));
}

test "toml config: a typedef with array dimensions is still rejected, not treated as a plain string" {
    var out = try testGenOpts(
        \\typedef string Names[3];
        \\struct Cfg { Names v; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "@compileError(\"--zig-generate-toml-config does not support this field type ('Cfg.v')\");"));
}

test "toml config: applyToml frees a just-duped string field if a later field fails" {
    var out = try testGenOpts(
        \\struct Cfg { @default("x") string name; @default(1) unsigned short num; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // The errdefer for `name` must appear right after its dupe statement,
    // before `num`'s statement — so it's registered (and can fire on num's
    // failure) regardless of declaration order relative to other fields.
    const dupe_stmt = std.mem.indexOf(u8, s, "const _new_name = try alloc.dupe").?;
    const errdefer_stmt = std.mem.indexOf(u8, s, "if (self.name.len != 0) {").?;
    const port_stmt = std.mem.indexOf(u8, s, "self.num = std.math.cast").?;
    try testing.expect(dupe_stmt < errdefer_stmt);
    try testing.expect(errdefer_stmt < port_stmt);
    try testing.expect(has(s, "alloc.free(self.name);"));
    try testing.expect(has(s, "self.name = \"\";"));
}

test "toml config: string re-application frees the previous allocation, without a use-after-free on the fallback read" {
    var out = try testGenOpts(
        \\struct Cfg { @default("x") string name; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    // Scoped to applyToml specifically — deinit's own identical check
    // appears earlier in the file and would otherwise be mistaken for this one.
    const apply_fn_start = std.mem.indexOf(u8, out.items, "pub fn applyToml(self: *@This()").?;
    const s = out.items[apply_fn_start..];
    // Ordering matters: dupe into a temporary FIRST (from the still-valid
    // current value, including the TOML-absent `orelse self.name` fallback),
    // THEN free the old value, THEN assign — freeing before duping would make
    // the `orelse self.name` fallback a use-after-free read.
    const dupe_stmt = std.mem.indexOf(u8, s, "const _new_name = try alloc.dupe(u8, (try table.getString(\"name\")) orelse self.name);").?;
    const free_stmt = std.mem.indexOf(u8, s, "if (self.name.len != 0 and self.name.ptr != _zidl_default_0.ptr) alloc.free(self.name);").?;
    const assign_stmt = std.mem.indexOf(u8, s, "self.name = _new_name;").?;
    try testing.expect(dupe_stmt < free_stmt);
    try testing.expect(free_stmt < assign_stmt);
}

test "toml config: one unsupported field makes the whole body a single compileError (no unreachable-code statements after it)" {
    var out = try testGenOpts(
        \\struct Cfg { long v[3]; @default(1) unsigned short x; };
    , "t", .{ .zig_generate_toml_config = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "@compileError(\"--zig-generate-toml-config does not support this field type ('Cfg.v')\");"));
    // The supported field's statement must NOT appear — nothing follows the
    // compileError in the generated body, since that would be unreachable code.
    try testing.expect(!has(s, "self.x = std.math.cast"));
}

test "zig_backend: nested collections, array typedefs and bounded-sequence elements" {
    // In-process twin of test/integration/xcdr_known_answer (which runs the
    // installed generator): pins the shapes the nested/DHEADER codegen emits.
    var out = try testGen(
        \\typedef sequence<long> LongSeq;
        \\typedef sequence<sequence<string> > StrSeqSeq;
        \\typedef long Triple[3];
        \\struct Named { string label; };
        \\union Choice switch (long) { case 1: long i; case 2: string s; };
        \\union Holder switch (long) { case 1: sequence<sequence<long> > rows; };
        \\struct S {
        \\    sequence<sequence<long> > n;
        \\    sequence<string<5>, 3> bs;
        \\    sequence<string<5> > ubs;
        \\    sequence<LongSeq, 2> bts;
        \\    sequence<Triple, 2> bta;
        \\    sequence<sequence<long>, 2> bsq;
        \\    sequence<Named, 2> bn;
        \\    sequence<Choice, 2> bu;
        \\    string sa[2];
        \\    Triple ta[2];
        \\    @optional sequence<sequence<long> > on;
        \\    StrSeqSeq t;
        \\};
    , "nest");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Unbounded nested: element type derived from the field; partial elements released.
    try testing.expect(has(s, "zidl_bindings.SeqElem(@TypeOf(out.n))"));
    try testing.expect(has(s, "errdefer zidl_bindings.deinitOwned(_se, allocator);"));
    // Inner loops are depth-qualified.
    try testing.expect(has(s, "const _n1 = try reader.readU32();"));
    // Bounded elements of any kind decode through a temporary.
    try testing.expect(has(s, "var _ev1: zidl_bindings.SeqElem(@TypeOf(out.bta)) ="));
    // Unbounded sequences of bounded strings keep inline elements.
    try testing.expect(has(s, "?[*]zidl_cdr.BoundedArray(u8, 5)"));
    // Collection DHEADERs: strings in arrays / sequences of structs, never for Triple arrays.
    try testing.expect(has(s, "const _cdh = try writer.reserveDheaderMaybe();"));
    try testing.expect(has(s, "try reader.readMutableDheader()"));
    // Generic ownership for nested / array members, including optional and union cases.
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&self.n, alloc);"));
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&self._u.rows, alloc);"));
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&result.on.?, alloc);"));
    // Typedef'd sequence of nested elements releases / clones them generically.
    try testing.expect(has(s, "for (_buf[0..self._length]) |*_e| zidl_bindings.deinitOwned(_e, alloc);"));
    try testing.expect(has(s, "_buf[_n] = try zidl_bindings.cloneOwned(_src, alloc);"));
}

test "toml config rejects generated authoring declaration collisions" {
    try testing.expectError(error.TomlGeneratedNameCollision, testGenOpts(
        "struct Cfg { long toml_fields; };",
        "t",
        .{ .zig_generate_authoring = true, .no_typesupport = true, .no_typeobject_support = true },
    ));
}

test "strict authoring is opt-in without changing legacy TOML dependency behavior" {
    var legacy = try testGenOpts("struct Cfg { long count; };", "t", .{
        .zig_generate_toml_config = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer legacy.deinit(testing.allocator);
    try testing.expect(!has(legacy.items, "toml_fields"));
    try testing.expect(!has(legacy.items, "const zidl_cdr"));
    try testing.expect(!has(legacy.items, "const zidl_bindings"));
    var strict = try testGenOpts("struct Cfg { long count; };", "t", .{
        .zig_generate_authoring = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
    });
    defer strict.deinit(testing.allocator);
    try testing.expect(has(strict.items, "const zidl_bindings"));
    try testing.expect(has(strict.items, "pub fn decodeToml"));
    try testing.expect(!has(strict.items, "_toml_applied"));
}

test "zig_backend: unresolved mutable default IDs use declaration indices" {
    // Direct IR callers need the same fallback as explicit arms. The normal
    // builder already resolves these IDs and would hide a bad fallback.
    var cases = [_]ir.UnionCase{
        .{ .name = "fallback", .span = undefined, .labels = &.{.default}, .type_ref = .{ .base = .long }, .dimensions = &.{}, .annotations = .{} },
        .{ .name = "known", .span = undefined, .labels = &.{.{ .integer = 7 }}, .type_ref = .{ .string = null }, .dimensions = &.{}, .annotations = .{} },
    };
    var u = ir.Union{
        .name = "Sample",
        .qualified_name = "Sample",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &cases,
        .annotations = .{ .extensibility = .mutable },
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var gen = Generator{ .alloc = testing.allocator, .opts = .{ .input_stem = "sample" }, .out = &out };
    defer gen.deinit();
    try gen.emitUnionCdr(&u);
    try testing.expect(has(out.items, "beginMember(1, false, 2)"));
    try testing.expect(!has(out.items, "4294967295"));

    std.mem.swap(ir.UnionCase, &cases[0], &cases[1]);
    cases[0].labels = &.{.{ .integer = 7 }};
    cases[1].labels = &.{.default};
    cases[1].type_ref = .{ .string = null };
    out.clearRetainingCapacity();
    try gen.emitUnionCdr(&u);
    try testing.expect(has(out.items, "beginMember(2, false, null)"));
    try testing.expect(!has(out.items, "4294967295"));
}

fn unionLabelsExhaustive(u: *const ir.Union) bool {
    return booleanLabelsExhaustive(u.discriminant, u.cases);
}

fn booleanLabelsExhaustive(discriminant: ir.TypeRef, cases: []const ir.UnionCase) bool {
    const disc = resolveAlias(discriminant);
    if (disc != .base or disc.base != .boolean) return false;
    var labels: u2 = 0;
    for (cases) |cas| for (cas.labels) |label| {
        if (label == .boolean) labels |= if (label.boolean) @as(u2, 2) else 1;
    };
    return labels == 3;
}

fn validateCodecMapping(alloc: std.mem.Allocator, spec: *const ir.Spec, opts: interface.Options) !void {
    const c_abi = opts.zig_generate_c_api or itemsHaveCallbackInterfaceOperations(spec.items);
    // Only the scalar positions with explicit C ABI conversions can cross.
    // Callback interfaces use the C ABI mirrors without
    // `--zig-generate-c-api`, binary128 conversions included.
    if (c_abi) try @import("codec_validation.zig").validateWithOptions(alloc, spec, .{
        .reject_dynamic = false,
        .check_interface_types = true,
        .zig_c_abi_scalar_binary128 = true,
        .zig_c_abi_exports = opts.zig_generate_c_api,
    });
    try @import("codec_validation.zig").validateWithOptions(alloc, spec, .{
        .reject_dynamic = !opts.no_typesupport,
        .reject_long_double = false,
        .zig_map_keys = true,
    });
}

test "zig_backend: binary128 C ABI mirrors follow the type prefix" {
    var out = try testGenOpts(
        \\module Wide {
        \\    typedef string Label;
        \\    struct Payload { long double value; Label label_text; };
        \\    interface Calc { Payload echo(in Payload input); };
        \\};
    , "wide", .{
        .generate_interfaces = true,
        .zig_generate_c_api = true,
        .no_typesupport = true,
        .type_prefix = "Test_",
    });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const Test_PayloadCAbi = extern struct"));
    try testing.expect(has(out.items, "pub fn Test_PayloadFromCAbi(c: *const Test_PayloadCAbi) Test_Payload"));
    try testing.expect(has(out.items, "label_text: ?[*:0]const u8 = null"));
    try testing.expect(has(out.items, "if (c.label_text) |_p|"));
    try testing.expect(has(out.items, "zidlCAbiDupeCStr(v.label_text)"));
    try testing.expect(has(out.items, "zidlCAbiFreeCStr(out.label_text)"));
    try testing.expect(has(out.items, "Test_PayloadCAbiFree(out);"));
    try testing.expect(has(out.items, "input: ?*const Wide.Test_PayloadCAbi) callconv(.c) Wide.Test_PayloadCAbi"));
}

test "zig_backend: C ABI rejects packed bitsets only at exposed boundaries" {
    const values = "bitset Pair { bitfield<4> a; bitfield<4> b; }; struct S { Pair flags; octet tail; }; ";
    var detail: std.Io.Writer.Allocating = .init(testing.allocator);
    defer detail.deinit();
    try testing.expectError(error.UnsupportedZigCAbiBitset, testGenOpts(values ++
        "interface Sink { void put(in S item); };", "abi", .{
        .generate_interfaces = true,
        .zig_generate_c_api = true,
        .diagnostic = &detail.writer,
    }));
    try testing.expect(has(detail.written(), "'Sink' exposes a bitset through the C ABI"));
    try testing.expectError(error.UnsupportedZigCAbiBitset, testGen(values ++
        "@callback interface Listener { void update(in S item); };", "abi"));
    inline for (.{
        "interface Source { Pair read(); };",
        "typedef S Alias; interface Source { readonly attribute Alias item; };",
        "typedef sequence<S> Items;",
        "struct Container { S nested; string label; };",
        "struct Outer { @optional long x; S item; };",
    }) |decl| {
        try testing.expectError(error.UnsupportedZigCAbiBitset, testGenOpts(values ++ decl, "abi", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true }));
    }
    var out = try testGenOpts(values ++ "interface Other { void send(in long x); };", "abi", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub const Pair = packed struct"));
}

test "zig_backend: binary128 is refused before generating an incompatible C ABI" {
    const sources = [_][]const u8{
        "typedef sequence<long double> Values; struct S { @optional Values values[2]; };",
        "typedef sequence<long double> Values; interface Calc { readonly attribute Values samples; };",
        "@callback interface Notice { void value(in long double x); };",
        "struct Payload { long double value; }; @callback interface Notice { void value(in Payload p); };",
        "interface Calc { attribute long double factor; };",
        "interface Calc { struct Payload { long double value; }; Payload echo(in Payload input); };",
        "interface Base { attribute long double x; }; interface Derived : Base {};",
    };
    for (sources) |source| {
        try testing.expectError(error.UnsupportedLongDoubleCdrValue, testGenOpts(source, "wide", .{
            .generate_interfaces = true,
            .zig_generate_c_api = true,
            .no_typesupport = true,
        }));
    }
}

test "zig_backend: binary128 crosses the C ABI in mirrors, parameters and bases" {
    // test/integration/c_abi_mirrors round-trips these from C.
    const sources = [_][]const u8{
        "struct Payload { long double value; }; interface Calc { void edit(inout Payload input); };",
        "struct Payload { long double value; }; interface Calc { void submit(out Payload p); };",
        "struct Payload { long double value; }; struct S { sequence<Payload> values; };",
        "struct Payload { long double value; }; struct S : Payload { long other; };",
        "struct Base { long tag; }; struct S : Base { @optional long double values[2]; };",
    };
    for (sources) |source| {
        var out = try testGenOpts(source, "wide", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true });
        defer out.deinit(testing.allocator);
        try testing.expect(has(out.items, "zidl_cdr.Float128"));
    }
}

test "zig_backend: a union crossing the C ABI gets an extern mirror and a _free export" {
    var out = try testGenOpts(
        \\module M {
        \\  struct I { string s; };
        \\  union U switch (octet) { case 1: long a; case 2: case 3: I in_struct; default: octet h[3]; };
        \\  interface E { U echo(in U val, inout U io, out U o); };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const UCAbi = extern struct {"));
    try testing.expect(has(s, "_u: extern union {"));
    try testing.expect(has(s, "in_struct: M.ICAbi,"));
    try testing.expect(has(s, "pub export fn M_U_free(v: *UCAbi) callconv(.c) void { UCAbiFree(v); }"));
    // Writing a bare union's case needs it active first.
    try testing.expect(has(s, "out._u = .{ .in_struct = undefined };"));
}

test "zig_backend: a struct differs through its base and its sequences' elements" {
    var out = try testGenOpts(
        \\module M {
        \\  struct I { string s; };
        \\  struct B { I inner; };
        \\  struct D : B { long n; };
        \\  typedef sequence<I> ISeq;
        \\  struct Bag { sequence<I> xs; ISeq named; };
        \\  interface E { void take(in D dv, in Bag bv); };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub const DCAbi = extern struct {"));
    try testing.expect(has(s, "_base: M.BCAbi = .{},"));
    try testing.expect(has(s, "xs: extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]M.ICAbi = null, _release: bool = false }"));
    try testing.expect(has(s, "zidlCAbiSeqFrom(@TypeOf(out.xs), &c.xs, M.IFromCAbi)"));
    // The typedef's C `_free` takes the mirror layout C passes.
    try testing.expect(has(s, "pub export fn M_ISeq_free(v: *ISeqCAbi) callconv(.c) void { zidlCAbiSeqFree(v, M.ICAbiFree); }"));
}

test "zig_backend: C-ABI sequences of mirrors the C ABI can't hold name what fails" {
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "struct I { string s; }; typedef sequence<I> ISeq; interface E { void f(in ISeq x); };", .message = "does not pass a sequence of I as a parameter or result yet" },
        .{ .source = "struct I { string s; }; interface E { sequence<I> f(); };", .message = "does not pass a sequence of I as a parameter or result yet" },
        .{ .source = "struct I { string s; }; struct S { sequence<sequence<I>> nested; }; interface E { void f(in S s); };", .message = "does not hold a sequence of" },
        // Zig holds these as a `BoundedArray`, C as an unbounded sequence
        // or an array of C values.
        .{ .source = "typedef sequence<long, 4> S4; interface E { void f(in S4 x); };", .message = "does not pass a bounded sequence as a parameter or result yet" },
        .{ .source = "struct I { string s; }; typedef I Pair[2]; interface E { void f(inout Pair x); };", .message = "does not pass an array of I as a parameter or result yet" },
        .{ .source = "struct S { sequence<string, 2> names; }; interface E { void f(in S s); };", .message = "does not hold a bounded sequence of []const u8 yet" },
    };
    for (cases) |case| {
        var diag: std.Io.Writer.Allocating = .init(testing.allocator);
        defer diag.deinit();
        try testing.expectError(error.UnsupportedCAbiMirror, testGenOpts(case.source, "t", .{
            .generate_interfaces = true,
            .zig_generate_c_api = true,
            .no_typesupport = true,
            .no_typeobject_support = true,
            .diagnostic = &diag.writer,
        }));
        try testing.expect(has(diag.written(), case.message));
    }
}

test "zig_backend: C-ABI mirrors hold bounded strings and sequences as C does, and array typedefs element by element" {
    const source =
        \\struct I { string s; };
        \\typedef I Pair[2];
        \\union U switch (long) { case 1: string<4> code; case 2: Pair pair; case 3: sequence<I, 2> few; };
        \\struct S { string<4> code; sequence<long, 3> few; @optional string<5> maybe; Pair pair; U u; };
        \\interface E { S f(in S x, inout S io, out S o); };
    ;
    var out = try testGenOpts(source, "t", .{ .generate_interfaces = true, .zig_generate_c_api = true, .no_typesupport = true, .no_typeobject_support = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // C's char[N + 1], C's sequence, and each element's mirror.
    try testing.expect(has(s, "code: [5]u8 = @splat(0),"));
    try testing.expect(has(s, "few: extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]i32 = null, _release: bool = false } = .{},"));
    try testing.expect(has(s, "maybe: [6]u8 = @splat(0),"));
    try testing.expect(has(s, "pair: [2]ICAbi = @splat(.{}),"));
    try testing.expect(has(s, "code: [5]u8,"));
    try testing.expect(has(s, "pair: [2]ICAbi,"));
    try testing.expect(has(s, "few: extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]ICAbi = null, _release: bool = false },"));
    try testing.expect(has(s, "out.code = zidlCAbiBoundedStrFrom(@TypeOf(out.code), &c.code);"));
    try testing.expect(has(s, "zidlCAbiBoundedStrTo(&out.code, &v.code);"));
    try testing.expect(has(s, "out.few = zidlCAbiBoundedSeqFrom(@TypeOf(out.few), &c.few, null);"));
    try testing.expect(has(s, "zidlCAbiBoundedSeqTo(@TypeOf(out._u.few), &v._u.few, IToCAbi);"));
    try testing.expect(has(s, "zidlCAbiSeqFree(&out._u.few, ICAbiFree);"));
    try testing.expect(has(s, "_o.* = IFromCAbi(_i);"));
    // A copy that runs out of memory frees what it copied, never handing
    // back memory it doesn't own.
    try testing.expect(has(s, "for (elems[0..k]) |*e| zidlCAbiDeinitValue(E, e);"));
    try testing.expect(!has(s, "catch return \"\").ptr"));
}

test "zig_backend: unsupported map keys fail before output even without codecs" {
    const sources = [_][]const u8{
        "struct S { map<string<4>, long> values; };",
        "typedef wstring Key; struct S { map<Key, long> values; };",
        "struct S { map<wstring<4>, long> values; };",
    };
    for (sources) |source| {
        for ([_]bool{ false, true }) |no_typesupport| {
            try testing.expectError(error.UnsupportedZigMapKey, testGenOpts(source, "unsupported", .{ .no_typesupport = no_typesupport }));
        }
    }
}

/// Resolve named wide defaults in IDL scope. This also lets fieldDefaultZig
/// check bounded fields in UTF-16 units, just as it does for inline literals.
/// Whether `code` uses identifier `name`.
fn usesIdentifier(code: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, name)) |i| : (from = i + 1) {
        const before = i == 0 or !isIdentChar(code[i - 1]);
        const after = i + name.len == code.len or !isIdentChar(code[i + name.len]);
        if (before and after) return true;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn memberDefault(m: ir.StructMember) ?ir.AnnotationParamValue {
    if (m.annotations.default_constant) |value| {
        if (value == .wide_string) return value;
    }
    return m.annotations.default_value;
}

/// A string or wide string member whose `@default` is static: a non-empty
/// literal, or a constant it names. Decoded and cloned values are allocated,
/// so `deinit` tells them apart from it by identity and frees only those.
fn memberHasBorrowedStringDefault(m: ir.StructMember) bool {
    if (m.dimensions.len != 0 or m.annotations.is_external) return false;
    const dv = m.annotations.default_value orelse return false;
    const static_default = switch (dv) {
        .string => |s| s.len > 0,
        .wide_string => |s| s.len > 0,
        .scoped_name => true,
        else => false,
    };
    if (!static_default) return false;
    return typeRefIsDirectPlainString(m.type_ref) or switch (resolveAlias(m.type_ref)) {
        .wstring => |bound| bound == null,
        else => false,
    };
}

test "zig: @standalone constructors are exported by the module's exportCAbi, outside the vtable" {
    var out = try testGenOpts(
        \\module M {
        \\    const long OK = 0;
        \\    @success_result(OK) typedef long Code;
        \\    struct Cfg { long n; string name; };
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @constructor Thing create_from(in Cfg c, in long n);
        \\        @destructor Code destroy();
        \\        @finalizer void release();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "pub fn exportCAbi(comptime _Provider: type) void {"));
    try testing.expect(has(s, "_exportCAbi_M_Thing(_Provider);"));
    try testing.expect(has(s, "fn M_Thing_create() callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "return M_Thing_create_with_allocator(null);"));
    try testing.expect(has(s, "fn M_Thing_create_with_allocator(allocator: ?*const zidl_bindings.ZidlAllocator) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _alloc = if (allocator) |_a| zidl_bindings.toAllocator(_a) else zidlCAbiFreeAllocator();"));
    try testing.expect(has(s, "const _r = _Provider.constructors(Thing).create(_alloc) catch return null;"));
    try testing.expect(has(s, "fn M_Thing_create_from(c: ?*const M.CfgCAbi, n: i32) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _r = _Provider.constructors(Thing).create_from(_alloc, &_mir_c, n) catch return null;"));
    try testing.expect(has(s, "@export(&_Exports.M_Thing_create, .{ .name = \"M_Thing_create\" });"));
    try testing.expect(has(s, "@export(&_Exports.M_Thing_create_from_with_allocator, .{ .name = \"M_Thing_create_from_with_allocator\" });"));
    // Constructors take no vtable slot; the destructor and finalizer do.
    try testing.expect(!has(s, "create: *const fn"));
    try testing.expect(has(s, "destroy: *const fn (*anyopaque) M.Code,"));
    try testing.expect(has(s, "release: *const fn (*anyopaque) void,"));
}

test "zig: --zig-generate-c-api maps NULL handles to the provider's nil, and nils to NULL" {
    var out = try testGenOpts(
        \\module M {
        \\    interface Base { long id(); };
        \\    interface Item : Base {
        \\        attribute Base peer;
        \\        Item next(in Item after);
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    // The provider must say what nil is.
    try testing.expect(has(s, "if (!@hasDecl(_Provider, \"nil\")) @compileError("));
    // A NULL object, or a NULL argument, is the provider's nil of its type.
    try testing.expect(has(s, "fn M_Item_next(self: ?*anyopaque, after: ?*anyopaque) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _self: Item = if (self) |_h| zidl_bindings.unboxAs(Item, _h) else _Provider.nil(Item);"));
    try testing.expect(has(s, "if (after) |_h| zidl_bindings.unboxAs(M.Item, _h) else _Provider.nil(M.Item)"));
    // A nil result goes out as NULL.
    try testing.expect(has(s, "if (_r.ptr == zidl_bindings.NIL_PTR) return null;"));
    // Entity attributes follow the same rules.
    try testing.expect(has(s, "fn M_Item_get_peer(self: ?*anyopaque) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "fn M_Item_set_peer(self: ?*anyopaque, value: ?*anyopaque) callconv(.c) void {"));
    try testing.expect(has(s, "_self.vtable.set_peer(_self.ptr, if (value) |_h| zidl_bindings.unboxAs(M.Base, _h) else _Provider.nil(M.Base));"));
    // An upcast of NULL is NULL, and needs no nil.
    try testing.expect(has(s, "fn M_Item_as_M_Base(self: ?*anyopaque) callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _self: Item = zidl_bindings.unboxAs(Item, self orelse return null);"));
    // Nothing is left that calls through an undefined vtable.
    try testing.expect(!has(s, ".vtable = undefined"));
}

test "zig: --zig-generate-c-api gives an interface with no C functions no helper" {
    var out = try testGenOpts(
        \\module M {
        \\    interface Empty {};
        \\    interface Full { long id(); };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "_exportCAbi_M_Empty"));
    try testing.expect(has(s, "_exportCAbi_M_Full(_Provider);"));
}

test "zig: constructors are only exported with --zig-generate-c-api" {
    var out = try testGenOpts(
        \\module M {
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @destructor void destroy();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "exportCAbi"));
}

test "zig: @static operations are exported by the module's exportCAbi, with no receiver" {
    var out = try testGenOpts(
        \\module M {
        \\    const long OK = 0;
        \\    @success_result(OK) typedef long Code;
        \\    struct Cfg { long n; };
        \\    interface Thing {
        \\        @static Thing get_instance();
        \\        @static long count_with(in Thing t, in Cfg c, in long n);
        \\        @static void reset();
        \\        Code poke();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "fn M_Thing_get_instance() callconv(.c) ?*anyopaque {"));
    try testing.expect(has(s, "const _r = _Provider.statics(Thing).get_instance();"));
    try testing.expect(has(s, "if (_r.ptr == zidl_bindings.NIL_PTR) return null;"));
    try testing.expect(has(s, "fn M_Thing_count_with(t: ?*anyopaque, c: ?*const M.Cfg, n: i32) callconv(.c) i32 {"));
    try testing.expect(has(s, "return _Provider.statics(Thing).count_with(if (t) |_h| zidl_bindings.unboxAs(M.Thing, _h) else _Provider.nil(M.Thing), c orelse &.{}, n);"));
    try testing.expect(has(s, "    _Provider.statics(Thing).reset();\n"));
    try testing.expect(has(s, "@export(&_Exports.M_Thing_get_instance, .{ .name = \"M_Thing_get_instance\" });"));
    // A static takes no vtable slot.
    try testing.expect(!has(s, "get_instance: *const fn"));
    try testing.expect(has(s, "poke: *const fn"));
}

test "zig: --zig-provider-module gives @static operations Zig functions calling the provider" {
    var out = try testGenOpts(
        \\module M {
        \\    struct Cfg { long n; };
        \\    interface Thing {
        \\        @static Thing get_instance();
        \\        @static long count_with(in Thing t, in Cfg c, in string label, in long n);
        \\        @static void reset();
        \\        long poke();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .no_typesupport = true, .zig_provider_module = "prov" });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "const zidl_bindings = @import(\"zidl_bindings\");"));
    try testing.expect(has(s, "const _zidl_provider = @import(\"prov\").zidl_provider;"));
    // Each provider function's signature is checked, in its vtable-slot forms.
    try testing.expect(has(s, "zidl_bindings.checkProviderStatic(_zidl_provider, Thing, \"get_instance\", &.{}, M.Thing);"));
    try testing.expect(has(s, "zidl_bindings.checkProviderStatic(_zidl_provider, Thing, \"count_with\", &.{ M.Thing, *const M.Cfg, [*:0]const u8, i32 }, i32);"));
    try testing.expect(has(s, "zidl_bindings.checkProviderStatic(_zidl_provider, Thing, \"reset\", &.{}, void);"));
    // The Zig functions take the idiomatic forms the methods do.
    try testing.expect(has(s, "pub fn get_instance() M.Thing {\n            return _zidl_provider.statics(Thing).get_instance();"));
    try testing.expect(has(s, "pub fn count_with(t: M.Thing, c: M.Cfg, label: [:0]const u8, n: i32) i32 {\n            return _zidl_provider.statics(Thing).count_with(t, &c, label.ptr, n);"));
    try testing.expect(has(s, "pub fn reset() void {"));
    // Without the C API, nothing is exported.
    try testing.expect(!has(s, "exportCAbi"));
}

test "zig: --zig-provider-module gives @constructors Zig functions taking an allocator" {
    var out = try testGenOpts(
        \\module M {
        \\    const long OK = 0;
        \\    @success_result(OK) typedef long Code;
        \\    struct Cfg { long n; };
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @constructor Thing create_with(in Cfg c);
        \\        @destructor Code destroy();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true, .zig_provider_module = "prov" });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "zidl_bindings.checkProviderConstructor(_zidl_provider, Thing, \"create\", &.{});"));
    try testing.expect(has(s, "zidl_bindings.checkProviderConstructor(_zidl_provider, Thing, \"create_with\", &.{*const M.Cfg});"));
    try testing.expect(has(s, "pub fn create(allocator: std.mem.Allocator) !Thing {\n            return _zidl_provider.constructors(Thing).create(allocator);"));
    try testing.expect(has(s, "pub fn create_with(allocator: std.mem.Allocator, c: M.Cfg) !Thing {\n            return _zidl_provider.constructors(Thing).create_with(allocator, &c);"));
    // The C exports still take the provider exportCAbi is given.
    try testing.expect(has(s, "_Provider.constructors(Thing).create(_alloc)"));
}

test "zig: without --zig-provider-module, statics and constructors have no Zig functions" {
    var out = try testGenOpts(
        \\module M {
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @destructor void destroy();
        \\        @static Thing get_instance();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_generate_c_api = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(!has(s, "_zidl_provider"));
    try testing.expect(!has(s, "pub fn create("));
    try testing.expect(!has(s, "pub fn get_instance("));
}

test "zig: --zig-provider-module names the allocator so no constructor parameter shadows it" {
    var out = try testGenOpts(
        \\module M {
        \\    @standalone interface Thing {
        \\        @constructor Thing create(in long allocator, in long allocator_);
        \\        @destructor void destroy();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true, .zig_provider_module = "prov" });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "pub fn create(allocator__: std.mem.Allocator, allocator: i32, allocator_: i32) !Thing {\n            return _zidl_provider.constructors(Thing).create(allocator__, allocator, allocator_);"));
}

test "zig: --zig-provider-module rejects a static or constructor named like a member zidl adds" {
    for ([_][]const u8{
        "module M { interface Thing { @static void deinit(); }; };",
        "module M { interface Thing { @static void Vtable(); }; };",
        "module M { interface Base { long id(); }; interface Thing : Base { @static void as_Base(); }; };",
        "module M { interface Thing { const long LIMIT = 1; @static void LIMIT(); }; };",
        "module M { @standalone interface Thing { @constructor Thing deinit(); @destructor void destroy(); }; };",
    }) |source| {
        try testing.expectError(error.ZigProviderFunctionNameClash, testGenOpts(source, "t", .{ .generate_interfaces = true, .zig_provider_module = "prov" }));
    }
    // Without the flag, nothing is generated for them, so nothing clashes.
    var out = try testGenOpts("module M { interface Thing { @static void deinit(); }; };", "t", .{ .generate_interfaces = true });
    out.deinit(testing.allocator);
}

// ── View types (--generate-views) ─────────────────────────────────────────────

test "zig_backend: no view types without --generate-views" {
    var out = try testGenOpts("struct S { sequence<long> v; };", "s", .{});
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "pub const View"));
    try testing.expect(!has(out.items, "take_view"));
}

test "zig_backend: no view types without typesupport" {
    var out = try testGenOpts("struct S { sequence<long> v; };", "s", .{ .generate_views = true, .no_typesupport = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "pub const View"));
}

test "zig_backend: view members by kind, with deserializeView" {
    var out = try testGenOpts(
        \\struct Inner { long id; };
        \\struct Base { string id; };
        \\struct S : Base { sequence<double, 4> v; short grid[2][3]; string<5> name; Inner nested;
        \\  sequence<boolean> flags; @optional sequence<octet> extra; @optional Inner maybe; };
    , "s", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_base: Base.View = .{},"));
    try testing.expect(has(s, "v: zidl_cdr.cdr_primitives.PrimitivesView = .{ .width = 8, .order = .little },"));
    try testing.expect(has(s, "out.v = try reader.viewPrimitives(8, try reader.readSequenceCount(8, 4));"));
    try testing.expect(has(s, "out.grid = try reader.viewPrimitives(2, 6);"));
    try testing.expect(has(s, "name: []const u8 = \"\","));
    try testing.expect(has(s, "if (out.name.len > 5) return error.StringTooLong;"));
    try testing.expect(has(s, "nested: Inner.View = .{},"));
    try testing.expect(has(s, "try Inner.deserializeView(&out.nested, reader, allocator);"));
    // Owned: decoded as in the struct, freed by the view.
    try testing.expect(has(s, "flags: extern struct {"));
    try testing.expect(has(s, "if (self.flags._release) {"));
    try testing.expect(has(s, "extra: ?zidl_cdr.cdr_primitives.PrimitivesView = null,"));
    try testing.expect(has(s, "maybe: ?Inner.View = null,"));
    try testing.expect(has(s, "if (self.maybe) |*_nested| _nested.deinit(alloc);"));
    try testing.expect(has(s, "out._base.id = try reader.readStringZeroCopy();"));
    try testing.expect(has(s, "pub fn deserializeView(out: *View, reader: anytype, allocator: std.mem.Allocator) !void {"));
}

test "zig_backend: a view keeps string defaults; an absent final optional is null" {
    var out = try testGenOpts(
        \\struct D { @default("a\"b") string s; @optional @default("o") string o; @default(3) long n; };
    , "d", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const view = s[std.mem.indexOf(u8, s, "pub const View").?..];
    try testing.expect(has(view, "s: []const u8 = \"a\\\"b\","));
    try testing.expect(has(view, "o: ?[]const u8 = \"o\","));
    try testing.expect(has(view, "n: i32 = 3,"));
    try testing.expect(has(view, "            out.o = null;\n"));
}

test "zig_backend: a view keeps a string default naming a constant" {
    var out = try testGenOpts(
        \\const string FALLBACK = "f";
        \\struct D { @default(FALLBACK) string s; };
    , "d", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const view = out.items[std.mem.indexOf(u8, out.items, "pub const View").?..];
    try testing.expect(has(view, "s: []const u8 = FALLBACK,"));
}

test "zig_backend: a view frees a wstring member only when it no longer holds its static default" {
    var out = try testGenOpts("struct S { @default(L\"x\") wstring text; @optional @default(L\"o\") wstring maybe; };", "s", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const view = out.items[std.mem.indexOf(u8, out.items, "pub const View").?..];
    try testing.expect(has(view, "text: []const u16 = _zidl_default_0,"));
    try testing.expect(has(view, "maybe: ?[]const u16 = _zidl_default_1,"));
    try testing.expect(has(view, "if (self.text.len != 0 and self.text.ptr != _zidl_default_0.ptr) alloc.free(self.text);"));
    try testing.expect(has(view, "if (self.maybe) |_text| { if (_text.len != 0 and _text.ptr != _zidl_default_1.ptr) alloc.free(_text); }"));
    try testing.expect(!has(view, "deinitOwned(&self.text"));
}

test "zig_backend: deinitSelected leaves a static default alone, as deinit does" {
    var out = try testGenOpts("struct S { @key @default(L\"x\") wstring wide; @key @default(\"s\") string text; long n; };", "s", .{});
    defer out.deinit(testing.allocator);
    const s = out.items;
    const selected = s[std.mem.indexOf(u8, s, "pub fn deinitSelected").?..];
    try testing.expect(has(selected, "            if (self.wide.len != 0 and self.wide.ptr != _zidl_default_0.ptr) alloc.free(self.wide);"));
    try testing.expect(has(selected, "            if (self.text.len != 0 and self.text.ptr != _zidl_default_1.ptr) alloc.free(self.text);"));
}

test "zig_backend: a view of a struct owning nothing frees nothing" {
    var out = try testGenOpts("struct P { long x; sequence<float> v; };", "p", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "            _ = alloc;\n            self.* = .{};"));
}

test "zig_backend: a mutable view dispatches on member ids" {
    var out = try testGenOpts("@mutable struct M { string a; @optional sequence<long> b; };", "m", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const start = std.mem.indexOf(u8, s, "pub fn deserializeView").?;
    const body = s[start..];
    try testing.expect(has(body, "const _mutable = try reader.beginMutableRead();"));
    try testing.expect(has(body, "if (_seen[0]) return error.DuplicateMember; _seen[0] = true;"));
    try testing.expect(has(body, "var _opt_b: zidl_cdr.cdr_primitives.PrimitivesView = .{ .width = 4, .order = .little };"));
    try testing.expect(has(body, "if (reader.strict_validation and !_seen[0]) return error.MissingRequiredMember;"));
    try testing.expect(!has(body, "!_seen[1]"));
}

// ── Builder types (--generate-views) ─────────────────────────────────────────

test "zig_backend: builder members mirror the view, with keys as declared" {
    var out = try testGenOpts(
        \\struct Inner { long id; };
        \\struct Base { @key string id; sequence<long> stamps; };
        \\struct S : Base { @key long k; sequence<double, 4> v; short grid[2][3]; string<5> name; Inner nested;
        \\  sequence<boolean> flags; @optional sequence<octet> extra; @optional Inner maybe; };
    , "s", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    const builder = s[std.mem.lastIndexOf(u8, s, "pub const Builder = struct {").?..];
    try testing.expect(has(builder, "_base: Base.Builder = .{},"));
    try testing.expect(has(builder, "k: i32 = 0,"));
    try testing.expect(has(builder, "v: zidl_cdr.cdr_primitives.ReservedPrimitives = .{},"));
    try testing.expect(has(builder, "grid: zidl_cdr.cdr_primitives.ReservedPrimitives = .{},"));
    try testing.expect(has(builder, "name: []const u8 = \"\","));
    try testing.expect(has(builder, "nested: Inner.Builder = .{},"));
    try testing.expect(has(builder, "flags: extern struct {"));
    try testing.expect(has(builder, "extra: ?zidl_cdr.cdr_primitives.ReservedPrimitives = null,"));
    try testing.expect(has(builder, "maybe: ?Inner.Builder = null,"));
    // Serialized with reservations bound in place, and committed.
    try testing.expect(has(builder, "pub fn serialize(writer: anytype, value: *@This()) !void {"));
    try testing.expect(has(builder, "if (value.v.count > 4) return error.SequenceTooLong;"));
    try testing.expect(has(builder, "try writer.writeU32(@intCast(value.v.count));"));
    try testing.expect(has(builder, "{ const _res = try writer.reservePrimitives(8, value.v.count); value.v.bind(writer.reservedBytes(_res), _res); }"));
    try testing.expect(has(builder, "{ const _res = try writer.reservePrimitives(2, 6); value.grid.bind(writer.reservedBytes(_res), _res); }"));
    try testing.expect(has(builder, "if (value.name.len > 5) return error.StringTooLong;"));
    try testing.expect(has(builder, "try Inner.Builder.serialize(writer, &value.nested);"));
    try testing.expect(has(builder, "if (value.extra) |*_opt_extra| {"));
    try testing.expect(has(builder, "{ const _res = try writer.reservePrimitives(1, _opt_extra.*.count); _opt_extra.*.bind(writer.reservedBytes(_res), _res); }"));
    try testing.expect(has(builder, "self._base.commit();"));
    try testing.expect(has(builder, "self.v.commit();"));
    try testing.expect(has(builder, "if (self.extra) |*_m| _m.commit();"));
    try testing.expect(has(builder, "if (self.maybe) |*_m| _m.commit();"));
    // The key hash from the builder's own key members.
    try testing.expect(has(builder, "try writer.writeString(value._base.id);"));
    try testing.expect(has(builder, "return _khw.finalForType(@This().KEY_HASH_FORCE_MD5);"));
    const inner = s[std.mem.indexOf(u8, s, "pub const Builder = struct {").?..];
    try testing.expect(has(inner[0..std.mem.indexOf(u8, inner, "\n    };\n").?], "return std.mem.zeroes([16]u8);"));

    var plain = try testGenOpts("struct S { sequence<long> v; };", "s", .{});
    defer plain.deinit(testing.allocator);
    try testing.expect(!has(plain.items, "pub const Builder"));
}

test "zig_backend: a mutable builder binds an optional reservation in place" {
    var out = try testGenOpts("@mutable struct M { string a; @optional sequence<long> b; };", "m", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    const builder = out.items[std.mem.indexOf(u8, out.items, "pub const Builder = struct {").?..];
    try testing.expect(has(builder, "if (value.b) |*_opt_b| {"));
    try testing.expect(has(builder, "_opt_b.*.bind(writer.reservedBytes(_res), _res);"));
}

// ── Wide strings and static string defaults ──────────────────────────────────

test "zig_backend: a wstring member is freed and cloned" {
    var out = try testGen("struct W { wstring ws; @optional wstring ow; };", "w");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&self.ws, alloc);"));
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&self.ow.?, alloc);"));
    try testing.expect(has(s, "result.ws = try zidl_bindings.cloneOwned(self.ws, alloc);"));
}

test "zig_backend: sequence<wstring> elements are NUL-terminated units" {
    var out = try testGen("struct W { sequence<wstring> lines; };", "w");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "try writer.writeWstring(std.mem.span(_se));"));
    try testing.expect(has(s, "const _rws1 = try reader.readWstring(allocator);"));
    try testing.expect(has(s, "defer allocator.free(_rws1);"));
    try testing.expect(has(s, "if (std.mem.indexOfScalar(u16, _rws1, 0) != null) return error.InvalidString;"));
    // Assigned last, so no static start that an errdefer would free.
    try testing.expect(!has(s, "errdefer zidl_bindings.deinitOwned(_se, allocator);"));
    try testing.expect(has(s, "_se.* = (try allocator.dupeSentinel(u16, _rws1, 0)).ptr;"));
}

test "zig_backend: a wstring @default is a static UTF-16 literal deinit keeps" {
    // A supplementary character takes a surrogate pair.
    var out = try testGen("struct S { @default(L\"a😀\") wstring text; @default(L\"\") wstring empty; };", "s");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "text: []const u16 = _zidl_default_0,"));
    try testing.expect(has(s, "const _zidl_default_0: []const u16 = &[_:0]u16{ 0x0061, 0xD83D, 0xDE00 };"));
    try testing.expect(has(s, "if (self.text.len != 0 and self.text.ptr != _zidl_default_0.ptr) alloc.free(self.text);"));
    // An empty default allocates nothing and needs no guard.
    try testing.expect(has(s, "empty: []const u16 = &[_:0]u16{},"));
    try testing.expect(has(s, "zidl_bindings.deinitOwned(&self.empty, alloc);"));
}

test "zig_backend: a bounded string or wide string @default fills its BoundedArray" {
    var out = try testGen("struct B { @default(\"abc\") string<4> text; @default(L\"x\") wstring<2> wide; @optional @default(\"o\") string<1> opt; };", "b");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "text: zidl_cdr.BoundedArray(u8, 4) = zidl_cdr.BoundedArray(u8, 4).fromSlice(\"abc\") catch unreachable,"));
    try testing.expect(has(s, "wide: zidl_cdr.BoundedArray(u16, 2) = zidl_cdr.BoundedArray(u16, 2).fromSlice(&[_:0]u16{ 0x0078 }) catch unreachable,"));
    try testing.expect(has(s, "opt: ?zidl_cdr.BoundedArray(u8, 1) = zidl_cdr.BoundedArray(u8, 1).fromSlice(\"o\") catch unreachable,"));
}

test "zig_backend: named wide defaults check UTF-16 bounds" {
    try testing.expectError(error.DefaultStringTooLong, testGen(
        "const wstring Face = L\"\u{1F600}\"; struct S { @default(Face) wstring<1> text; };",
        "face",
    ));
}

test "zig_backend: a bounded @default longer than its bound is refused" {
    try testing.expectError(error.DefaultStringTooLong, testGen("struct B { @default(\"abc\") string<2> text; };", "b"));
    // A supplementary character takes two units.
    try testing.expectError(error.DefaultStringTooLong, testGen("struct B { @default(L\"\u{1F600}\") wstring<1> wide; };", "b"));
}

test "zig_backend: a string @default naming a constant is static too" {
    var out = try testGen(
        \\module M { const string FALLBACK = "f"; struct S { @default(FALLBACK) string s; }; };
    , "m");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "s: []const u8 = _zidl_default_0,"));
    try testing.expect(has(s, "const _zidl_default_0: []const u8 = FALLBACK;"));
    try testing.expect(has(s, "if (self.s.len != 0 and self.s.ptr != _zidl_default_0.ptr) alloc.free(self.s);"));
}

test "zig_backend: an @external member is an owned pointer, null until set" {
    var out = try testGen(
        \\struct Leaf { long v; };
        \\struct Holder { @external Leaf one; @external @optional Leaf maybe; @external long arr[2]; };
        \\union Pick switch (long) { case 1: @external Leaf big; default: long small; };
    , "ext_t");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "one: ?*Leaf = null,"));
    try testing.expect(has(s, "maybe: ?*Leaf = null,"));
    try testing.expect(has(s, "arr: ?*[2]i32 = null,"));
    try testing.expect(has(s, "big: ?*Leaf,"));
    try testing.expect(has(s, "(value.one orelse return error.MissingExternalMember).*"));
    try testing.expect(has(s, "(value._u.big orelse return error.MissingExternalMember).*"));
    try testing.expect(has(s, "zidl_bindings.deinitExternal(&self.one, alloc);"));
    try testing.expect(has(s, "zidl_bindings.deinitExternal(&self._u.big, alloc);"));
    try testing.expect(has(s, "result.one = try zidl_bindings.cloneExternal(self.one, alloc);"));
    try testing.expect(has(s, "result._u.big = try zidl_bindings.cloneExternal(self._u.big, alloc);"));
    // Types holding one name their error sets: an external member may lead
    // back to its own type, and Zig cannot infer a cycle's error sets.
    try testing.expect(has(s, "pub fn serialize(writer: anytype, value: @This()) anyerror!void {"));
    try testing.expect(has(s, "pub fn clone(self: @This(), alloc: std.mem.Allocator) anyerror!@This() {"));
}

test "zig_backend: an @external member takes no @default, and only the CDR typesupport supports it" {
    var diag_buf: [512]u8 = undefined;
    var diag: std.Io.Writer = .fixed(&diag_buf);
    try testing.expectError(error.UnsupportedExternalMember, testGenOpts(
        \\struct Leaf { long v; };
        \\struct Holder { @external @default(3) long n; };
    , "ext_t", .{ .diagnostic = &diag }));
    try testing.expect(has(diag.buffered(), "Holder.n: an @external member takes no @default"));
    // PL_CDR's repeated members are not held behind a pointer yet.
    diag = .fixed(&diag_buf);
    try testing.expectError(error.UnsupportedExternalMember, testGenOpts(
        "@mutable struct S { @id(1) @external @pl_repeated sequence<long> items; };",
        "ext_t",
        .{ .diagnostic = &diag, .pl_cdr = true },
    ));
    try testing.expect(has(diag.buffered(), "S.items: PL_CDR (--zig-pl-cdr) does not support @external @pl_repeated members yet"));
    // A string default would otherwise take the borrowed-default form first.
    for ([_][]const u8{ "@default(\"x\") string", "@default(L\"x\") wstring" }) |member| {
        diag = .fixed(&diag_buf);
        const idl = try std.fmt.allocPrint(testing.allocator, "struct Holder {{ @external {s} text; }};", .{member});
        defer testing.allocator.free(idl);
        try testing.expectError(error.UnsupportedExternalMember, testGenOpts(idl, "ext_t", .{ .diagnostic = &diag }));
        try testing.expect(has(diag.buffered(), "Holder.text: an @external member takes no @default"));
    }

    const source =
        \\struct Leaf { long v; };
        \\union Pick switch (long) { case 1: @external Leaf big; default: long small; };
        \\struct Holder { long n; };
    ;
    const Want = struct { views: bool = false, toml: bool = false, authoring: bool = false, reason: []const u8 };
    for ([_]Want{
        .{ .views = true, .reason = "views and builders" },
        .{ .toml = true, .reason = "TOML decoding" },
        .{ .authoring = true, .reason = "TOML decoding" },
    }) |want| {
        diag = .fixed(&diag_buf);
        try testing.expectError(error.UnsupportedExternalMember, testGenOpts(source, "ext_t", .{
            .diagnostic = &diag,
            .generate_views = want.views,
            .zig_generate_toml_config = want.toml,
            .zig_generate_authoring = want.authoring,
        }));
        const got = diag.buffered();
        try testing.expect(has(got, "Pick.big: "));
        try testing.expect(has(got, want.reason));
    }
}

test "zig_backend: --zig-generate-c-api mirrors a value holding interfaces with their handles" {
    var out = try testGenOpts(
        \\interface Node { long id(); };
        \\typedef map<string, Node> Nodes;
        \\struct Inner { Node n; };
        \\struct Desc { Node base; sequence<Node> kids; Nodes named; Inner in1; long tag; };
        \\struct Plain { string label; };
        \\interface Reg { Desc echo(in Desc d, inout Desc io); Plain plain(in Plain pl); };
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    });
    defer out.deinit(testing.allocator);
    const s = out.items;
    for ([_][]const u8{
        // C holds each handle, not Zig's fat pointer.
        "base: ?*anyopaque = null,",
        "kids: extern struct { _maximum: u32 = 0, _length: u32 = 0, _buffer: ?[*]?*anyopaque = null, _release: bool = false } = .{},",
        // From C through the provider, whose nil a NULL handle becomes.
        "pub fn DescFromCAbi(comptime P: type, c: *const DescCAbi) Desc {",
        "out.base = zidlCAbiUnbox(P, Node, c.base);",
        "out.kids = zidlCAbiHandleSeqFrom(@TypeOf(out.kids), &c.kids, P);",
        "out.named = NodesFromCAbi(P, &c.named);",
        "out.in1 = InnerFromCAbi(P, &c.in1);",
        "pub fn NodesFromCAbi(comptime P: type, c: *const NodesCAbi) Nodes {",
        "var _e = Nodes_zidlEntryFromCAbi(P, _c);",
        // To C through each entity's own handle.
        "out.base = zidlCAbiHandle(v.base);",
        "out.kids = zidlCAbiHandleSeqTo(@TypeOf(out.kids), &v.kids);",
        // The export layer passes its provider.
        "var _mir_d: Desc = if (d) |_m| DescFromCAbi(_Provider, _m) else .{};",
        "var _mir_io: Desc = DescFromCAbi(_Provider, io);",
    }) |want| {
        if (!has(s, want)) {
            std.debug.print("missing: {s}\n", .{want});
            return error.TestExpectedMatch;
        }
    }
    // A value holding no interface keeps its converters' signature.
    try testing.expect(has(s, "pub fn PlainFromCAbi(c: *const PlainCAbi) Plain {"));
    try testing.expect(!has(s, "PlainFromCAbi(_Provider"));
}

test "zig_backend: a listener can't take a value holding an interface" {
    try testing.expectError(error.UnsupportedCAbiMirror, testGenOpts(
        \\interface Node { long id(); };
        \\struct Desc { Node base; };
        \\@callback interface L { void on(in Desc d); };
        \\interface Reg { void set_l(in L cb); };
    , "f", .{
        .generate_interfaces = true,
        .no_typesupport = true,
        .no_typeobject_support = true,
        .zig_generate_c_api = true,
    }));
}
