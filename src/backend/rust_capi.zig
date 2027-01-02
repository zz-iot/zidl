//! Pure-Rust C-ABI FFI and safe interface wrapper generator for
//! `zidl -b rust --generate-interfaces`.
//!
//! Emits:
//! - Safe Rust `@callback` listener traits (with `Send + Sync + 'static` and
//!   default no-op methods)
//! - Safe Rust entity handle wrappers + `<Iface>Handle` inheritance traits,
//!   `@shared_c_abi_box` identity, `--handle-retire-hook` / `--handle-retire-query`
//!   lock-safe handle retirement, `@standalone` constructors/destructors/finalizers,
//!   and `@static` operations
//! - Internal `__zidl_ffi` module containing `#[repr(C)]` struct/sequence/callback
//!   mirrors matching `c.zig`'s exact C layout, recursive Rust<->C marshalers,
//!   panic-safe (`catch_unwind`) listener trampolines with `--listener-failure-report`,
//!   and `extern "C"` declarations linking directly to the C-ABI provider library.

const std = @import("std");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const interface = @import("interface.zig");
const cdr_skip = @import("cdr_skip.zig");
const rust = @import("rust.zig");

pub fn isEntityRef(tr: ir.TypeRef) bool {
    return switch (cdr_skip.resolveAlias(tr)) {
        .named => |td| td == .interface and !ir.isCallbackInterface(td.interface),
        else => false,
    };
}

pub fn isCallbackRef(tr: ir.TypeRef) bool {
    return switch (cdr_skip.resolveAlias(tr)) {
        .named => |td| td == .interface and ir.isCallbackInterface(td.interface),
        else => false,
    };
}

fn isCPrimitive(tr: ir.TypeRef) bool {
    return switch (tr) {
        .base => true,
        .string, .wstring => true,
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len > 0) false else isCPrimitive(t.type_ref),
            .enum_, .bitmask, .bitset => true,
            .interface => |iface| !ir.isCallbackInterface(iface),
            else => false,
        },
        else => false,
    };
}

fn collectCallbackOps(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    ops: *std.ArrayListUnmanaged(ir.Operation),
) anyerror!void {
    for (iface.bases) |base| {
        if (base == .interface) try collectCallbackOps(alloc, base.interface, ops);
    }
    try ops.appendSlice(alloc, iface.operations);
}

const OwnedOp = struct {
    owner: *const ir.Interface,
    op: ir.Operation,
};

const OwnedAttr = struct {
    owner: *const ir.Interface,
    attr: ir.Attribute,
};

fn collectAllEntityOps(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    ops: *std.ArrayListUnmanaged(OwnedOp),
    seen: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (iface.operations) |op| {
        const gop = try seen.getOrPut(alloc, op.name);
        if (!gop.found_existing) try ops.append(alloc, .{ .owner = iface, .op = op });
    }
    for (iface.bases) |base| {
        if (base == .interface) try collectAllEntityOps(alloc, base.interface, ops, seen);
    }
}

fn collectAllEntityAttrs(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    attrs: *std.ArrayListUnmanaged(OwnedAttr),
    seen: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (iface.attributes) |attr| {
        const gop = try seen.getOrPut(alloc, attr.name);
        if (!gop.found_existing) try attrs.append(alloc, .{ .owner = iface, .attr = attr });
    }
    for (iface.bases) |base| {
        if (base == .interface) try collectAllEntityAttrs(alloc, base.interface, attrs, seen);
    }
}

/// Ancestor step along the base-interface chain for C-ABI `_as_<Base>` upcasting.
const UpcastStep = struct {
    from: *const ir.Interface,
    to: *const ir.Interface,
};

const UpcastPath = struct {
    target: *const ir.Interface,
    steps: []UpcastStep,
};

fn collectUpcastPaths(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    prefix: []const UpcastStep,
    out: *std.ArrayListUnmanaged(UpcastPath),
    seen: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (iface.bases) |b| {
        if (b != .interface) continue;
        const base = b.interface;
        const gop = try seen.getOrPut(alloc, base.qualified_name);
        if (gop.found_existing) continue;

        var steps = try alloc.alloc(UpcastStep, prefix.len + 1);
        @memcpy(steps[0..prefix.len], prefix);
        steps[prefix.len] = .{ .from = iface, .to = base };
        try out.append(alloc, .{ .target = base, .steps = steps });
        try collectUpcastPaths(alloc, base, steps, out, seen);
    }
}

fn cName(alloc: std.mem.Allocator, opts: *const interface.Options, qname: []const u8) ![]u8 {
    return interface.prefixedCNameFromQualified(alloc, qname, opts.type_prefix);
}

fn bitBoundBytes(bound: ?u16) u8 {
    const b = bound orelse 32;
    if (b <= 8) return 1;
    if (b <= 16) return 2;
    if (b <= 32) return 4;
    return 8;
}

fn bitmaskCType(bound: ?u16) []const u8 {
    return switch (bitBoundBytes(bound)) {
        1 => "u8",
        2 => "u16",
        4 => "u32",
        else => "u64",
    };
}

fn rustBaseCType(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "bool",
        .octet, .uint8 => "u8",
        .int8 => "i8",
        .char => "::core::ffi::c_char",
        .short, .int16 => "i16",
        .unsigned_short, .uint16, .wchar => "u16",
        .long, .int32 => "i32",
        .unsigned_long, .uint32 => "u32",
        .long_long, .int64 => "i64",
        .unsigned_long_long, .uint64 => "u64",
        .float => "f32",
        .double, .long_double => "f64",
        .any, .object, .value_base => "*mut ::core::ffi::c_void",
    };
}

fn paramRustName(alloc: std.mem.Allocator, name: []const u8, idx: usize) ![]u8 {
    if (name.len == 0) return std.fmt.allocPrint(alloc, "_p{d}", .{idx});
    return rust.escapeIdentPub(alloc, name);
}

// ── Public helpers called by rust.zig inside IDL module bodies ────────────────

pub fn emitCallbackTrait(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opts: *const interface.Options,
    mod_depth: usize,
    indent: usize,
    iface: *const ir.Interface,
) !void {
    var w = Writer{ .alloc = alloc, .out = out, .opts = opts, .mod_depth = mod_depth, .depth = indent };
    const name = try rust.prefixedNamePub(alloc, opts.type_prefix, iface.name);
    defer alloc.free(name);

    var ops = std.ArrayListUnmanaged(ir.Operation).empty;
    defer ops.deinit(alloc);
    try collectCallbackOps(alloc, iface, &ops);

    try w.write("\n");
    try w.printI("pub trait {s}: ::core::marker::Send + ::core::marker::Sync + 'static {{\n", .{name});
    w.depth += 1;
    for (ops.items) |op| {
        const op_name = try rust.escapeIdentPub(alloc, op.name);
        defer alloc.free(op_name);
        try w.ind();
        try w.print("fn {s}(&self", .{op_name});
        for (op.params, 0..) |p, idx| {
            const pname = try paramRustName(alloc, p.name, idx);
            defer alloc.free(pname);
            const pty = try w.callbackParamRustType(p.type_ref);
            defer alloc.free(pty);
            try w.print(", _{s}: {s}", .{ pname, pty });
        }
        try w.write(") {}\n");
    }
    w.depth -= 1;
    try w.writeI("}\n");
}

pub fn emitEntityStruct(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opts: *const interface.Options,
    mod_depth: usize,
    indent: usize,
    iface: *const ir.Interface,
) !void {
    var w = Writer{ .alloc = alloc, .out = out, .opts = opts, .mod_depth = mod_depth, .depth = indent };
    const name = try rust.prefixedNamePub(alloc, opts.type_prefix, iface.name);
    defer alloc.free(name);
    const cn = try cName(alloc, opts, iface.qualified_name);
    defer alloc.free(cn);
    const ffi = try w.ffiPrefix();
    defer alloc.free(ffi);

    try w.emitEntityHeaderAndHandle(name, cn, ffi);

    var upcasts = std.ArrayListUnmanaged(UpcastPath).empty;
    defer {
        for (upcasts.items) |u| alloc.free(u.steps);
        upcasts.deinit(alloc);
    }
    var seen_bases = std.StringHashMapUnmanaged(void).empty;
    defer seen_bases.deinit(alloc);
    try collectUpcastPaths(alloc, iface, &.{}, &upcasts, &seen_bases);

    try w.emitEntityUpcastImpls(name, ffi, upcasts.items);
    try w.emitEntityMainImpl(iface, name, ffi, upcasts.items);
}

// ── Interface C-ABI validation (rejects unsupported C-ABI layouts before emit) ─

pub fn validateInterfaces(alloc: std.mem.Allocator, spec: *const ir.Spec, diagnostic: ?*std.Io.Writer) !void {
    var dummy = std.ArrayList(u8).empty;
    defer dummy.deinit(alloc);
    const default_opts = interface.Options{ .input_stem = "", .diagnostic = diagnostic };
    var gen = FfiGen{
        .alloc = alloc,
        .spec = spec,
        .opts = &default_opts,
        .out = &dummy,
    };
    defer gen.deinit();
    try gen.collectAll(spec.items, false);
}

// ── File-level __zidl_ffi module emitter ──────────────────────────────────────

pub fn emitFfiModule(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: *const interface.Options,
    out: *std.ArrayList(u8),
) !void {
    try opts.validateHandleRetirement();
    var gen = FfiGen{
        .alloc = alloc,
        .spec = spec,
        .opts = opts,
        .out = out,
    };
    defer gen.deinit();
    try gen.emit();
}

const FfiGen = struct {
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: *const interface.Options,
    out: *std.ArrayList(u8),
    ffi_prefix: []const u8 = "",
    mod_depth: usize = 1,
    structs: std.ArrayListUnmanaged(*const ir.Struct) = .empty,
    interfaces: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    callbacks: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
    seen_structs: std.StringHashMapUnmanaged(void) = .empty,
    unions: std.ArrayListUnmanaged(*const ir.Union) = .empty,
    seen_unions: std.StringHashMapUnmanaged(void) = .empty,
    seen_callbacks: std.StringHashMapUnmanaged(void) = .empty,
    seen_externs: std.StringHashMapUnmanaged(void) = .empty,
    loop_id: usize = 0,

    fn deinit(self: *FfiGen) void {
        self.structs.deinit(self.alloc);
        self.interfaces.deinit(self.alloc);
        self.callbacks.deinit(self.alloc);
        self.seen_structs.deinit(self.alloc);
        self.unions.deinit(self.alloc);
        self.seen_unions.deinit(self.alloc);
        self.seen_callbacks.deinit(self.alloc);
        var it = self.seen_externs.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.seen_externs.deinit(self.alloc);
    }

    fn nextId(self: *FfiGen) usize {
        const id = self.loop_id;
        self.loop_id += 1;
        return id;
    }

    fn write(self: *FfiGen, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *FfiGen, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    /// The structs and unions a support walk is inside: one reached again
    /// is a cycle (through a sequence or an `@external` pointer), supported
    /// if the rest of it is, which the frame that first reached it checks.
    const SupportPath = struct {
        items: [64]*const anyopaque = undefined,
        len: usize = 0,

        fn contains(self: *const SupportPath, p: *const anyopaque) bool {
            for (self.items[0..self.len]) |q| if (q == p) return true;
            return false;
        }
    };

    fn isCAbiTypeSupported(tr: ir.TypeRef, path: *SupportPath) bool {
        return switch (tr) {
            .base => |b| !isOpaqueBase(b),
            .string, .wstring => true,
            .fixed_pt => false,
            .map => |m| isCAbiTypeSupported(m.key.*, path) and isCAbiTypeSupported(m.value.*, path),
            .sequence => |seq| isCAbiTypeSupported(seq.element.*, path),
            .named => |td| switch (td) {
                .struct_ => |st| isCAbiStructSupported(st, path),
                .union_ => |u| isCAbiUnionSupported(u, path),
                .typedef => |t| isCAbiTypeSupported(t.type_ref, path),
                .interface => |iface| !ir.isCallbackInterface(iface),
                .enum_, .bitmask, .native => true,
                .bitset, .exception => false,
            },
        };
    }

    fn isCAbiUnionSupported(u: *const ir.Union, path: *SupportPath) bool {
        if (path.contains(u)) return true;
        if (path.len == path.items.len) return false;
        path.items[path.len] = u;
        path.len += 1;
        defer path.len -= 1;
        for (u.cases) |cas| {
            if (!isCAbiTypeSupported(cas.type_ref, path)) return false;
        }
        return true;
    }

    fn isCAbiStructSupported(st: *const ir.Struct, path: *SupportPath) bool {
        if (path.contains(st)) return true;
        if (path.len == path.items.len) return false;
        path.items[path.len] = st;
        path.len += 1;
        defer path.len -= 1;
        if (st.base) |b| {
            if (b != .struct_ or !isCAbiStructSupported(b.struct_, path)) return false;
        }
        for (st.members) |m| {
            if (!isCAbiTypeSupported(m.type_ref, path)) return false;
        }
        return true;
    }

    fn collectAll(self: *FfiGen, items: []const ir.ModuleItem, imported: bool) anyerror!void {
        for (items) |item| switch (item) {
            .module => |m| try self.collectAll(m.items, imported or m.is_imported),
            .type_decl => |td| switch (td) {
                .struct_ => |s| {
                    // Emit C mirrors for supported standalone data structs so downstream
                    // files using `--rust-import-module` can import `C_<Struct>` / helpers.
                    // Unsupported structs (e.g., containing a fixed-point number or bitset) are skipped
                    // here and rejected with error.UnsupportedRustCAbiType if any interface
                    // actually references them.
                    var path: SupportPath = .{};
                    if (!imported and isCAbiStructSupported(s, &path)) try self.addStruct(s);
                },
                // Likewise for unions: a downstream file imports `C_<Union>` and its helpers.
                .union_ => |u| {
                    var path: SupportPath = .{};
                    if (!imported and isCAbiUnionSupported(u, &path)) try self.addUnion(u);
                },
                .interface => |iface| {
                    if (ir.isCallbackInterface(iface)) {
                        if (!imported) try self.addCallback(iface);
                    } else if (!imported) {
                        try self.interfaces.append(self.alloc, iface);
                        try self.collectInterfaceDeps(iface);
                    }
                },
                else => {},
            },
            .const_ => {},
        };
    }

    fn collectInterfaceDeps(self: *FfiGen, iface: *const ir.Interface) anyerror!void {
        for (iface.constructors) |op| try self.collectOpDeps(iface, op);
        for (iface.statics) |op| try self.collectOpDeps(iface, op);
        for (iface.operations) |op| try self.collectOpDeps(iface, op);
        for (iface.attributes) |attr| {
            try self.rejectBareLongDouble(attr.type_ref, iface.qualified_name, attr.name);
            try self.rejectOpaque(attr.type_ref, iface.qualified_name, attr.name);
            try self.collectTypeRefDeps(attr.type_ref);
        }
        for (iface.bases) |b| {
            if (b == .interface) try self.collectInterfaceDeps(b.interface);
        }
    }

    fn collectOpDeps(self: *FfiGen, iface: *const ir.Interface, op: ir.Operation) anyerror!void {
        const owner = try std.fmt.allocPrint(self.alloc, "{s}::{s}", .{ iface.qualified_name, op.name });
        defer self.alloc.free(owner);
        if (op.return_type) |rt| {
            try self.rejectBareLongDouble(rt, owner, "result");
            try self.rejectOpaque(rt, owner, "result");
            try self.collectTypeRefDeps(rt);
        }
        for (op.params) |p| {
            try self.rejectBareLongDouble(p.type_ref, owner, p.name);
            try self.rejectOpaque(p.type_ref, owner, p.name);
            try self.collectTypeRefDeps(p.type_ref);
        }
    }

    /// A `long double` crosses inside structs, unions and sequences, as
    /// `CFloat128`; on its own it would cross by value, which the method,
    /// attribute and callback glue doesn't convert yet.
    fn rejectBareLongDouble(self: *FfiGen, tr: ir.TypeRef, owner: []const u8, what: []const u8) anyerror!void {
        const resolved = cdr_skip.resolveAlias(tr);
        if (resolved != .base or resolved.base != .long_double) return;
        try self.opts.unsupportedMember("Rust", owner, what, "the C ABI does not pass a long double on its own yet; put it in a struct", error.UnsupportedRustCAbiType);
    }

    /// Rust holds `any`, `Object` and `ValueBase` as `()`, which has nothing
    /// to put in the C ABI's `void *`.
    fn isOpaqueBase(b: ast.BaseTypeSpec) bool {
        return b == .any or b == .object or b == .value_base;
    }

    fn rejectOpaque(self: *FfiGen, tr: ir.TypeRef, owner: []const u8, what: []const u8) anyerror!void {
        const resolved = cdr_skip.resolveAlias(tr);
        switch (resolved) {
            .base => |b| if (isOpaqueBase(b)) try self.opts.unsupportedMember("Rust", owner, what, "the C ABI does not pass any, Object or ValueBase yet", error.UnsupportedRustCAbiType),
            .sequence => |seq| try self.rejectOpaque(seq.element.*, owner, what),
            .map => |m| {
                try self.rejectOpaque(m.key.*, owner, what);
                try self.rejectOpaque(m.value.*, owner, what);
            },
            else => {},
        }
    }

    fn addCallback(self: *FfiGen, cb: *const ir.Interface) anyerror!void {
        const gop = try self.seen_callbacks.getOrPut(self.alloc, cb.qualified_name);
        if (gop.found_existing) return;
        for (cb.bases) |b| {
            if (b == .interface) try self.addCallback(b.interface);
        }
        for (cb.operations) |op| try self.collectOpDeps(cb, op);
        try self.callbacks.append(self.alloc, cb);
    }

    fn addStruct(self: *FfiGen, s: *const ir.Struct) anyerror!void {
        const gop = try self.seen_structs.getOrPut(self.alloc, s.qualified_name);
        if (gop.found_existing) return;
        if (s.base) |b| {
            if (b == .struct_) try self.addStruct(b.struct_);
        }
        for (s.members) |m| {
            try self.rejectOpaque(m.type_ref, s.qualified_name, m.name);
            try self.collectTypeRefDeps(m.type_ref);
        }
        try self.structs.append(self.alloc, s);
    }

    fn addUnion(self: *FfiGen, u: *const ir.Union) anyerror!void {
        const gop = try self.seen_unions.getOrPut(self.alloc, u.qualified_name);
        if (gop.found_existing) return;
        for (u.cases) |cas| {
            try self.rejectOpaque(cas.type_ref, u.qualified_name, cas.name);
            try self.collectTypeRefDeps(cas.type_ref);
        }
        try self.unions.append(self.alloc, u);
    }

    fn collectTypeRefDeps(self: *FfiGen, tr: ir.TypeRef) anyerror!void {
        switch (tr) {
            .base => {},
            .string, .wstring => {},
            .fixed_pt => return error.UnsupportedRustCAbiType,
            .map => |m| {
                try self.collectTypeRefDeps(m.key.*);
                try self.collectTypeRefDeps(m.value.*);
            },
            .sequence => |seq| try self.collectTypeRefDeps(seq.element.*),
            .named => |td| switch (td) {
                .struct_ => |s| try self.addStruct(s),
                .union_ => |u| try self.addUnion(u),
                .typedef => |t| try self.collectTypeRefDeps(t.type_ref),
                .interface => |iface| if (ir.isCallbackInterface(iface)) try self.addCallback(iface),
                .enum_, .bitmask, .native => {},
                .bitset, .exception => return error.UnsupportedRustCAbiType,
            },
        }
    }

    fn rustPathFromFfi(self: *const FfiGen, qname: []const u8) ![]u8 {
        var w = Writer{
            .alloc = self.alloc,
            .out = self.out,
            .opts = self.opts,
            .mod_depth = self.mod_depth,
            .depth = 0,
        };
        return w.qualifiedRustPath(qname);
    }

    fn importedFfiPath(self: *const FfiGen, qname: []const u8) !?[]u8 {
        const sep = std.mem.indexOf(u8, qname, "::") orelse return null;
        const root_mod = qname[0..sep];
        for (self.opts.rust_import_modules) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            if (std.mem.eql(u8, entry[0..eq], root_mod)) {
                const ov = entry[eq + 1 ..];
                if (ov.len > 0) {
                    return try std.fmt.allocPrint(self.alloc, "{s}::__zidl_ffi", .{ov});
                }
            }
        }
        return null;
    }

    fn cTypeForTypeRef(self: *const FfiGen, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        var inner = try self.cTypeNoDims(tr);
        errdefer self.alloc.free(inner);
        var idx = dims.len;
        while (idx > 0) {
            idx -= 1;
            const wrapped = try std.fmt.allocPrint(self.alloc, "[{s}; {d}]", .{ inner, dims[idx] });
            self.alloc.free(inner);
            inner = wrapped;
        }
        return inner;
    }

    fn cTypeNoDims(self: *const FfiGen, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| if (b == .long_double)
                std.fmt.allocPrint(self.alloc, "{s}CFloat128", .{self.ffi_prefix})
            else
                self.alloc.dupe(u8, rustBaseCType(b)),
            .string => |bound| if (bound) |n|
                std.fmt.allocPrint(self.alloc, "[::core::ffi::c_char; {d}]", .{n + 1})
            else
                self.alloc.dupe(u8, "*mut ::core::ffi::c_char"),
            .wstring => |bound| if (bound) |n|
                std.fmt.allocPrint(self.alloc, "[u16; {d}]", .{n + 1})
            else
                self.alloc.dupe(u8, "*mut u16"),
            .fixed_pt => error.UnsupportedRustCAbiType,
            .map => |m| blk: {
                const k = try self.cTypeForTypeRef(m.key.*, &.{});
                defer self.alloc.free(k);
                const v = try self.cTypeForTypeRef(m.value.*, &.{});
                defer self.alloc.free(v);
                break :blk std.fmt.allocPrint(self.alloc, "{s}CSeq<{s}CMapEntry<{s}, {s}>>", .{ self.ffi_prefix, self.ffi_prefix, k, v });
            },
            .sequence => |seq| blk: {
                const elem = try self.cTypeForTypeRef(seq.element.*, &.{});
                defer self.alloc.free(elem);
                break :blk std.fmt.allocPrint(self.alloc, "{s}CSeq<{s}>", .{ self.ffi_prefix, elem });
            },
            .named => |td| switch (td) {
                .typedef => |t| self.cTypeForTypeRef(t.type_ref, t.dimensions),
                .enum_ => self.alloc.dupe(u8, "i32"),
                .bitmask => |bm| self.alloc.dupe(u8, bitmaskCType(bm.annotations.bit_bound)),
                .struct_ => |s| blk: {
                    const cn = try cName(self.alloc, self.opts, s.qualified_name);
                    defer self.alloc.free(cn);
                    break :blk std.fmt.allocPrint(self.alloc, "{s}C_{s}", .{ self.ffi_prefix, cn });
                },
                .interface => |iface| if (ir.isCallbackInterface(iface)) blk: {
                    const cn = try cName(self.alloc, self.opts, iface.qualified_name);
                    defer self.alloc.free(cn);
                    break :blk std.fmt.allocPrint(self.alloc, "{s}C_{s}", .{ self.ffi_prefix, cn });
                } else self.alloc.dupe(u8, "*mut ::core::ffi::c_void"),
                .native => self.alloc.dupe(u8, "*mut ::core::ffi::c_void"),
                .union_ => |u| blk: {
                    const cn = try cName(self.alloc, self.opts, u.qualified_name);
                    defer self.alloc.free(cn);
                    break :blk std.fmt.allocPrint(self.alloc, "{s}C_{s}", .{ self.ffi_prefix, cn });
                },
                .bitset, .exception => error.UnsupportedRustCAbiType,
            },
        };
    }

    fn cParamType(self: *const FfiGen, p: ir.Parameter) ![]u8 {
        const resolved = cdr_skip.resolveAlias(p.type_ref);
        return switch (p.mode) {
            .in_ => switch (resolved) {
                .string => self.alloc.dupe(u8, "*const ::core::ffi::c_char"),
                .wstring => self.alloc.dupe(u8, "*const u16"),
                else => blk: {
                    const base = try self.cTypeForTypeRef(p.type_ref, &.{});
                    defer self.alloc.free(base);
                    if (isCPrimitive(p.type_ref)) {
                        break :blk self.alloc.dupe(u8, base);
                    }
                    break :blk std.fmt.allocPrint(self.alloc, "*const {s}", .{base});
                },
            },
            .out, .inout => blk: {
                const base = try self.cTypeForTypeRef(p.type_ref, &.{});
                defer self.alloc.free(base);
                break :blk std.fmt.allocPrint(self.alloc, "*mut {s}", .{base});
            },
        };
    }

    fn cReturnType(self: *const FfiGen, rt: ?ir.TypeRef) ![]u8 {
        const tr = rt orelse return self.alloc.dupe(u8, "()");
        const resolved = cdr_skip.resolveAlias(tr);
        return switch (resolved) {
            .string => self.alloc.dupe(u8, "*const ::core::ffi::c_char"),
            .wstring => self.alloc.dupe(u8, "*const u16"),
            else => self.cTypeForTypeRef(tr, &.{}),
        };
    }

    fn emit(self: *FfiGen) !void {
        try self.collectAll(self.spec.items, false);

        try self.write(
            \\
            \\#[doc(hidden)]
            \\pub mod __zidl_ffi {
            \\    use ::core::ffi::{c_char, c_int, c_void};
            \\    use ::core::sync::atomic::{AtomicUsize, Ordering};
            \\    use ::std::collections::HashMap;
            \\    use ::std::sync::{Arc, Condvar, Mutex, Once, OnceLock, Weak};
            \\
            \\    struct ListenerReg<T: ?Sized> {
            \\        refcount: AtomicUsize,
            \\        listener: Arc<T>,
            \\    }
            \\
            \\    #[repr(C)]
            \\    #[derive(Copy, Clone, Debug)]
            \\    pub struct CSeq<T> {
            \\        pub _maximum: u32,
            \\        pub _length: u32,
            \\        pub _buffer: *mut T,
            \\        pub _release: bool,
            \\    }
            \\
            \\    impl<T> CSeq<T> {
            \\        pub const fn empty() -> Self {
            \\            Self { _maximum: 0, _length: 0, _buffer: ::core::ptr::null_mut(), _release: false }
            \\        }
            \\    }
            \\
            \\    /// An entry of a C map, which is a `CSeq` of them.
            \\    #[repr(C)]
            \\    #[derive(Copy, Clone, Debug)]
            \\    pub struct CMapEntry<K, V> {
            \\        pub key: K,
            \\        pub value: V,
            \\    }
            \\
            \\    /// C's `ZidlFloat128`: binary128, most significant byte first.
            \\    #[repr(C)]
            \\    #[derive(Copy, Clone, Debug)]
            \\    pub struct CFloat128 {
            \\        pub bytes: [u8; 16],
            \\    }
            \\
        );

        // C allocator bridge (either zidl_cdr_alloc/free or libc malloc/free)
        if (self.opts.rust_c_api_cdr_allocator) {
            try self.write(
                \\    extern "C" {
                \\        fn zidl_cdr_alloc(size: usize) -> *mut c_void;
                \\        fn zidl_cdr_free(ptr: *mut c_void, size: usize);
                \\        fn zidl_cdr_free_str(s: *mut c_char);
                \\        fn zidl_cdr_free_wstr(s: *mut u16);
                \\    }
                \\    pub unsafe fn c_alloc(size: usize) -> *mut c_void {
                \\        if size == 0 { return ::core::ptr::null_mut(); }
                \\        zidl_cdr_alloc(size)
                \\    }
                \\    pub unsafe fn c_free(ptr: *mut c_void, size: usize) {
                \\        if !ptr.is_null() { zidl_cdr_free(ptr, size); }
                \\    }
                \\    pub unsafe fn c_free_str(s: *mut c_char) {
                \\        if !s.is_null() { zidl_cdr_free_str(s); }
                \\    }
                \\    pub unsafe fn c_free_wstr(s: *mut u16) {
                \\        if !s.is_null() { zidl_cdr_free_wstr(s); }
                \\    }
                \\
            );
        } else {
            try self.write(
                \\    extern "C" {
                \\        fn malloc(size: usize) -> *mut c_void;
                \\        fn free(ptr: *mut c_void);
                \\    }
                \\    pub unsafe fn c_alloc(size: usize) -> *mut c_void {
                \\        if size == 0 { return ::core::ptr::null_mut(); }
                \\        malloc(size)
                \\    }
                \\    pub unsafe fn c_free(ptr: *mut c_void, _size: usize) {
                \\        if !ptr.is_null() { free(ptr); }
                \\    }
                \\    pub unsafe fn c_free_str(s: *mut c_char) {
                \\        if !s.is_null() { free(s as *mut c_void); }
                \\    }
                \\    pub unsafe fn c_free_wstr(s: *mut u16) {
                \\        if !s.is_null() { free(s as *mut c_void); }
                \\    }
                \\
            );
        }

        // String & wstring marshaling helpers
        try self.write(
            \\    pub unsafe fn string_to_c_checked(s: &str) -> ::core::result::Result<*mut c_char, ()> {
            \\        let bytes = s.as_bytes();
            \\        let len = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
            \\        let Some(alloc_len) = len.checked_add(1) else { return Err(()); };
            \\        let ptr = c_alloc(alloc_len) as *mut u8;
            \\        if ptr.is_null() { return Err(()); }
            \\        if len > 0 { ::core::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, len); }
            \\        *ptr.add(len) = 0;
            \\        Ok(ptr as *mut c_char)
            \\    }
            \\
            \\    pub unsafe fn string_to_c(s: &str) -> *mut c_char {
            \\        string_to_c_checked(s).unwrap_or(::core::ptr::null_mut())
            \\    }
            \\
            \\    /// What an `@external` C member points at, read only; a NULL one,
            \\    /// which C should not send unless it is `@optional`, reads as a
            \\    /// zeroed C value.
            \\    pub unsafe fn ext_or_zeroed<T: Copy>(p: *const T) -> T {
            \\        if p.is_null() { ::core::mem::zeroed() } else { *p }
            \\    }
            \\    pub unsafe fn c_to_string(p: *const c_char) -> ::std::string::String {
            \\        if p.is_null() { return ::std::string::String::new(); }
            \\        ::std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned()
            \\    }
            \\
            \\    pub unsafe fn copy_bounded_str_to_c<const N: usize>(s: &str) -> [c_char; N] {
            \\        let mut out = [0 as c_char; N];
            \\        if N == 0 { return out; }
            \\        let bytes = s.as_bytes();
            \\        let max = N - 1;
            \\        let n = bytes.len().min(max);
            \\        for i in 0..n {
            \\            if bytes[i] == 0 { break; }
            \\            out[i] = bytes[i] as c_char;
            \\        }
            \\        out
            \\    }
            \\
            \\    pub unsafe fn bounded_str_from_c<const N: usize>(buf: &[c_char; N]) -> ::std::string::String {
            \\        let mut bytes = ::std::vec::Vec::new();
            \\        for &c in buf {
            \\            if c == 0 { break; }
            \\            bytes.push(c as u8);
            \\        }
            \\        ::std::string::String::from_utf8_lossy(&bytes).into_owned()
            \\    }
            \\
            \\    pub unsafe fn wstring_to_c_checked(s: &str) -> ::core::result::Result<*mut u16, ()> {
            \\        let units: ::std::vec::Vec<u16> = s.encode_utf16().take_while(|&u| u != 0).collect();
            \\        let Some(alloc_bytes) = units.len().checked_add(1).and_then(|n| n.checked_mul(2)) else {
            \\            return Err(());
            \\        };
            \\        let ptr = c_alloc(alloc_bytes) as *mut u16;
            \\        if ptr.is_null() { return Err(()); }
            \\        if !units.is_empty() {
            \\            ::core::ptr::copy_nonoverlapping(units.as_ptr(), ptr, units.len());
            \\        }
            \\        *ptr.add(units.len()) = 0;
            \\        Ok(ptr)
            \\    }
            \\
            \\    pub unsafe fn wstring_to_c(s: &str) -> *mut u16 {
            \\        wstring_to_c_checked(s).unwrap_or(::core::ptr::null_mut())
            \\    }
            \\
            \\    pub unsafe fn c_to_wstring(p: *const u16) -> ::std::string::String {
            \\        if p.is_null() { return ::std::string::String::new(); }
            \\        let mut len = 0usize;
            \\        while *p.add(len) != 0 { len += 1; }
            \\        let slice = ::core::slice::from_raw_parts(p, len);
            \\        ::std::string::String::from_utf16_lossy(slice)
            \\    }
            \\
            \\    pub unsafe fn copy_bounded_wstr_to_c<const N: usize>(s: &str) -> [u16; N] {
            \\        let mut out = [0u16; N];
            \\        if N == 0 { return out; }
            \\        for (i, u) in s.encode_utf16().take(N - 1).enumerate() {
            \\            if u == 0 { break; }
            \\            out[i] = u;
            \\        }
            \\        out
            \\    }
            \\
            \\    pub unsafe fn bounded_wstr_from_c<const N: usize>(buf: &[u16; N]) -> ::std::string::String {
            \\        let len = buf.iter().position(|&u| u == 0).unwrap_or(N);
            \\        ::std::string::String::from_utf16_lossy(&buf[..len])
            \\    }
            \\
        );

        // Handle lifetime & retirement runtime
        if (self.opts.handle_retire_hook.len > 0) {
            try self.print(
                \\    extern "C" {{
                \\        fn {s}_observe(cb: extern "C" fn(*mut c_void, *mut c_void), ctx: *mut c_void) -> c_int;
                \\    }}
                \\
            , .{self.opts.handle_retire_hook});
        }
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\    extern "C" {{
                \\        fn {s}(handle: *mut c_void) -> c_int;
                \\    }}
                \\
            , .{self.opts.handle_retire_query});
        }
        if (self.opts.listener_failure_report.len > 0) {
            try self.print(
                \\    extern "C" {{
                \\        fn {s}(reason: c_int) -> bool;
                \\    }}
                \\    pub fn report_listener_failure(reason: c_int) {{
                \\        unsafe {{ let _ = {s}(reason); }}
                \\    }}
                \\
            , .{ self.opts.listener_failure_report, self.opts.listener_failure_report });
        } else {
            try self.write(
                \\    pub fn report_listener_failure(_reason: c_int) {}
                \\
            );
        }

        try self.write(
            \\    #[derive(Debug)]
            \\    struct HandleState {
            \\        retired: bool,
            \\        destroying: bool,
            \\        active_calls: usize,
            \\        active_threads: ::std::vec::Vec<(::std::thread::ThreadId, usize)>,
            \\    }
            \\
            \\    impl HandleState {
            \\        fn add_caller(&mut self, tid: ::std::thread::ThreadId) {
            \\            self.active_calls += 1;
            \\            if let Some(entry) = self.active_threads.iter_mut().find(|(t, _)| *t == tid) {
            \\                entry.1 += 1;
            \\            } else {
            \\                self.active_threads.push((tid, 1));
            \\            }
            \\        }
            \\        fn remove_caller(&mut self, tid: ::std::thread::ThreadId) {
            \\            self.active_calls -= 1;
            \\            if let Some(pos) = self.active_threads.iter().position(|(t, _)| *t == tid) {
            \\                if self.active_threads[pos].1 <= 1 {
            \\                    self.active_threads.swap_remove(pos);
            \\                } else {
            \\                    self.active_threads[pos].1 -= 1;
            \\                }
            \\            }
            \\        }
            \\        fn has_caller(&self, tid: ::std::thread::ThreadId) -> bool {
            \\            self.active_threads.iter().any(|(t, _)| *t == tid)
            \\        }
            \\    }
            \\
            \\    #[derive(Debug)]
            \\    struct HandleInner {
            \\        raw: usize,
            \\        state: Mutex<HandleState>,
            \\        cv: Condvar,
            \\    }
            \\
            \\    pub struct CallGuard<'a> {
            \\        inner: &'a HandleInner,
            \\        raw: *mut c_void,
            \\        tid: ::std::thread::ThreadId,
            \\    }
            \\
            \\    impl<'a> CallGuard<'a> {
            \\        pub fn raw(&self) -> *mut c_void { self.raw }
            \\    }
            \\
            \\    impl<'a> Drop for CallGuard<'a> {
            \\        fn drop(&mut self) {
            \\            let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            st.remove_caller(self.tid);
            \\            if st.active_calls == 0 && st.destroying {
            \\                self.inner.cv.notify_all();
            \\            }
            \\        }
            \\    }
            \\
            \\    pub struct OwnedCallGuard {
            \\        inner: Arc<HandleInner>,
            \\        raw: *mut c_void,
            \\        tid: ::std::thread::ThreadId,
            \\    }
            \\
            \\    impl OwnedCallGuard {
            \\        pub fn raw(&self) -> *mut c_void { self.raw }
            \\    }
            \\
            \\    impl Drop for OwnedCallGuard {
            \\        fn drop(&mut self) {
            \\            let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            st.remove_caller(self.tid);
            \\            if st.active_calls == 0 && st.destroying {
            \\                self.inner.cv.notify_all();
            \\            }
            \\        }
            \\    }
            \\
            \\    pub struct DestroyGuard<'a> {
            \\        inner: &'a HandleInner,
            \\        raw: *mut c_void,
            \\        finished: bool,
            \\    }
            \\
            \\    impl<'a> DestroyGuard<'a> {
            \\        pub fn raw(&self) -> *mut c_void { self.raw }
            \\        pub fn finish_retire(mut self) {
            \\            let need_notify = {
            \\                let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            \\                let was_retired = st.retired;
            \\                st.retired = true;
            \\                st.destroying = false;
            \\                self.inner.cv.notify_all();
            \\                !was_retired
            \\            };
            \\            self.finished = true;
            \\            if need_notify {
            \\                on_handle_retired(::core::ptr::null_mut(), self.raw);
            \\            }
            \\        }
            \\    }
            \\
            \\    impl<'a> Drop for DestroyGuard<'a> {
            \\        fn drop(&mut self) {
            \\            if !self.finished {
            \\                let mut st = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            \\                st.destroying = false;
            \\                self.inner.cv.notify_all();
            \\            }
            \\        }
            \\    }
            \\
            \\    #[derive(Clone, Debug)]
            \\    pub struct EntityHandle {
            \\        inner: Option<Arc<HandleInner>>,
            \\    }
            \\
            \\    fn retire_table() -> &'static Mutex<HashMap<usize, ::std::vec::Vec<Weak<HandleInner>>>> {
            \\        static TABLE: OnceLock<Mutex<HashMap<usize, ::std::vec::Vec<Weak<HandleInner>>>>> = OnceLock::new();
            \\        TABLE.get_or_init(|| Mutex::new(HashMap::new()))
            \\    }
            \\
            \\    extern "C" fn on_handle_retired(_ctx: *mut c_void, handle: *mut c_void) {
            \\        let key = handle as usize;
            \\        if key == 0 { return; }
            \\        let arcs: ::std::vec::Vec<Arc<HandleInner>> = if let Ok(mut map) = retire_table().lock() {
            \\            if let Some(entries) = map.remove(&key) {
            \\                entries.into_iter().filter_map(|w| w.upgrade()).collect()
            \\            } else {
            \\                ::std::vec::Vec::new()
            \\            }
            \\        } else {
            \\            ::std::vec::Vec::new()
            \\        };
            \\        for arc in arcs {
            \\            let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            st.retired = true;
            \\            arc.cv.notify_all();
            \\        }
            \\    }
            \\
            \\    fn ensure_retire_observer() {
            \\        static INIT: Once = Once::new();
            \\        INIT.call_once(|| {
            \\
        );
        if (self.opts.handle_retire_hook.len > 0) {
            try self.print(
                \\            unsafe {{ let _ = {s}_observe(on_handle_retired, ::core::ptr::null_mut()); }}
                \\
            , .{self.opts.handle_retire_hook});
        }
        try self.write(
            \\        });
            \\    }
            \\
            \\    pub unsafe fn box_handle(raw: *mut c_void) -> Option<EntityHandle> {
            \\        if raw.is_null() { return None; }
            \\        ensure_retire_observer();
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\        if {s}(raw) != 0 {{ return None; }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\        let key = raw as usize;
            \\        if let Ok(mut map) = retire_table().lock() {
            \\            let slot = map.entry(key).or_default();
            \\            slot.retain(|w| w.strong_count() > 0);
            \\            for w in slot.iter() {
            \\                if let Some(existing) = w.upgrade() {
            \\                    let st = existing.state.lock().unwrap_or_else(|e| e.into_inner());
            \\                    if !st.retired && !st.destroying {
            \\                        drop(st);
            \\                        return Some(EntityHandle { inner: Some(existing) });
            \\                    }
            \\                }
            \\            }
            \\            let inner = Arc::new(HandleInner {
            \\                raw: key,
            \\                state: Mutex::new(HandleState {
            \\                    retired: false,
            \\                    destroying: false,
            \\                    active_calls: 0,
            \\                    active_threads: ::std::vec::Vec::new(),
            \\                }),
            \\                cv: Condvar::new(),
            \\            });
            \\            slot.push(Arc::downgrade(&inner));
            \\            return Some(EntityHandle { inner: Some(inner) });
            \\        }
            \\        let inner = Arc::new(HandleInner {
            \\            raw: key,
            \\            state: Mutex::new(HandleState {
            \\                retired: false,
            \\                destroying: false,
            \\                active_calls: 0,
            \\                active_threads: ::std::vec::Vec::new(),
            \\            }),
            \\            cv: Condvar::new(),
            \\        });
            \\        Some(EntityHandle { inner: Some(inner) })
            \\    }
            \\
            \\    impl EntityHandle {
            \\        pub const fn nil() -> Self { Self { inner: None } }
            \\        pub fn is_retired(&self) -> bool {
            \\            match &self.inner {
            \\                None => false,
            \\                Some(arc) => {
            \\                    let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\                    if st.retired { return true; }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\                    if unsafe {{ {s}(arc.raw as *mut c_void) }} != 0 {{
                \\                        st.retired = true;
                \\                        arc.cv.notify_all();
                \\                        return true;
                \\                    }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\                    false
            \\                }
            \\            }
            \\        }
            \\        pub fn raw(&self) -> *mut c_void {
            \\            let Some(arc) = &self.inner else { return ::core::ptr::null_mut(); };
            \\            let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            if st.retired || st.destroying { return ::core::ptr::null_mut(); }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\            if unsafe {{ {s}(arc.raw as *mut c_void) }} != 0 {{
                \\                st.retired = true;
                \\                arc.cv.notify_all();
                \\                return ::core::ptr::null_mut();
                \\            }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\            arc.raw as *mut c_void
            \\        }
            \\        pub fn enter_call(&self) -> Option<CallGuard<'_>> {
            \\            let arc = self.inner.as_ref()?;
            \\            let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            if st.retired || st.destroying { return None; }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\            if unsafe {{ {s}(arc.raw as *mut c_void) }} != 0 {{
                \\                st.retired = true;
                \\                arc.cv.notify_all();
                \\                return None;
                \\            }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\            let tid = ::std::thread::current().id();
            \\            st.add_caller(tid);
            \\            Some(CallGuard { inner: arc, raw: arc.raw as *mut c_void, tid })
            \\        }
            \\        pub fn enter_call_owned(&self) -> Option<OwnedCallGuard> {
            \\            let arc = self.inner.as_ref()?;
            \\            let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            if st.retired || st.destroying { return None; }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\            if unsafe {{ {s}(arc.raw as *mut c_void) }} != 0 {{
                \\                st.retired = true;
                \\                arc.cv.notify_all();
                \\                return None;
                \\            }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\            let tid = ::std::thread::current().id();
            \\            st.add_caller(tid);
            \\            Some(OwnedCallGuard { inner: Arc::clone(arc), raw: arc.raw as *mut c_void, tid })
            \\        }
            \\        pub fn begin_destroy(&self) -> Option<DestroyGuard<'_>> {
            \\            let arc = self.inner.as_ref()?;
            \\            let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\            let tid = ::std::thread::current().id();
            \\            if st.retired || st.destroying || st.has_caller(tid) { return None; }
            \\
        );
        if (self.opts.handle_retire_query.len > 0) {
            try self.print(
                \\            if unsafe {{ {s}(arc.raw as *mut c_void) }} != 0 {{
                \\                st.retired = true;
                \\                arc.cv.notify_all();
                \\                return None;
                \\            }}
                \\
            , .{self.opts.handle_retire_query});
        }
        try self.write(
            \\            st.destroying = true;
            \\            while st.active_calls > 0 {
            \\                st = arc.cv.wait(st).unwrap_or_else(|e| e.into_inner());
            \\            }
            \\            if st.retired {
            \\                st.destroying = false;
            \\                arc.cv.notify_all();
            \\                return None;
            \\            }
            \\            Some(DestroyGuard { inner: arc, raw: arc.raw as *mut c_void, finished: false })
            \\        }
            \\        pub fn retire(&self) {
            \\            if let Some(arc) = &self.inner {
            \\                let need_notify = {
            \\                    let mut st = arc.state.lock().unwrap_or_else(|e| e.into_inner());
            \\                    let was_retired = st.retired;
            \\                    st.retired = true;
            \\                    arc.cv.notify_all();
            \\                    !was_retired
            \\                };
            \\                if need_notify {
            \\                    on_handle_retired(::core::ptr::null_mut(), arc.raw as *mut c_void);
            \\                }
            \\            }
            \\        }
            \\    }
            \\
        );

        // Emit #[repr(C)] struct mirrors and marshalers (re-exporting imported ones from their defining __zidl_ffi)
        for (self.structs.items) |s| {
            if (try self.importedFfiPath(s.qualified_name)) |imp_ffi| {
                defer self.alloc.free(imp_ffi);
                const cn = try cName(self.alloc, self.opts, s.qualified_name);
                defer self.alloc.free(cn);
                try self.print(
                    "    pub use {s}::{{C_{s}, to_c_{s}, from_c_{s}, free_c_{s}}};\n",
                    .{ imp_ffi, cn, cn, cn, cn },
                );
            } else {
                try self.emitCStruct(s);
                try self.emitCStructMarshalers(s);
            }
        }

        // Unions' #[repr(C)] mirrors (`{ _d, _u }`, as C lays them out) and marshalers.
        for (self.unions.items) |u| {
            if (try self.importedFfiPath(u.qualified_name)) |imp_ffi| {
                defer self.alloc.free(imp_ffi);
                const cn = try cName(self.alloc, self.opts, u.qualified_name);
                defer self.alloc.free(cn);
                try self.print(
                    "    pub use {s}::{{C_{s}, C_{s}__u, to_c_{s}, from_c_{s}, free_c_{s}}};\n",
                    .{ imp_ffi, cn, cn, cn, cn, cn },
                );
            } else {
                try self.emitCUnion(u);
                try self.emitCUnionMarshalers(u);
            }
        }

        // Emit #[repr(C)] callback listener structs and panic-safe trampolines
        for (self.callbacks.items) |cb| {
            if (try self.importedFfiPath(cb.qualified_name)) |imp_ffi| {
                defer self.alloc.free(imp_ffi);
                const cn = try cName(self.alloc, self.opts, cb.qualified_name);
                defer self.alloc.free(cn);
                try self.print(
                    "    pub use {s}::{{C_{s}, build_c_{s}, drop_failed_{s}, recover_c_{s}}};\n",
                    .{ imp_ffi, cn, cn, cn, cn },
                );
            } else {
                try self.emitCCallback(cb);
            }
        }

        // Emit extern "C" function declarations for all entity interfaces
        try self.write("\n    extern \"C\" {\n");
        for (self.interfaces.items) |iface| {
            try self.emitInterfaceExterns(iface);
        }
        try self.write("    }\n");

        try self.write("}\n");
    }

    fn emitCStruct(self: *FfiGen, s: *const ir.Struct) !void {
        const cn = try cName(self.alloc, self.opts, s.qualified_name);
        defer self.alloc.free(cn);
        var has_optional = false;
        for (s.members) |m| {
            if (hasPresentBit(m)) {
                has_optional = true;
                break;
            }
        }
        try self.write("\n    #[repr(C)]\n    #[derive(Copy, Clone)]\n");
        try self.print("    pub struct C_{s} {{\n", .{cn});
        if (s.base) |b| {
            const bcn = try cName(self.alloc, self.opts, ir.typeDeclQualifiedName(b));
            defer self.alloc.free(bcn);
            try self.print("        pub _base: C_{s},\n", .{bcn});
        }
        if (has_optional) {
            try self.write("        pub _present: u64,\n");
        }
        for (s.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            const cty = try self.cTypeForTypeRef(m.type_ref, m.dimensions);
            defer self.alloc.free(cty);
            try self.print("        pub {s}: {s}{s},\n", .{ fname, if (m.annotations.is_external) "*mut " else "", cty });
        }
        // C's placeholder member: C has no empty struct.
        if (s.base == null and s.members.len == 0) try self.write("        pub _zidl_empty: u8,\n");
        try self.write("    }\n");
    }

    /// As in C: an `@optional` member has a `_present` bit, unless it is
    /// `@external`, which C holds absent as NULL.
    fn hasPresentBit(m: ir.StructMember) bool {
        return m.annotations.is_optional and !m.annotations.is_external;
    }

    /// Points `dst` (a C `*mut`) at a fresh C value converted from Rust
    /// value `src` (what the `Box` holds); `dst` is set first, so a failed
    /// conversion is freed with the rest.
    fn emitExternalToC(self: *FfiGen, tr: ir.TypeRef, dims: []const u64, dst: []const u8, src: []const u8, pad: []const u8) anyerror!void {
        const cty = try self.cTypeForTypeRef(tr, dims);
        defer self.alloc.free(cty);
        const fp = self.ffi_prefix;
        const id = self.nextId();
        try self.print("{s}let _xp{d} = {s}c_alloc(::core::mem::size_of::<{s}>()) as *mut {s};\n", .{ pad, id, fp, cty, cty });
        try self.print("{s}if _xp{d}.is_null() {{ return Err(()); }}\n", .{ pad, id });
        try self.print("{s}::core::ptr::write_bytes(_xp{d}, 0, 1);\n", .{ pad, id });
        try self.print("{s}{s} = _xp{d};\n", .{ pad, dst, id });
        const target = try std.fmt.allocPrint(self.alloc, "(*_xp{d})", .{id});
        defer self.alloc.free(target);
        try self.emitAssignToC(tr, dims, target, src, pad);
    }

    /// Frees what C `*mut` `expr` points at, and the pointee; NULL is absent.
    fn emitFreeExternal(self: *FfiGen, tr: ir.TypeRef, dims: []const u64, expr: []const u8, pad: []const u8) anyerror!void {
        const cty = try self.cTypeForTypeRef(tr, dims);
        defer self.alloc.free(cty);
        const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
        defer self.alloc.free(inner_pad);
        const value = try std.fmt.allocPrint(self.alloc, "(*{s})", .{expr});
        defer self.alloc.free(value);
        try self.print("{s}if !{s}.is_null() {{\n", .{ pad, expr });
        try self.emitFreeCValue(tr, dims, value, inner_pad);
        try self.print("{s}{s}c_free({s} as *mut c_void, ::core::mem::size_of::<{s}>());\n", .{ inner_pad, self.ffi_prefix, expr, cty });
        try self.print("{s}{s} = ::core::ptr::null_mut();\n", .{ inner_pad, expr });
        try self.print("{s}}}\n", .{pad});
    }

    /// Sets `dst` to the boxed Rust value of what C `*mut` `src` points at
    /// (`Some` of it when `optional`; NULL leaves an optional `dst` as it
    /// is). A NULL, which C should not send for a member that isn't
    /// `@optional`, reads as a zeroed C value would.
    fn emitExternalFromC(self: *FfiGen, tr: ir.TypeRef, dims: []const u64, dst: []const u8, src: []const u8, optional: bool, declare_let: bool, pad: []const u8) anyerror!void {
        const id = self.nextId();
        const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
        defer self.alloc.free(inner_pad);
        const v = try std.fmt.allocPrint(self.alloc, "_xv{d}", .{id});
        defer self.alloc.free(v);
        if (optional) {
            const value = try std.fmt.allocPrint(self.alloc, "(*{s})", .{src});
            defer self.alloc.free(value);
            try self.print("{s}if !{s}.is_null() {{\n", .{ pad, src });
            try self.emitAssignFromC(tr, dims, v, value, inner_pad, true);
            try self.print("{s}{s} = Some(::std::boxed::Box::new({s}));\n", .{ inner_pad, dst, v });
            try self.print("{s}}}\n", .{pad});
            return;
        }
        // A base from another file has that file's C types: not named here.
        const value = try std.fmt.allocPrint(self.alloc, "_xs{d}", .{id});
        defer self.alloc.free(value);
        try self.print("{s}{s}{s} = {{\n", .{ pad, if (declare_let) "let " else "", dst });
        try self.print("{s}let _xs{d} = {s}ext_or_zeroed({s});\n", .{ inner_pad, id, self.ffi_prefix, src });
        try self.emitAssignFromC(tr, dims, v, value, inner_pad, true);
        try self.print("{s}::std::boxed::Box::new({s})\n", .{ inner_pad, v });
        try self.print("{s}}};\n", .{pad});
    }

    fn emitCStructMarshalers(self: *FfiGen, s: *const ir.Struct) !void {
        const cn = try cName(self.alloc, self.opts, s.qualified_name);
        defer self.alloc.free(cn);
        const rty = try self.rustPathFromFfi(s.qualified_name);
        defer self.alloc.free(rty);
        const all_fields = try @import("canonical_key.zig").wireFields(self.alloc, s, false);
        defer self.alloc.free(all_fields);

        // to_c_<cn> (checked allocation with full cleanup on failure)
        try self.print("\n    pub unsafe fn to_c_{s}(src: &{s}) -> ::core::result::Result<C_{s}, ()> {{\n", .{ cn, rty, cn });
        try self.print("        let mut dst: C_{s} = ::core::mem::zeroed();\n", .{cn});
        try self.write("        let _res: ::core::result::Result<(), ()> = (|| {\n");
        if (s.base) |b| {
            if (b == .struct_) {
                try self.emitToCBase(b.struct_, "dst._base", "src");
            }
        }
        var opt_bit: u32 = 0;
        for (s.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            if (m.annotations.is_external) {
                const dst_expr = try std.fmt.allocPrint(self.alloc, "dst.{s}", .{fname});
                defer self.alloc.free(dst_expr);
                if (m.annotations.is_optional) {
                    try self.print("            if let Some(ref _opt) = src.{s} {{\n", .{fname});
                    try self.emitExternalToC(m.type_ref, m.dimensions, dst_expr, "(**_opt)", "                ");
                    try self.write("            }\n");
                } else {
                    const src_expr = try std.fmt.allocPrint(self.alloc, "(*src.{s})", .{fname});
                    defer self.alloc.free(src_expr);
                    try self.write("            {\n");
                    try self.emitExternalToC(m.type_ref, m.dimensions, dst_expr, src_expr, "                ");
                    try self.write("            }\n");
                }
            } else if (m.annotations.is_optional) {
                try self.print("            if let Some(ref _opt) = src.{s} {{\n", .{fname});
                try self.print("                dst._present |= 1u64 << {d};\n", .{opt_bit});
                const dst_expr = try std.fmt.allocPrint(self.alloc, "dst.{s}", .{fname});
                defer self.alloc.free(dst_expr);
                try self.emitAssignToC(m.type_ref, m.dimensions, dst_expr, "(*_opt)", "                ");
                try self.write("            }\n");
                opt_bit += 1;
            } else {
                const dst_expr = try std.fmt.allocPrint(self.alloc, "dst.{s}", .{fname});
                defer self.alloc.free(dst_expr);
                const src_expr = try std.fmt.allocPrint(self.alloc, "src.{s}", .{fname});
                defer self.alloc.free(src_expr);
                try self.emitAssignToC(m.type_ref, m.dimensions, dst_expr, src_expr, "            ");
            }
        }
        try self.write("            Ok(())\n        })();\n");
        try self.write("        if _res.is_err() {\n");
        try self.print("            free_c_{s}(&mut dst);\n", .{cn});
        try self.write("            return Err(());\n");
        try self.write("        }\n");
        try self.write("        Ok(dst)\n    }\n");

        // from_c_<cn>
        try self.print("\n    pub unsafe fn from_c_{s}(src: &C_{s}) -> {s} {{\n", .{ cn, cn, rty });
        try self.print("        let mut dst = {s}::default();\n", .{rty});
        try self.emitFromCStructFields(s, "src", "dst", "        ");
        try self.write("        dst\n    }\n");

        // free_c_<cn>
        try self.print("\n    pub unsafe fn free_c_{s}(val: &mut C_{s}) {{\n", .{ cn, cn });
        if (s.base) |b| {
            if (b == .struct_) {
                const bcn = try cName(self.alloc, self.opts, b.struct_.qualified_name);
                defer self.alloc.free(bcn);
                try self.print("        free_c_{s}(&mut val._base);\n", .{bcn});
            }
        }
        var f_opt_bit: u32 = 0;
        for (s.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            const expr = try std.fmt.allocPrint(self.alloc, "val.{s}", .{fname});
            defer self.alloc.free(expr);
            if (m.annotations.is_external) {
                try self.emitFreeExternal(m.type_ref, m.dimensions, expr, "        ");
            } else if (m.annotations.is_optional) {
                try self.print("        if (val._present & (1u64 << {d})) != 0 {{\n", .{f_opt_bit});
                try self.emitFreeCValue(m.type_ref, m.dimensions, expr, "            ");
                try self.write("        }\n");
                f_opt_bit += 1;
            } else {
                try self.emitFreeCValue(m.type_ref, m.dimensions, expr, "        ");
            }
        }
        try self.write("    }\n");
    }

    fn emitCUnion(self: *FfiGen, u: *const ir.Union) !void {
        const cn = try cName(self.alloc, self.opts, u.qualified_name);
        defer self.alloc.free(cn);
        const disc = try self.cTypeForTypeRef(u.discriminant, &.{});
        defer self.alloc.free(disc);
        try self.write("\n    #[repr(C)]\n    #[derive(Copy, Clone)]\n");
        try self.print("    pub union C_{s}__u {{\n", .{cn});
        for (u.cases) |cas| {
            const fname = try rust.escapeIdentPub(self.alloc, cas.name);
            defer self.alloc.free(fname);
            const cty = try self.cTypeForTypeRef(cas.type_ref, cas.dimensions);
            defer self.alloc.free(cty);
            try self.print("        pub {s}: {s}{s},\n", .{ fname, if (cas.annotations.is_external) "*mut " else "", cty });
        }
        try self.write("    }\n");
        try self.write("\n    #[repr(C)]\n    #[derive(Copy, Clone)]\n");
        try self.print("    pub struct C_{s} {{\n        pub _d: {s},\n        pub _u: C_{s}__u,\n    }}\n", .{ cn, disc, cn });
    }

    /// `expr` (a C discriminant value) selects `cas`, as C reads the union.
    fn cUnionCaseCondition(self: *FfiGen, u: *const ir.Union, cas: ir.UnionCase, expr: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        const is_default = cas.labels.len == 0 or for (cas.labels) |l| {
            if (l == .default) break true;
        } else false;
        if (is_default) {
            for (u.cases) |other| {
                if (std.mem.eql(u8, other.name, cas.name)) continue;
                for (other.labels) |l| {
                    if (l == .default) continue;
                    const lit = try self.cUnionLabel(u, l);
                    defer self.alloc.free(lit);
                    if (out.items.len > 0) try out.appendSlice(self.alloc, " && ");
                    try out.print(self.alloc, "{s} != {s}", .{ expr, lit });
                }
            }
            if (out.items.len == 0) try out.appendSlice(self.alloc, "true");
        } else for (cas.labels) |l| {
            const lit = try self.cUnionLabel(u, l);
            defer self.alloc.free(lit);
            if (out.items.len > 0) try out.appendSlice(self.alloc, " || ");
            try out.print(self.alloc, "{s} == {s}", .{ expr, lit });
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// A label as a value of the C discriminant's type.
    fn cUnionLabel(self: *FfiGen, u: *const ir.Union, label: ir.UnionLabel) ![]u8 {
        const disc = cdr_skip.resolveAlias(u.discriminant);
        const value: i128 = switch (label) {
            .integer => |v| v,
            .boolean => |b| @intFromBool(b),
            .enumerator => |name| blk: {
                if (disc == .named and disc.named == .enum_) {
                    for (disc.named.enum_.enumerators) |e| if (std.mem.eql(u8, e.name, name)) break :blk @intCast(e.value);
                }
                return error.UnsupportedRustCAbiType;
            },
            .default => unreachable,
        };
        if (disc == .base and disc.base == .boolean) return self.alloc.dupe(u8, if (value != 0) "true" else "false");
        const cty = try self.cTypeForTypeRef(u.discriminant, &.{});
        defer self.alloc.free(cty);
        // Primitive integer types take a literal suffix; anything else a cast.
        if (std.mem.indexOfScalar(u8, cty, ':') == null) return std.fmt.allocPrint(self.alloc, "{d}{s}", .{ value, cty });
        return std.fmt.allocPrint(self.alloc, "({d} as {s})", .{ value, cty });
    }

    fn emitCUnionMarshalers(self: *FfiGen, u: *const ir.Union) !void {
        const cn = try cName(self.alloc, self.opts, u.qualified_name);
        defer self.alloc.free(cn);
        const rty = try self.rustPathFromFfi(u.qualified_name);
        defer self.alloc.free(rty);

        // to_c_<cn>: the case is the one C will read, by the discriminant.
        try self.print("\n    pub unsafe fn to_c_{s}(src: &{s}) -> ::core::result::Result<C_{s}, ()> {{\n", .{ cn, rty, cn });
        try self.print("        let mut dst: C_{s} = ::core::mem::zeroed();\n", .{cn});
        try self.emitAssignToC(u.discriminant, &.{}, "dst._d", "src.d", "        ");
        try self.write("        let _res: ::core::result::Result<(), ()> = (|| {\n");
        for (u.cases, 0..) |cas, i| {
            const fname = try rust.escapeIdentPub(self.alloc, cas.name);
            defer self.alloc.free(fname);
            const cond = try self.cUnionCaseCondition(u, cas, "dst._d");
            defer self.alloc.free(cond);
            const dst_expr = try std.fmt.allocPrint(self.alloc, "dst._u.{s}", .{fname});
            defer self.alloc.free(dst_expr);
            try self.print("            {s}if {s} {{\n", .{ if (i == 0) "" else "} else ", cond });
            try self.print("                let {s}Value::{s}(ref _v) = src.value else {{ return Err(()); }};\n", .{ rty, fname });
            if (cas.annotations.is_external) {
                try self.emitExternalToC(cas.type_ref, cas.dimensions, dst_expr, "(**_v)", "                ");
            } else {
                try self.emitAssignToC(cas.type_ref, cas.dimensions, dst_expr, "(*_v)", "                ");
            }
        }
        if (u.cases.len > 0) try self.write("            }\n");
        try self.write("            Ok(())\n        })();\n");
        try self.write("        if _res.is_err() {\n");
        try self.print("            free_c_{s}(&mut dst);\n", .{cn});
        try self.write("            return Err(());\n        }\n        Ok(dst)\n    }\n");

        // from_c_<cn>
        try self.print("\n    pub unsafe fn from_c_{s}(src: &C_{s}) -> {s} {{\n", .{ cn, cn, rty });
        try self.emitAssignFromC(u.discriminant, &.{}, "_d", "src._d", "        ", true);
        try self.write("        let value = ");
        for (u.cases) |cas| {
            const fname = try rust.escapeIdentPub(self.alloc, cas.name);
            defer self.alloc.free(fname);
            const cond = try self.cUnionCaseCondition(u, cas, "src._d");
            defer self.alloc.free(cond);
            const src_expr = try std.fmt.allocPrint(self.alloc, "src._u.{s}", .{fname});
            defer self.alloc.free(src_expr);
            try self.print("if {s} {{\n", .{cond});
            if (cas.annotations.is_external) {
                try self.emitExternalFromC(cas.type_ref, cas.dimensions, "_v", src_expr, false, true, "            ");
            } else {
                try self.emitAssignFromC(cas.type_ref, cas.dimensions, "_v", src_expr, "            ", true);
            }
            try self.print("            {s}Value::{s}(_v)\n        }} else ", .{ rty, fname });
        }
        try self.print("{{ {s}Value::None }};\n", .{rty});
        try self.print("        {s} {{ d: _d, value }}\n    }}\n", .{rty});

        // free_c_<cn>
        try self.print("\n    pub unsafe fn free_c_{s}(val: &mut C_{s}) {{\n", .{ cn, cn });
        for (u.cases) |cas| {
            if (!cas.annotations.is_external and !cValueNeedsFree(cas.type_ref)) continue;
            const fname = try rust.escapeIdentPub(self.alloc, cas.name);
            defer self.alloc.free(fname);
            const cond = try self.cUnionCaseCondition(u, cas, "val._d");
            defer self.alloc.free(cond);
            const expr = try std.fmt.allocPrint(self.alloc, "val._u.{s}", .{fname});
            defer self.alloc.free(expr);
            try self.print("        if {s} {{\n", .{cond});
            if (cas.annotations.is_external) {
                try self.emitFreeExternal(cas.type_ref, cas.dimensions, expr, "            ");
            } else {
                try self.emitFreeCValue(cas.type_ref, cas.dimensions, expr, "            ");
            }
            try self.write("        }\n");
        }
        try self.write("    }\n");
    }

    fn emitToCBase(self: *FfiGen, base: *const ir.Struct, dst_base: []const u8, src_var: []const u8) anyerror!void {
        if (try self.importedFfiPath(base.qualified_name)) |imp_ffi| {
            defer self.alloc.free(imp_ffi);
            // Each file declares its own `CSeq` and `CFloat128`: a base from
            // another file is built as its own Rust value and converted by
            // that file, into that file's C types.
            const path = try self.rustPathFromFfi(base.qualified_name);
            defer self.alloc.free(path);
            const cn = try cName(self.alloc, self.opts, base.qualified_name);
            defer self.alloc.free(cn);
            try self.print("        {{\n            let _base = {s} {{\n", .{path});
            try self.emitBaseFieldClones(base, src_var);
            try self.print("            }};\n            {s} = to_c_{s}(&_base)?;\n        }}\n", .{ dst_base, cn });
            return;
        }
        if (base.base) |parent| {
            if (parent == .struct_) {
                const sub = try std.fmt.allocPrint(self.alloc, "{s}._base", .{dst_base});
                defer self.alloc.free(sub);
                try self.emitToCBase(parent.struct_, sub, src_var);
            }
        }
        var opt_bit: u32 = 0;
        for (base.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            const dst_expr = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ dst_base, fname });
            defer self.alloc.free(dst_expr);
            const src_expr = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ src_var, fname });
            defer self.alloc.free(src_expr);
            if (m.annotations.is_external) {
                if (m.annotations.is_optional) {
                    try self.print("        if let Some(ref _opt) = {s} {{\n", .{src_expr});
                    try self.emitExternalToC(m.type_ref, m.dimensions, dst_expr, "(**_opt)", "            ");
                    try self.write("        }\n");
                } else {
                    const boxed = try std.fmt.allocPrint(self.alloc, "(*{s})", .{src_expr});
                    defer self.alloc.free(boxed);
                    try self.write("        {\n");
                    try self.emitExternalToC(m.type_ref, m.dimensions, dst_expr, boxed, "            ");
                    try self.write("        }\n");
                }
            } else if (m.annotations.is_optional) {
                try self.print("        if let Some(ref _opt) = {s} {{\n", .{src_expr});
                try self.print("            {s}._present |= 1u64 << {d};\n", .{ dst_base, opt_bit });
                try self.emitAssignToC(m.type_ref, m.dimensions, dst_expr, "(*_opt)", "            ");
                try self.write("        }\n");
                opt_bit += 1;
            } else {
                try self.emitAssignToC(m.type_ref, m.dimensions, dst_expr, src_expr, "        ");
            }
        }
    }

    /// The fields of Rust struct `s` (its bases' first, as Rust flattens
    /// them), each cloned from `src_var`'s.
    fn emitBaseFieldClones(self: *FfiGen, s: *const ir.Struct, src_var: []const u8) anyerror!void {
        if (s.base) |parent| {
            if (parent == .struct_) try self.emitBaseFieldClones(parent.struct_, src_var);
        }
        for (s.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            try self.print("                {s}: {s}.{s}.clone(),\n", .{ fname, src_var, fname });
        }
    }

    fn emitFromCStructFields(self: *FfiGen, s: *const ir.Struct, src_expr: []const u8, dst_var: []const u8, pad: []const u8) anyerror!void {
        if (s.base) |parent| {
            if (parent == .struct_) {
                const sub = try std.fmt.allocPrint(self.alloc, "{s}._base", .{src_expr});
                defer self.alloc.free(sub);
                try self.emitFromCStructFields(parent.struct_, sub, dst_var, pad);
            }
        }
        var opt_bit: u32 = 0;
        for (s.members) |m| {
            const fname = try rust.escapeIdentPub(self.alloc, m.name);
            defer self.alloc.free(fname);
            const s_field = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ src_expr, fname });
            defer self.alloc.free(s_field);
            const d_field = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ dst_var, fname });
            defer self.alloc.free(d_field);
            if (m.annotations.is_external) {
                // An optional `dst` starts as None.
                try self.emitExternalFromC(m.type_ref, m.dimensions, d_field, s_field, m.annotations.is_optional, false, pad);
            } else if (m.annotations.is_optional) {
                try self.print("{s}if ({s}._present & (1u64 << {d})) != 0 {{\n", .{ pad, src_expr, opt_bit });
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                try self.emitAssignFromC(m.type_ref, m.dimensions, "_opt_v", s_field, inner_pad, true);
                try self.print("{s}{s} = Some(_opt_v);\n", .{ inner_pad, d_field });
                try self.print("{s}}} else {{\n", .{pad});
                try self.print("{s}    {s} = None;\n", .{ pad, d_field });
                try self.print("{s}}}\n", .{pad});
                opt_bit += 1;
            } else {
                try self.emitAssignFromC(m.type_ref, m.dimensions, d_field, s_field, pad, false);
            }
        }
    }

    fn emitAssignToC(
        self: *FfiGen,
        tr: ir.TypeRef,
        dims: []const u64,
        dst: []const u8,
        src: []const u8,
        pad: []const u8,
    ) anyerror!void {
        if (dims.len > 0) {
            const idx_var = try std.fmt.allocPrint(self.alloc, "_i{d}", .{self.nextId()});
            defer self.alloc.free(idx_var);
            const sub_dst = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ dst, idx_var });
            defer self.alloc.free(sub_dst);
            const sub_src = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ src, idx_var });
            defer self.alloc.free(sub_src);
            const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
            defer self.alloc.free(inner_pad);
            try self.print("{s}for {s} in 0..{d} {{\n", .{ pad, idx_var, dims[0] });
            try self.emitAssignToC(tr, dims[1..], sub_dst, sub_src, inner_pad);
            try self.print("{s}}}\n", .{pad});
            return;
        }
        const resolved = cdr_skip.resolveAlias(tr);
        const fp = self.ffi_prefix;
        switch (resolved) {
            .base => |b| {
                if (b == .char) {
                    try self.print("{s}{s} = {s} as ::core::ffi::c_char;\n", .{ pad, dst, src });
                } else if (b == .long_double) {
                    try self.print("{s}{s} = {s}CFloat128 {{ bytes: {s}.0 }};\n", .{ pad, dst, fp, src });
                } else {
                    try self.print("{s}{s} = {s};\n", .{ pad, dst, src });
                }
            },
            .string => |bound| {
                if (bound) |n| {
                    try self.print("{s}{s} = {s}copy_bounded_str_to_c::<{d}>(&{s});\n", .{ pad, dst, fp, n + 1, src });
                } else {
                    try self.print("{s}{s} = {s}string_to_c_checked(&{s})?;\n", .{ pad, dst, fp, src });
                }
            },
            .wstring => |bound| {
                if (bound) |n| {
                    try self.print("{s}{s} = {s}copy_bounded_wstr_to_c::<{d}>(&{s});\n", .{ pad, dst, fp, n + 1, src });
                } else {
                    try self.print("{s}{s} = {s}wstring_to_c_checked(&{s})?;\n", .{ pad, dst, fp, src });
                }
            },
            .sequence => |seq| {
                const elem_cty = try self.cTypeForTypeRef(seq.element.*, &.{});
                defer self.alloc.free(elem_cty);
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                try self.print("{s}{{\n", .{pad});
                try self.print("{s}let _n{d} = {s}.len();\n", .{ inner_pad, id, src });
                try self.print("{s}if _n{d} > (u32::MAX as usize) {{ return ::core::result::Result::Err(()); }}\n", .{ inner_pad, id });
                try self.print("{s}let _bytes{d} = _n{d}.checked_mul(::core::mem::size_of::<{s}>()).ok_or(())?;\n", .{ inner_pad, id, id, elem_cty });
                try self.print("{s}let _buf{d} = if _n{d} > 0 {{\n", .{ inner_pad, id, id });
                try self.print("{s}    let _p{d} = {s}c_alloc(_bytes{d}) as *mut {s};\n", .{ inner_pad, id, fp, id, elem_cty });
                try self.print("{s}    if _p{d}.is_null() {{ return ::core::result::Result::Err(()); }}\n", .{ inner_pad, id });
                try self.print("{s}    _p{d}\n", .{ inner_pad, id });
                try self.print("{s}}} else {{ ::core::ptr::null_mut() }};\n", .{inner_pad});
                try self.print("{s}{s} = {s}CSeq {{ _maximum: _n{d} as u32, _length: 0, _buffer: _buf{d}, _release: _n{d} > 0 }};\n", .{ inner_pad, dst, fp, id, id, id });
                try self.print("{s}for _si{d} in 0.._n{d} {{\n", .{ inner_pad, id, id });
                const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                defer self.alloc.free(body_pad);
                const sub_dst = try std.fmt.allocPrint(self.alloc, "(*_buf{d}.add(_si{d}))", .{ id, id });
                defer self.alloc.free(sub_dst);
                const sub_src = try std.fmt.allocPrint(self.alloc, "{s}[_si{d}]", .{ src, id });
                defer self.alloc.free(sub_src);
                try self.print("{s}::core::ptr::write(_buf{d}.add(_si{d}), ::core::mem::zeroed());\n", .{ body_pad, id, id });
                try self.print("{s}{s}._length = (_si{d} + 1) as u32;\n", .{ body_pad, dst, id });
                try self.emitAssignToC(seq.element.*, &.{}, sub_dst, sub_src, body_pad);
                try self.print("{s}}}\n", .{inner_pad});
                try self.print("{s}}}\n", .{pad});
            },
            .map => |m| {
                const elem_cty = try self.cTypeNoDims(resolved);
                defer self.alloc.free(elem_cty);
                // `CSeq<CMapEntry<K, V>>`: the entry type is its parameter.
                const entry_cty = elem_cty[std.mem.indexOfScalar(u8, elem_cty, '<').? + 1 .. elem_cty.len - 1];
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                try self.print("{s}{{\n", .{pad});
                try self.print("{s}let _n{d} = {s}.len();\n", .{ inner_pad, id, src });
                try self.print("{s}if _n{d} > (u32::MAX as usize) {{ return ::core::result::Result::Err(()); }}\n", .{ inner_pad, id });
                try self.print("{s}let _bytes{d} = _n{d}.checked_mul(::core::mem::size_of::<{s}>()).ok_or(())?;\n", .{ inner_pad, id, id, entry_cty });
                try self.print("{s}let _buf{d} = if _n{d} > 0 {{\n", .{ inner_pad, id, id });
                try self.print("{s}    let _p{d} = {s}c_alloc(_bytes{d}) as *mut {s};\n", .{ inner_pad, id, fp, id, entry_cty });
                try self.print("{s}    if _p{d}.is_null() {{ return ::core::result::Result::Err(()); }}\n", .{ inner_pad, id });
                try self.print("{s}    _p{d}\n", .{ inner_pad, id });
                try self.print("{s}}} else {{ ::core::ptr::null_mut() }};\n", .{inner_pad});
                try self.print("{s}{s} = {s}CSeq {{ _maximum: _n{d} as u32, _length: 0, _buffer: _buf{d}, _release: _n{d} > 0 }};\n", .{ inner_pad, dst, fp, id, id, id });
                try self.print("{s}for (_si{d}, (_k{d}, _v{d})) in {s}.iter().enumerate() {{\n", .{ inner_pad, id, id, id, src });
                const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                defer self.alloc.free(body_pad);
                const key_dst = try std.fmt.allocPrint(self.alloc, "(*_buf{d}.add(_si{d})).key", .{ id, id });
                defer self.alloc.free(key_dst);
                const value_dst = try std.fmt.allocPrint(self.alloc, "(*_buf{d}.add(_si{d})).value", .{ id, id });
                defer self.alloc.free(value_dst);
                const key_src = try std.fmt.allocPrint(self.alloc, "(*_k{d})", .{id});
                defer self.alloc.free(key_src);
                const value_src = try std.fmt.allocPrint(self.alloc, "(*_v{d})", .{id});
                defer self.alloc.free(value_src);
                try self.print("{s}::core::ptr::write(_buf{d}.add(_si{d}), ::core::mem::zeroed());\n", .{ body_pad, id, id });
                try self.print("{s}{s}._length = (_si{d} + 1) as u32;\n", .{ body_pad, dst, id });
                try self.emitAssignToC(m.key.*, &.{}, key_dst, key_src, body_pad);
                try self.emitAssignToC(m.value.*, &.{}, value_dst, value_src, body_pad);
                try self.print("{s}}}\n", .{inner_pad});
                try self.print("{s}}}\n", .{pad});
            },
            .named => |td| switch (td) {
                .typedef => |t| try self.emitAssignToC(t.type_ref, t.dimensions, dst, src, pad),
                .enum_ => try self.print("{s}{s} = {s}.as_raw();\n", .{ pad, dst, src }),
                .bitmask => try self.print("{s}{s} = {s}.bits();\n", .{ pad, dst, src }),
                .struct_ => |s| {
                    const cn = try cName(self.alloc, self.opts, s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = {s}to_c_{s}(&{s})?;\n", .{ pad, dst, fp, cn, src });
                },
                .union_ => |un| {
                    const cn = try cName(self.alloc, self.opts, un.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s} = {s}to_c_{s}(&{s})?;\n", .{ pad, dst, fp, cn, src });
                },
                .interface => |iface| if (!ir.isCallbackInterface(iface)) {
                    try self.print("{s}{s} = {s}.raw_handle();\n", .{ pad, dst, src });
                } else return error.UnsupportedRustCAbiType,
                .native => try self.print("{s}{s} = {s};\n", .{ pad, dst, src }),
                else => return error.UnsupportedRustCAbiType,
            },
            else => return error.UnsupportedRustCAbiType,
        }
    }

    fn emitAssignFromC(
        self: *FfiGen,
        tr: ir.TypeRef,
        dims: []const u64,
        dst: []const u8,
        src: []const u8,
        pad: []const u8,
        declare_let: bool,
    ) anyerror!void {
        const kw = if (declare_let) "let " else "";
        if (dims.len > 0) {
            const id = self.nextId();
            const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
            defer self.alloc.free(inner_pad);
            const sub_src = try std.fmt.allocPrint(self.alloc, "{s}[_ai{d}]", .{ src, id });
            defer self.alloc.free(sub_src);
            const rty = try self.rustTypeFromFfi(tr, dims);
            defer self.alloc.free(rty);
            try self.print("{s}{s}{s} = {{\n", .{ pad, kw, dst });
            try self.print("{s}let mut _av{d} = ::std::vec::Vec::with_capacity({d});\n", .{ inner_pad, id, dims[0] });
            try self.print("{s}for _ai{d} in 0..{d} {{\n", .{ inner_pad, id, dims[0] });
            const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
            defer self.alloc.free(body_pad);
            const ael_name = try std.fmt.allocPrint(self.alloc, "_ael{d}", .{id});
            defer self.alloc.free(ael_name);
            try self.emitAssignFromC(tr, dims[1..], ael_name, sub_src, body_pad, true);
            try self.print("{s}_av{d}.push({s});\n", .{ body_pad, id, ael_name });
            try self.print("{s}}}\n", .{inner_pad});
            try self.print("{s}let _arr{d}: {s} = _av{d}.try_into().unwrap();\n", .{ inner_pad, id, rty, id });
            try self.print("{s}_arr{d}\n", .{ inner_pad, id });
            try self.print("{s}}};\n", .{pad});
            return;
        }
        const resolved = cdr_skip.resolveAlias(tr);
        const fp = self.ffi_prefix;
        switch (resolved) {
            .base => |b| {
                if (b == .char) {
                    try self.print("{s}{s}{s} = {s} as u8;\n", .{ pad, kw, dst, src });
                } else if (b == .long_double) {
                    try self.print("{s}{s}{s} = ::zidl_cdr::Float128({s}.bytes);\n", .{ pad, kw, dst, src });
                } else {
                    try self.print("{s}{s}{s} = {s};\n", .{ pad, kw, dst, src });
                }
            },
            .string => |bound| {
                if (bound) |n| {
                    try self.print("{s}{s}{s} = {s}bounded_str_from_c::<{d}>(&{s});\n", .{ pad, kw, dst, fp, n + 1, src });
                } else {
                    try self.print("{s}{s}{s} = {s}c_to_string({s});\n", .{ pad, kw, dst, fp, src });
                }
            },
            .wstring => |bound| {
                if (bound) |n| {
                    try self.print("{s}{s}{s} = {s}bounded_wstr_from_c::<{d}>(&{s});\n", .{ pad, kw, dst, fp, n + 1, src });
                } else {
                    try self.print("{s}{s}{s} = {s}c_to_wstring({s});\n", .{ pad, kw, dst, fp, src });
                }
            },
            .sequence => |seq| {
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                defer self.alloc.free(body_pad);
                const sub_src = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_si{d}))", .{ src, id });
                defer self.alloc.free(sub_src);
                try self.print("{s}{s}{s} = {{\n", .{ pad, kw, dst });
                try self.print("{s}let mut _sv{d} = ::std::vec::Vec::new();\n", .{ inner_pad, id });
                try self.print("{s}if !{s}._buffer.is_null() && {s}._length > 0 {{\n", .{ inner_pad, src, src });
                try self.print("{s}_sv{d}.reserve({s}._length as usize);\n", .{ body_pad, id, src });
                try self.print("{s}for _si{d} in 0..({s}._length as usize) {{\n", .{ body_pad, id, src });
                const elem_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{body_pad});
                defer self.alloc.free(elem_pad);
                const sel_name = try std.fmt.allocPrint(self.alloc, "_sel{d}", .{id});
                defer self.alloc.free(sel_name);
                try self.emitAssignFromC(seq.element.*, &.{}, sel_name, sub_src, elem_pad, true);
                try self.print("{s}_sv{d}.push({s});\n", .{ elem_pad, id, sel_name });
                try self.print("{s}}}\n", .{body_pad});
                try self.print("{s}}}\n", .{inner_pad});
                try self.print("{s}_sv{d}\n", .{ inner_pad, id });
                try self.print("{s}}};\n", .{pad});
            },
            .map => |m| {
                // A key C repeats keeps its first value.
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                defer self.alloc.free(body_pad);
                const elem_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{body_pad});
                defer self.alloc.free(elem_pad);
                const key_src = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_si{d})).key", .{ src, id });
                defer self.alloc.free(key_src);
                const value_src = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_si{d})).value", .{ src, id });
                defer self.alloc.free(value_src);
                const key_name = try std.fmt.allocPrint(self.alloc, "_mk{d}", .{id});
                defer self.alloc.free(key_name);
                const value_name = try std.fmt.allocPrint(self.alloc, "_mv{d}", .{id});
                defer self.alloc.free(value_name);
                try self.print("{s}{s}{s} = {{\n", .{ pad, kw, dst });
                try self.print("{s}let mut _sm{d} = ::std::collections::BTreeMap::new();\n", .{ inner_pad, id });
                try self.print("{s}if !{s}._buffer.is_null() && {s}._length > 0 {{\n", .{ inner_pad, src, src });
                try self.print("{s}for _si{d} in 0..({s}._length as usize) {{\n", .{ body_pad, id, src });
                try self.emitAssignFromC(m.key.*, &.{}, key_name, key_src, elem_pad, true);
                try self.emitAssignFromC(m.value.*, &.{}, value_name, value_src, elem_pad, true);
                try self.print("{s}_sm{d}.entry({s}).or_insert({s});\n", .{ elem_pad, id, key_name, value_name });
                try self.print("{s}}}\n", .{body_pad});
                try self.print("{s}}}\n", .{inner_pad});
                try self.print("{s}_sm{d}\n", .{ inner_pad, id });
                try self.print("{s}}};\n", .{pad});
            },
            .named => |td| switch (td) {
                .typedef => |t| try self.emitAssignFromC(t.type_ref, t.dimensions, dst, src, pad, declare_let),
                .enum_ => |e| {
                    const eq = try self.rustPathFromFfi(e.qualified_name);
                    defer self.alloc.free(eq);
                    try self.print("{s}{s}{s} = {s}::from_raw({s});\n", .{ pad, kw, dst, eq, src });
                },
                .bitmask => |bm| {
                    const bq = try self.rustPathFromFfi(bm.qualified_name);
                    defer self.alloc.free(bq);
                    try self.print("{s}{s}{s} = {s}::from_bits({s});\n", .{ pad, kw, dst, bq, src });
                },
                .struct_ => |s| {
                    const cn = try cName(self.alloc, self.opts, s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s}{s} = {s}from_c_{s}(&{s});\n", .{ pad, kw, dst, fp, cn, src });
                },
                .union_ => |un| {
                    const cn = try cName(self.alloc, self.opts, un.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s}{s} = {s}from_c_{s}(&{s});\n", .{ pad, kw, dst, fp, cn, src });
                },
                .interface => |iface| if (!ir.isCallbackInterface(iface)) {
                    const iq = try self.rustPathFromFfi(iface.qualified_name);
                    defer self.alloc.free(iq);
                    try self.print("{s}{s}{s} = {s}::from_raw_handle({s}).unwrap_or_else({s}::nil);\n", .{ pad, kw, dst, iq, src, iq });
                } else return error.UnsupportedRustCAbiType,
                .native => try self.print("{s}{s}{s} = {s};\n", .{ pad, kw, dst, src }),
                else => return error.UnsupportedRustCAbiType,
            },
            else => return error.UnsupportedRustCAbiType,
        }
    }

    fn emitFreeCValue(
        self: *FfiGen,
        tr: ir.TypeRef,
        dims: []const u64,
        expr: []const u8,
        pad: []const u8,
    ) anyerror!void {
        if (!cValueNeedsFree(tr)) return;
        if (dims.len > 0) {
            const id = self.nextId();
            const sub = try std.fmt.allocPrint(self.alloc, "{s}[_fi{d}]", .{ expr, id });
            defer self.alloc.free(sub);
            const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
            defer self.alloc.free(inner_pad);
            try self.print("{s}for _fi{d} in 0..{d} {{\n", .{ pad, id, dims[0] });
            try self.emitFreeCValue(tr, dims[1..], sub, inner_pad);
            try self.print("{s}}}\n", .{pad});
            return;
        }
        const resolved = cdr_skip.resolveAlias(tr);
        const fp = self.ffi_prefix;
        switch (resolved) {
            .string => |bound| if (bound == null) {
                try self.print("{s}{s}c_free_str({s});\n", .{ pad, fp, expr });
                try self.print("{s}{s} = ::core::ptr::null_mut();\n", .{ pad, expr });
            },
            .wstring => |bound| if (bound == null) {
                try self.print("{s}{s}c_free_wstr({s});\n", .{ pad, fp, expr });
                try self.print("{s}{s} = ::core::ptr::null_mut();\n", .{ pad, expr });
            },
            .sequence => |seq| {
                const elem_cty = try self.cTypeForTypeRef(seq.element.*, &.{});
                defer self.alloc.free(elem_cty);
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                try self.print("{s}if !{s}._buffer.is_null() && {s}._release {{\n", .{ pad, expr, expr });
                if (cValueNeedsFree(seq.element.*)) {
                    const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                    defer self.alloc.free(body_pad);
                    const sub = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_fsi{d}))", .{ expr, id });
                    defer self.alloc.free(sub);
                    try self.print("{s}for _fsi{d} in 0..({s}._length as usize) {{\n", .{ inner_pad, id, expr });
                    try self.emitFreeCValue(seq.element.*, &.{}, sub, body_pad);
                    try self.print("{s}}}\n", .{inner_pad});
                }
                try self.print("{s}let _cap{d} = ({s}._maximum as usize).max({s}._length as usize);\n", .{ inner_pad, id, expr, expr });
                try self.print("{s}{s}c_free({s}._buffer as *mut ::core::ffi::c_void, _cap{d} * ::core::mem::size_of::<{s}>());\n", .{ inner_pad, fp, expr, id, elem_cty });
                try self.print("{s}{s}._buffer = ::core::ptr::null_mut();\n", .{ inner_pad, expr });
                try self.print("{s}{s}._length = 0;\n", .{ inner_pad, expr });
                try self.print("{s}{s}._maximum = 0;\n", .{ inner_pad, expr });
                try self.print("{s}{s}._release = false;\n", .{ inner_pad, expr });
                try self.print("{s}}}\n", .{pad});
            },
            .map => |m| {
                const elem_cty = try self.cTypeNoDims(resolved);
                defer self.alloc.free(elem_cty);
                const entry_cty = elem_cty[std.mem.indexOfScalar(u8, elem_cty, '<').? + 1 .. elem_cty.len - 1];
                const id = self.nextId();
                const inner_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{pad});
                defer self.alloc.free(inner_pad);
                const body_pad = try std.fmt.allocPrint(self.alloc, "{s}    ", .{inner_pad});
                defer self.alloc.free(body_pad);
                const key = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_fsi{d})).key", .{ expr, id });
                defer self.alloc.free(key);
                const value = try std.fmt.allocPrint(self.alloc, "(*{s}._buffer.add(_fsi{d})).value", .{ expr, id });
                defer self.alloc.free(value);
                try self.print("{s}if !{s}._buffer.is_null() && {s}._release {{\n", .{ pad, expr, expr });
                if (cValueNeedsFree(m.key.*) or cValueNeedsFree(m.value.*)) {
                    try self.print("{s}for _fsi{d} in 0..({s}._length as usize) {{\n", .{ inner_pad, id, expr });
                    try self.emitFreeCValue(m.key.*, &.{}, key, body_pad);
                    try self.emitFreeCValue(m.value.*, &.{}, value, body_pad);
                    try self.print("{s}}}\n", .{inner_pad});
                }
                try self.print("{s}let _cap{d} = ({s}._maximum as usize).max({s}._length as usize);\n", .{ inner_pad, id, expr, expr });
                try self.print("{s}{s}c_free({s}._buffer as *mut ::core::ffi::c_void, _cap{d} * ::core::mem::size_of::<{s}>());\n", .{ inner_pad, fp, expr, id, entry_cty });
                try self.print("{s}{s}._buffer = ::core::ptr::null_mut();\n", .{ inner_pad, expr });
                try self.print("{s}{s}._length = 0;\n", .{ inner_pad, expr });
                try self.print("{s}{s}._maximum = 0;\n", .{ inner_pad, expr });
                try self.print("{s}{s}._release = false;\n", .{ inner_pad, expr });
                try self.print("{s}}}\n", .{pad});
            },
            .named => |td| switch (td) {
                .typedef => |t| try self.emitFreeCValue(t.type_ref, t.dimensions, expr, pad),
                .struct_ => |s| {
                    const cn = try cName(self.alloc, self.opts, s.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s}free_c_{s}(&mut {s});\n", .{ pad, fp, cn, expr });
                },
                .union_ => |un| {
                    const cn = try cName(self.alloc, self.opts, un.qualified_name);
                    defer self.alloc.free(cn);
                    try self.print("{s}{s}free_c_{s}(&mut {s});\n", .{ pad, fp, cn, expr });
                },
                else => {},
            },
            else => {},
        }
    }

    fn cValueNeedsFree(tr: ir.TypeRef) bool {
        return switch (cdr_skip.resolveAlias(tr)) {
            .string => |b| b == null,
            .wstring => |b| b == null,
            .sequence, .map => true,
            .named => |td| switch (td) {
                .typedef => |t| cValueNeedsFree(t.type_ref),
                .struct_ => |s| blk: {
                    if (s.base) |b| if (b == .struct_ and cValueNeedsFree(.{ .named = b })) break :blk true;
                    for (s.members) |m| if (m.annotations.is_external or cValueNeedsFree(m.type_ref)) break :blk true;
                    break :blk false;
                },
                .union_ => |u| for (u.cases) |cas| {
                    if (cas.annotations.is_external or cValueNeedsFree(cas.type_ref)) break true;
                } else false,
                else => false,
            },
            else => false,
        };
    }

    fn rustTypeFromFfi(self: *const FfiGen, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        var w = Writer{
            .alloc = self.alloc,
            .out = self.out,
            .opts = self.opts,
            .mod_depth = self.mod_depth,
            .depth = 0,
        };
        return w.rustType(tr, dims);
    }

    fn emitCCallback(self: *FfiGen, cb: *const ir.Interface) !void {
        const cn = try cName(self.alloc, self.opts, cb.qualified_name);
        defer self.alloc.free(cn);
        const trait_path = try self.rustPathFromFfi(cb.qualified_name);
        defer self.alloc.free(trait_path);

        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        try collectCallbackOps(self.alloc, cb, &ops);

        try self.write("\n    #[repr(C)]\n    #[derive(Copy, Clone)]\n");
        try self.print("    pub struct C_{s} {{\n", .{cn});
        try self.write("        pub listener_data: *mut c_void,\n");
        for (ops.items) |op| {
            const fname = try rust.escapeIdentPub(self.alloc, op.name);
            defer self.alloc.free(fname);
            try self.print("        pub {s}: Option<unsafe extern \"C\" fn(", .{fname});
            for (op.params, 0..) |p, idx| {
                if (idx > 0) try self.write(", ");
                const pt = try self.cParamType(p);
                defer self.alloc.free(pt);
                try self.write(pt);
            }
            if (op.params.len > 0) try self.write(", ");
            try self.write("*mut c_void)>,\n");
        }
        try self.write("        pub release_listener_data: Option<unsafe extern \"C\" fn(*mut c_void)>,\n");
        try self.write("        pub listener_identity: *mut c_void,\n");
        try self.write("        pub retain_listener_data: Option<unsafe extern \"C\" fn(*mut c_void)>,\n");
        try self.write("    }\n");

        // Release and retain hooks for per-registration refcounted ListenerReg<dyn Trait>.
        // Dropping the listener is wrapped in catch_unwind so a panicking Drop cannot
        // unwind across `extern "C"` and abort the process.
        try self.print(
            \\
            \\    unsafe extern "C" fn release_{s}(data: *mut c_void) {{
            \\        if !data.is_null() {{
            \\            let reg = data as *mut ListenerReg<dyn {s}>;
            \\            if (*reg).refcount.fetch_sub(1, Ordering::AcqRel) == 1 {{
            \\                let _res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(move || {{
            \\                    drop(::std::boxed::Box::from_raw(reg));
            \\                }}));
            \\                if _res.is_err() {{
            \\                    report_listener_failure(1);
            \\                }}
            \\            }}
            \\        }}
            \\    }}
            \\
            \\    unsafe extern "C" fn retain_{s}(data: *mut c_void) {{
            \\        if !data.is_null() {{
            \\            let reg = data as *const ListenerReg<dyn {s}>;
            \\            (*reg).refcount.fetch_add(1, Ordering::Relaxed);
            \\        }}
            \\    }}
            \\
        , .{ cn, trait_path, cn, trait_path });

        // Trampolines
        for (ops.items) |op| {
            const op_name = try rust.escapeIdentPub(self.alloc, op.name);
            defer self.alloc.free(op_name);
            try self.print("\n    unsafe extern \"C\" fn trampoline_{s}_{s}(", .{ cn, op.name });
            for (op.params, 0..) |p, idx| {
                if (idx > 0) try self.write(", ");
                const pt = try self.cParamType(p);
                defer self.alloc.free(pt);
                try self.print("_p{d}: {s}", .{ idx, pt });
            }
            if (op.params.len > 0) try self.write(", ");
            try self.write("_data: *mut c_void) {\n");
            try self.write("        if _data.is_null() { return; }\n");
            try self.print("        let _listener = Arc::clone(&(*(_data as *const ListenerReg<dyn {s}>)).listener);\n", .{trait_path});
            try self.write("        let _res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(move || {\n");
            for (op.params, 0..) |p, idx| {
                const resolved = cdr_skip.resolveAlias(p.type_ref);
                switch (resolved) {
                    .string => try self.print("            let _a{d} = c_to_string(_p{d});\n", .{ idx, idx }),
                    .wstring => try self.print("            let _a{d} = c_to_wstring(_p{d});\n", .{ idx, idx }),
                    .base => |b| {
                        if (b == .char) {
                            try self.print("            let _a{d} = _p{d} as u8;\n", .{ idx, idx });
                        } else {
                            try self.print("            let _a{d} = _p{d};\n", .{ idx, idx });
                        }
                    },
                    .sequence, .map => {
                        const rty = try self.rustTypeFromFfi(p.type_ref, &.{});
                        defer self.alloc.free(rty);
                        const src_expr = try std.fmt.allocPrint(self.alloc, "(*_p{d})", .{idx});
                        defer self.alloc.free(src_expr);
                        // Empty for either collection: a Vec or a BTreeMap.
                        try self.print("            let _a{d}: {s} = if _p{d}.is_null() {{ ::core::default::Default::default() }} else {{\n", .{ idx, rty, idx });
                        try self.emitAssignFromC(p.type_ref, &.{}, "_tmp", src_expr, "                ", true);
                        try self.write("                _tmp\n            };\n");
                    },
                    .named => |td| switch (td) {
                        .enum_ => |e| {
                            const eq = try self.rustPathFromFfi(e.qualified_name);
                            defer self.alloc.free(eq);
                            try self.print("            let _a{d} = {s}::from_raw(_p{d});\n", .{ idx, eq, idx });
                        },
                        .bitmask => |bm| {
                            const bq = try self.rustPathFromFfi(bm.qualified_name);
                            defer self.alloc.free(bq);
                            try self.print("            let _a{d} = {s}::from_bits(_p{d});\n", .{ idx, bq, idx });
                        },
                        .struct_, .union_ => {
                            const qname = ir.typeDeclQualifiedName(td);
                            const scn = try cName(self.alloc, self.opts, qname);
                            defer self.alloc.free(scn);
                            const sq = try self.rustPathFromFfi(qname);
                            defer self.alloc.free(sq);
                            try self.print("            let _a{d} = if _p{d}.is_null() {{ {s}::default() }} else {{ from_c_{s}(&*_p{d}) }};\n", .{ idx, idx, sq, scn, idx });
                        },
                        .interface => |iface| if (!ir.isCallbackInterface(iface)) {
                            const iq = try self.rustPathFromFfi(iface.qualified_name);
                            defer self.alloc.free(iq);
                            try self.print("            let _a{d} = {s}::from_raw_handle(_p{d});\n", .{ idx, iq, idx });
                        },
                        .typedef => |t| {
                            const rty = try self.rustTypeFromFfi(t.type_ref, t.dimensions);
                            defer self.alloc.free(rty);
                            const src_expr = try std.fmt.allocPrint(self.alloc, "(*_p{d})", .{idx});
                            defer self.alloc.free(src_expr);
                            try self.print("            let _a{d}: {s} = if _p{d}.is_null() {{ ::core::default::Default::default() }} else {{\n", .{ idx, rty, idx });
                            try self.emitAssignFromC(t.type_ref, t.dimensions, "_tmp", src_expr, "                ", true);
                            try self.write("                _tmp\n            };\n");
                        },
                        else => {},
                    },
                    else => {},
                }
            }
            try self.print("            _listener.{s}(", .{op_name});
            for (op.params, 0..) |_, idx| {
                if (idx > 0) try self.write(", ");
                try self.print("_a{d}", .{idx});
            }
            try self.write(");\n");
            try self.write("        }));\n");
            try self.write("        if _res.is_err() {\n");
            try self.write("            report_listener_failure(1);\n");
            try self.write("        }\n");
            try self.write("    }\n");
        }

        // Builder function returning (C_<cn>, raw_reg_ptr)
        try self.print(
            \\
            \\    pub fn build_c_{s}(listener: Arc<dyn {s}>) -> (C_{s}, *mut c_void) {{
            \\        let identity = Arc::as_ptr(&listener) as *const () as *mut c_void;
            \\        let reg = ::std::boxed::Box::into_raw(::std::boxed::Box::new(ListenerReg {{
            \\            refcount: AtomicUsize::new(1),
            \\            listener,
            \\        }})) as *mut c_void;
            \\        let c_val = C_{s} {{
            \\            listener_data: reg,
            \\
        , .{ cn, trait_path, cn, cn });
        for (ops.items) |op| {
            const op_name = try rust.escapeIdentPub(self.alloc, op.name);
            defer self.alloc.free(op_name);
            try self.print("            {s}: Some(trampoline_{s}_{s}),\n", .{ op_name, cn, op.name });
        }
        try self.print(
            \\            release_listener_data: Some(release_{s}),
            \\            listener_identity: identity,
            \\            retain_listener_data: Some(retain_{s}),
            \\        }};
            \\        (c_val, reg)
            \\    }}
            \\
            \\    pub unsafe fn drop_failed_{s}(reg: *mut c_void) {{
            \\        release_{s}(reg);
            \\    }}
            \\
            \\    pub unsafe fn recover_c_{s}(c_val: C_{s}) -> Option<Arc<dyn {s}>> {{
            \\        if c_val.listener_data.is_null() {{ return None; }}
            \\        let expected: usize = (release_{s} as unsafe extern "C" fn(*mut c_void)) as usize;
            \\        let actual: usize = c_val.release_listener_data.map(|f| f as usize).unwrap_or(0);
            \\        let res = if actual == expected {{
            \\            let reg = c_val.listener_data as *const ListenerReg<dyn {s}>;
            \\            Some(Arc::clone(&(*reg).listener))
            \\        }} else {{
            \\            None
            \\        }};
            \\        if c_val.retain_listener_data.is_some() {{
            \\            if let Some(rel) = c_val.release_listener_data {{
            \\                rel(c_val.listener_data);
            \\            }}
            \\        }}
            \\        res
            \\    }}
            \\
        , .{ cn, cn, cn, cn, cn, cn, trait_path, cn, trait_path });
    }

    fn declareExternOnce(self: *FfiGen, sym: []const u8, sig: []const u8) !void {
        if (self.seen_externs.get(sym) != null) return;
        const owned = try self.alloc.dupe(u8, sym);
        try self.seen_externs.put(self.alloc, owned, {});
        try self.write(sig);
    }

    fn emitInterfaceExterns(self: *FfiGen, iface: *const ir.Interface) !void {
        const cn = try cName(self.alloc, self.opts, iface.qualified_name);
        defer self.alloc.free(cn);

        // Upcast externs for direct + transitive base steps
        var upcasts = std.ArrayListUnmanaged(UpcastPath).empty;
        defer {
            for (upcasts.items) |u| self.alloc.free(u.steps);
            upcasts.deinit(self.alloc);
        }
        var seen_bases = std.StringHashMapUnmanaged(void).empty;
        defer seen_bases.deinit(self.alloc);
        try collectUpcastPaths(self.alloc, iface, &.{}, &upcasts, &seen_bases);
        for (upcasts.items) |up| {
            for (up.steps) |step| {
                const from_cn = try cName(self.alloc, self.opts, step.from.qualified_name);
                defer self.alloc.free(from_cn);
                const to_cn = try cName(self.alloc, self.opts, step.to.qualified_name);
                defer self.alloc.free(to_cn);
                const sym = try std.fmt.allocPrint(self.alloc, "{s}_as_{s}", .{ from_cn, to_cn });
                defer self.alloc.free(sym);
                const sig = try std.fmt.allocPrint(self.alloc, "        pub fn {s}(self_: *mut c_void) -> *mut c_void;\n", .{sym});
                defer self.alloc.free(sig);
                try self.declareExternOnce(sym, sig);
            }
        }

        // Constructors & statics
        for (iface.constructors) |op| try self.emitOpExtern(cn, op, false);
        for (iface.statics) |op| try self.emitOpExtern(cn, op, false);

        // All instance ops (declared under their defining interface's C prefix)
        var all_ops = std.ArrayListUnmanaged(OwnedOp).empty;
        defer all_ops.deinit(self.alloc);
        var seen_ops = std.StringHashMapUnmanaged(void).empty;
        defer seen_ops.deinit(self.alloc);
        try collectAllEntityOps(self.alloc, iface, &all_ops, &seen_ops);
        for (all_ops.items) |entry| {
            const owner_cn = try cName(self.alloc, self.opts, entry.owner.qualified_name);
            defer self.alloc.free(owner_cn);
            try self.emitOpExtern(owner_cn, entry.op, true);
        }

        // Attributes (declared under their defining interface's C prefix)
        var all_attrs = std.ArrayListUnmanaged(OwnedAttr).empty;
        defer all_attrs.deinit(self.alloc);
        var seen_attrs = std.StringHashMapUnmanaged(void).empty;
        defer seen_attrs.deinit(self.alloc);
        try collectAllEntityAttrs(self.alloc, iface, &all_attrs, &seen_attrs);
        for (all_attrs.items) |entry| {
            const attr = entry.attr;
            const owner_cn = try cName(self.alloc, self.opts, entry.owner.qualified_name);
            defer self.alloc.free(owner_cn);
            const get_sym = try std.fmt.allocPrint(self.alloc, "{s}_get_{s}", .{ owner_cn, attr.name });
            defer self.alloc.free(get_sym);
            const rty = try self.cReturnType(attr.type_ref);
            defer self.alloc.free(rty);
            const get_sig = try std.fmt.allocPrint(self.alloc, "        pub fn {s}(self_: *mut c_void) -> {s};\n", .{ get_sym, rty });
            defer self.alloc.free(get_sig);
            try self.declareExternOnce(get_sym, get_sig);

            if (!attr.readonly) {
                const set_sym = try std.fmt.allocPrint(self.alloc, "{s}_set_{s}", .{ owner_cn, attr.name });
                defer self.alloc.free(set_sym);
                const pty = try self.cParamType(.{
                    .name = "val",
                    .span = attr.span,
                    .mode = .in_,
                    .type_ref = attr.type_ref,
                    .raw = &.{},
                });
                defer self.alloc.free(pty);
                const set_sig = try std.fmt.allocPrint(self.alloc, "        pub fn {s}(self_: *mut c_void, val: {s});\n", .{ set_sym, pty });
                defer self.alloc.free(set_sig);
                try self.declareExternOnce(set_sym, set_sig);
            }
        }
    }

    fn emitOpExtern(self: *FfiGen, cn: []const u8, op: ir.Operation, has_self: bool) !void {
        const sym = try std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ cn, op.name });
        defer self.alloc.free(sym);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, "        pub fn ");
        try buf.appendSlice(self.alloc, sym);
        try buf.append(self.alloc, '(');
        var argc: usize = 0;
        if (has_self) {
            try buf.appendSlice(self.alloc, "self_: *mut c_void");
            argc += 1;
        }
        for (op.params, 0..) |p, idx| {
            if (argc > 0) try buf.appendSlice(self.alloc, ", ");
            const pty = try self.cParamType(p);
            defer self.alloc.free(pty);
            const arg = try std.fmt.allocPrint(self.alloc, "_p{d}: {s}", .{ idx, pty });
            defer self.alloc.free(arg);
            try buf.appendSlice(self.alloc, arg);
            argc += 1;
        }
        try buf.append(self.alloc, ')');
        if (op.return_type) |rt| {
            const rty = try self.cReturnType(rt);
            defer self.alloc.free(rty);
            try buf.appendSlice(self.alloc, " -> ");
            try buf.appendSlice(self.alloc, rty);
        }
        try buf.appendSlice(self.alloc, ";\n");
        try self.declareExternOnce(sym, buf.items);
    }
};

// ── Method-body emitter used by emitEntityStruct ──────────────────────────────

const Writer = struct {
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opts: *const interface.Options,
    mod_depth: usize,
    depth: usize,

    noinline fn emitEntityHeaderAndHandle(self: *Writer, name: []const u8, cn: []const u8, ffi: []const u8) !void {
        // Handle trait for ergonomic subtype passing (`&gear` accepted where `&impl PartHandle` expected).
        // Marked `unsafe` because returning an invalid non-null pointer causes UB in the C provider.
        try self.write("\n");
        try self.writeI("/// # Safety\n");
        try self.writeI("/// Implementors must only return null or a live native handle pointer of this interface type.\n");
        try self.printI("pub unsafe trait {s}Handle {{\n", .{name});
        self.depth += 1;
        try self.printI("fn as_{s}_raw(&self) -> *mut ::core::ffi::c_void;\n", .{cn});
        try self.writeI("#[doc(hidden)]\n");
        try self.printI("fn enter_{s}_call(&self) -> ::core::option::Option<(*mut ::core::ffi::c_void, ::std::boxed::Box<dyn ::core::any::Any>)> {{\n", .{cn});
        self.depth += 1;
        try self.printI("let _p = self.as_{s}_raw();\n", .{cn});
        try self.writeI("if _p.is_null() { ::core::option::Option::None } else { ::core::option::Option::Some((_p, ::std::boxed::Box::new(()))) }\n");
        self.depth -= 1;
        try self.writeI("}\n");
        self.depth -= 1;
        try self.writeI("}\n\n");

        // Wrapper struct
        try self.writeI("#[derive(Clone, Debug)]\n");
        try self.printI("pub struct {s} {{\n", .{name});
        self.depth += 1;
        try self.printI("handle: {s}::EntityHandle,\n", .{ffi});
        self.depth -= 1;
        try self.writeI("}\n\n");

        // PartialEq / Eq by live native pointer identity
        try self.printI("impl ::core::cmp::PartialEq for {s} {{\n", .{name});
        self.depth += 1;
        try self.writeI("fn eq(&self, other: &Self) -> bool {\n");
        self.depth += 1;
        try self.writeI("!self.is_retired() && !other.is_retired() && self.raw_handle() == other.raw_handle()\n");
        self.depth -= 1;
        try self.writeI("}\n");
        self.depth -= 1;
        try self.writeI("}\n");
        try self.printI("impl ::core::cmp::Eq for {s} {{}}\n\n", .{name});

        // Own handle trait impl
        try self.printI("unsafe impl {s}Handle for {s} {{\n", .{ name, name });
        self.depth += 1;
        try self.printI("fn as_{s}_raw(&self) -> *mut ::core::ffi::c_void {{ self.raw_handle() }}\n", .{cn});
        try self.printI("fn enter_{s}_call(&self) -> ::core::option::Option<(*mut ::core::ffi::c_void, ::std::boxed::Box<dyn ::core::any::Any>)> {{\n", .{cn});
        self.depth += 1;
        try self.writeI("self.handle.enter_call_owned().map(|_g| (_g.raw(), ::std::boxed::Box::new(_g) as ::std::boxed::Box<dyn ::core::any::Any>))\n");
        self.depth -= 1;
        try self.writeI("}\n");
        self.depth -= 1;
        try self.writeI("}\n");
    }

    noinline fn emitEntityUpcastImpls(self: *Writer, name: []const u8, ffi: []const u8, upcasts: []const UpcastPath) !void {
        for (upcasts) |up| {
            const base_rust = try self.qualifiedRustPath(up.target.qualified_name);
            defer self.alloc.free(base_rust);
            const base_cn = try cName(self.alloc, self.opts, up.target.qualified_name);
            defer self.alloc.free(base_cn);

            try self.printI("unsafe impl {s}Handle for {s} {{\n", .{ base_rust, name });
            self.depth += 1;
            try self.printI("fn as_{s}_raw(&self) -> *mut ::core::ffi::c_void {{\n", .{base_cn});
            self.depth += 1;
            try self.writeI("let ::core::option::Option::Some(_guard) = self.handle.enter_call() else { return ::core::ptr::null_mut(); };\n");
            try self.writeI("let mut _h = _guard.raw();\n");
            for (up.steps) |step| {
                const from_cn = try cName(self.alloc, self.opts, step.from.qualified_name);
                defer self.alloc.free(from_cn);
                const to_cn = try cName(self.alloc, self.opts, step.to.qualified_name);
                defer self.alloc.free(to_cn);
                try self.printI("_h = unsafe {{ {s}::{s}_as_{s}(_h) }};\n", .{ ffi, from_cn, to_cn });
                try self.writeI("if _h.is_null() { return ::core::ptr::null_mut(); }\n");
            }
            try self.writeI("_h\n");
            self.depth -= 1;
            try self.writeI("}\n");
            try self.printI("fn enter_{s}_call(&self) -> ::core::option::Option<(*mut ::core::ffi::c_void, ::std::boxed::Box<dyn ::core::any::Any>)> {{\n", .{base_cn});
            self.depth += 1;
            try self.writeI("let _guard = self.handle.enter_call_owned()?;\n");
            try self.writeI("let mut _h = _guard.raw();\n");
            for (up.steps) |step| {
                const from_cn = try cName(self.alloc, self.opts, step.from.qualified_name);
                defer self.alloc.free(from_cn);
                const to_cn = try cName(self.alloc, self.opts, step.to.qualified_name);
                defer self.alloc.free(to_cn);
                try self.printI("_h = unsafe {{ {s}::{s}_as_{s}(_h) }};\n", .{ ffi, from_cn, to_cn });
                try self.writeI("if _h.is_null() { return ::core::option::Option::None; }\n");
            }
            try self.writeI("::core::option::Option::Some((_h, ::std::boxed::Box::new(_guard)))\n");
            self.depth -= 1;
            try self.writeI("}\n");
            self.depth -= 1;
            try self.writeI("}\n");
        }
    }

    noinline fn emitEntityMainImpl(self: *Writer, iface: *const ir.Interface, name: []const u8, ffi: []const u8, upcasts: []const UpcastPath) !void {
        try self.write("\n");
        try self.printI("impl {s} {{\n", .{name});
        self.depth += 1;

        try self.printI("pub fn nil() -> Self {{ Self {{ handle: {s}::EntityHandle::nil() }} }}\n", .{ffi});
        try self.writeI("pub fn is_nil(&self) -> bool { self.raw_handle().is_null() }\n");
        try self.writeI("pub fn is_retired(&self) -> bool { self.handle.is_retired() }\n");
        try self.writeI("pub fn raw_handle(&self) -> *mut ::core::ffi::c_void { self.handle.raw() }\n");
        try self.writeI("pub fn retire(&self) { self.handle.retire(); }\n");
        try self.writeI("/// # Safety\n");
        try self.writeI("/// `raw` must be null or a valid, live native handle pointer for this interface.\n");
        try self.printI("pub unsafe fn from_raw_handle(raw: *mut ::core::ffi::c_void) -> ::core::option::Option<Self> {{\n", .{});
        self.depth += 1;
        try self.printI("{s}::box_handle(raw).map(|handle| Self {{ handle }})\n", .{ffi});
        self.depth -= 1;
        try self.writeI("}\n");

        for (upcasts) |up| {
            const base_rust = try self.qualifiedRustPath(up.target.qualified_name);
            defer self.alloc.free(base_rust);
            const base_cn = try cName(self.alloc, self.opts, up.target.qualified_name);
            defer self.alloc.free(base_cn);
            try self.printI("pub fn as_{s}(&self) -> ::core::option::Option<{s}> {{\n", .{ up.target.name, base_rust });
            self.depth += 1;
            try self.printI("let _raw = <Self as {s}Handle>::as_{s}_raw(self);\n", .{ base_rust, base_cn });
            try self.printI("unsafe {{ {s}::from_raw_handle(_raw) }}\n", .{base_rust});
            self.depth -= 1;
            try self.writeI("}\n");
        }

        for (iface.constructors) |*op| {
            try self.emitEntityMethod(iface, iface, op, true, true);
        }
        for (iface.statics) |*op| {
            try self.emitEntityMethod(iface, iface, op, true, false);
        }

        var all_ops = std.ArrayListUnmanaged(OwnedOp).empty;
        defer all_ops.deinit(self.alloc);
        var seen_ops = std.StringHashMapUnmanaged(void).empty;
        defer seen_ops.deinit(self.alloc);
        try collectAllEntityOps(self.alloc, iface, &all_ops, &seen_ops);
        for (all_ops.items) |*entry| {
            try self.emitEntityMethod(iface, entry.owner, &entry.op, false, false);
        }

        var all_attrs = std.ArrayListUnmanaged(OwnedAttr).empty;
        defer all_attrs.deinit(self.alloc);
        var seen_attrs = std.StringHashMapUnmanaged(void).empty;
        defer seen_attrs.deinit(self.alloc);
        try collectAllEntityAttrs(self.alloc, iface, &all_attrs, &seen_attrs);
        for (all_attrs.items) |entry| {
            try self.emitEntityAttr(iface, entry.owner, entry.attr);
        }

        self.depth -= 1;
        try self.writeI("}\n");
    }

    fn write(self: *Writer, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn ind(self: *Writer) !void {
        for (0..self.depth) |_| try self.out.appendSlice(self.alloc, "    ");
    }

    fn writeI(self: *Writer, s: []const u8) !void {
        try self.ind();
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *Writer, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn printI(self: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try self.ind();
        try self.print(fmt, args);
    }

    fn ffiPrefix(self: *const Writer) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.alloc);
        for (0..self.mod_depth) |_| try buf.appendSlice(self.alloc, "super::");
        try buf.appendSlice(self.alloc, "__zidl_ffi");
        return buf.toOwnedSlice(self.alloc);
    }

    fn findImportOverride(self: *const Writer, root_mod: []const u8) ?[]const u8 {
        for (self.opts.rust_import_modules) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            if (std.mem.eql(u8, entry[0..eq], root_mod)) return entry[eq + 1 ..];
        }
        return null;
    }

    fn qualifiedRustPath(self: *const Writer, qualified_name: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.alloc);
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.alloc);
        var it = std.mem.splitSequence(u8, qualified_name, "::");
        while (it.next()) |seg| {
            if (seg.len > 0) try parts.append(self.alloc, seg);
        }
        if (parts.items.len == 0) return out.toOwnedSlice(self.alloc);

        const override = if (parts.items.len > 1) self.findImportOverride(parts.items[0]) else null;
        if (override) |ov| {
            if (ov.len > 0) {
                try out.appendSlice(self.alloc, ov);
                try out.appendSlice(self.alloc, "::");
            }
            for (parts.items[1..], 0..) |seg, idx| {
                if (idx > 0) try out.appendSlice(self.alloc, "::");
                const is_leaf = idx + 1 == parts.items[1..].len;
                const esc = if (is_leaf)
                    try rust.prefixedNamePub(self.alloc, self.opts.type_prefix, seg)
                else
                    try rust.escapeIdentPub(self.alloc, seg);
                defer self.alloc.free(esc);
                try out.appendSlice(self.alloc, esc);
            }
            return out.toOwnedSlice(self.alloc);
        }

        for (0..self.mod_depth) |_| try out.appendSlice(self.alloc, "super::");
        for (parts.items, 0..) |seg, idx| {
            if (idx > 0) try out.appendSlice(self.alloc, "::");
            const is_leaf = idx + 1 == parts.items.len;
            const esc = if (is_leaf)
                try rust.prefixedNamePub(self.alloc, self.opts.type_prefix, seg)
            else
                try rust.escapeIdentPub(self.alloc, seg);
            defer self.alloc.free(esc);
            try out.appendSlice(self.alloc, esc);
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn rustType(self: *const Writer, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        var inner = try self.rustTypeNoDims(tr);
        errdefer self.alloc.free(inner);
        var idx = dims.len;
        while (idx > 0) {
            idx -= 1;
            const wrapped = try std.fmt.allocPrint(self.alloc, "[{s}; {d}]", .{ inner, dims[idx] });
            self.alloc.free(inner);
            inner = wrapped;
        }
        return inner;
    }

    fn rustTypeNoDims(self: *const Writer, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, switch (b) {
                .boolean => "bool",
                .octet, .uint8, .char => "u8",
                .int8 => "i8",
                .short, .int16 => "i16",
                .unsigned_short, .uint16, .wchar => "u16",
                .long, .int32 => "i32",
                .unsigned_long, .uint32 => "u32",
                .long_long, .int64 => "i64",
                .unsigned_long_long, .uint64 => "u64",
                .float => "f32",
                .double => "f64",
                .long_double => "::zidl_cdr::Float128",
                else => "()",
            }),
            .string, .wstring => self.alloc.dupe(u8, "::std::string::String"),
            .fixed_pt => |fp| if (self.opts.no_typesupport)
                self.alloc.dupe(u8, "i128")
            else
                std.fmt.allocPrint(self.alloc, "::zidl_cdr::Fixed<{d}, {d}>", .{ fp.digits, fp.scale }),
            .sequence => |seq| blk: {
                const elem = try self.rustType(seq.element.*, &.{});
                defer self.alloc.free(elem);
                break :blk std.fmt.allocPrint(self.alloc, "::std::vec::Vec<{s}>", .{elem});
            },
            .map => |mp| blk: {
                const kt = try self.rustType(mp.key.*, &.{});
                defer self.alloc.free(kt);
                const vt = try self.rustType(mp.value.*, &.{});
                defer self.alloc.free(vt);
                break :blk std.fmt.allocPrint(self.alloc, "::std::collections::BTreeMap<{s}, {s}>", .{ kt, vt });
            },
            .named => |td| switch (td) {
                .native => self.alloc.dupe(u8, "*mut ::core::ffi::c_void"),
                else => self.qualifiedRustPath(ir.typeDeclQualifiedName(td)),
            },
        };
    }

    fn callbackParamRustType(self: *const Writer, tr: ir.TypeRef) ![]u8 {
        if (isEntityRef(tr)) {
            const q = try self.qualifiedRustPath(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(tr).named));
            defer self.alloc.free(q);
            return std.fmt.allocPrint(self.alloc, "::core::option::Option<{s}>", .{q});
        }
        return self.rustType(tr, &.{});
    }

    fn methodParamRustType(self: *const Writer, p: ir.Parameter) ![]u8 {
        const resolved = cdr_skip.resolveAlias(p.type_ref);
        if (isEntityRef(p.type_ref)) {
            const q = try self.qualifiedRustPath(ir.typeDeclQualifiedName(resolved.named));
            defer self.alloc.free(q);
            return switch (p.mode) {
                .in_ => std.fmt.allocPrint(self.alloc, "&impl {s}Handle", .{q}),
                .out, .inout => std.fmt.allocPrint(self.alloc, "&mut ::core::option::Option<{s}>", .{q}),
            };
        }
        if (isCallbackRef(p.type_ref)) {
            const q = try self.qualifiedRustPath(ir.typeDeclQualifiedName(resolved.named));
            defer self.alloc.free(q);
            return std.fmt.allocPrint(self.alloc, "::core::option::Option<::std::sync::Arc<dyn {s}>>", .{q});
        }
        const owned = try self.rustType(p.type_ref, &.{});
        defer self.alloc.free(owned);
        return switch (p.mode) {
            .in_ => switch (resolved) {
                .string, .wstring => self.alloc.dupe(u8, "&str"),
                .base => self.alloc.dupe(u8, owned),
                .named => |td| switch (td) {
                    .enum_, .bitmask => self.alloc.dupe(u8, owned),
                    else => std.fmt.allocPrint(self.alloc, "&{s}", .{owned}),
                },
                else => std.fmt.allocPrint(self.alloc, "&{s}", .{owned}),
            },
            .out, .inout => std.fmt.allocPrint(self.alloc, "&mut {s}", .{owned}),
        };
    }

    fn methodReturnRustType(self: *const Writer, rt: ?ir.TypeRef) ![]u8 {
        const tr = rt orelse return self.alloc.dupe(u8, "()");
        if (isEntityRef(tr)) {
            const q = try self.qualifiedRustPath(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(tr).named));
            defer self.alloc.free(q);
            return std.fmt.allocPrint(self.alloc, "::core::option::Option<{s}>", .{q});
        }
        if (isCallbackRef(tr)) {
            const q = try self.qualifiedRustPath(ir.typeDeclQualifiedName(cdr_skip.resolveAlias(tr).named));
            defer self.alloc.free(q);
            return std.fmt.allocPrint(self.alloc, "::core::option::Option<::std::sync::Arc<dyn {s}>>", .{q});
        }
        return self.rustType(tr, &.{});
    }

    fn retiredReturnExpr(self: *const Writer, rt: ?ir.TypeRef) ![]u8 {
        const tr = rt orelse return self.alloc.dupe(u8, "()");
        if (ir.retiredResult(tr)) |val| {
            const rty = try self.rustType(tr, &.{});
            defer self.alloc.free(rty);
            return std.fmt.allocPrint(self.alloc, "({d} as {s})", .{ val, rty });
        }
        if (isEntityRef(tr) or isCallbackRef(tr)) {
            return self.alloc.dupe(u8, "::core::option::Option::None");
        }
        const resolved = cdr_skip.resolveAlias(tr);
        return switch (resolved) {
            .base => |b| self.alloc.dupe(u8, switch (b) {
                .boolean => "false",
                .float => "0.0_f32",
                .double, .long_double => "0.0_f64",
                else => "0",
            }),
            .string, .wstring => self.alloc.dupe(u8, "::std::string::String::new()"),
            else => self.alloc.dupe(u8, "::core::default::Default::default()"),
        };
    }

    fn emitEntityMethod(
        self: *Writer,
        iface: *const ir.Interface,
        owner: *const ir.Interface,
        op: *const ir.Operation,
        is_assoc: bool,
        is_constructor: bool,
    ) !void {
        const cn = try cName(self.alloc, self.opts, owner.qualified_name);
        defer self.alloc.free(cn);
        const op_name = try rust.escapeIdentPub(self.alloc, op.name);
        defer self.alloc.free(op_name);
        const ffi = try self.ffiPrefix();
        defer self.alloc.free(ffi);
        const ret_ty = if (is_constructor)
            try self.alloc.dupe(u8, "::core::option::Option<Self>")
        else
            try self.methodReturnRustType(op.return_type);
        defer self.alloc.free(ret_ty);

        try self.write("\n");
        try self.ind();
        try self.print("pub fn {s}(", .{op_name});
        var sig_argc: usize = 0;
        if (!is_assoc) {
            try self.write("&self");
            sig_argc += 1;
        }
        for (op.params, 0..) |p, idx| {
            if (sig_argc > 0) try self.write(", ");
            const pname = try paramRustName(self.alloc, p.name, idx);
            defer self.alloc.free(pname);
            const pty = try self.methodParamRustType(p);
            defer self.alloc.free(pty);
            try self.print("{s}: {s}", .{ pname, pty });
            sig_argc += 1;
        }
        try self.print(") -> {s} {{\n", .{ret_ty});
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.writeI("}\n") catch {};
        }

        const ffi_col = try std.fmt.allocPrint(self.alloc, "{s}::", .{ffi});
        defer self.alloc.free(ffi_col);
        var marshal = FfiGen{
            .alloc = self.alloc,
            .spec = undefined,
            .opts = self.opts,
            .out = self.out,
            .ffi_prefix = ffi_col,
            .mod_depth = self.mod_depth,
        };

        // Lifetime guard + retired receiver check for instance ops (upcasting _self_guard.raw() when inherited)
        const is_destructor_op = !is_assoc and (ir.isDestructorOp(op) or ir.isFinalizerOp(op));
        if (!is_assoc) {
            const retired_expr = try self.retiredReturnExpr(op.return_type);
            defer self.alloc.free(retired_expr);
            if (is_destructor_op) {
                try self.printI("let ::core::option::Option::Some(_self_guard) = self.handle.begin_destroy() else {{ return {s}; }};\n", .{retired_expr});
            } else {
                try self.printI("let ::core::option::Option::Some(_self_guard) = self.handle.enter_call() else {{ return {s}; }};\n", .{retired_expr});
            }
            if (owner == iface) {
                try self.writeI("let _self_raw = _self_guard.raw();\n");
            } else {
                var upcasts = std.ArrayListUnmanaged(UpcastPath).empty;
                defer {
                    for (upcasts.items) |u| self.alloc.free(u.steps);
                    upcasts.deinit(self.alloc);
                }
                var seen_bases = std.StringHashMapUnmanaged(void).empty;
                defer seen_bases.deinit(self.alloc);
                try collectUpcastPaths(self.alloc, iface, &.{}, &upcasts, &seen_bases);
                try self.writeI("let mut _self_raw = _self_guard.raw();\n");
                for (upcasts.items) |up| {
                    if (up.target == owner) {
                        for (up.steps) |step| {
                            const from_cn = try cName(self.alloc, self.opts, step.from.qualified_name);
                            defer self.alloc.free(from_cn);
                            const to_cn = try cName(self.alloc, self.opts, step.to.qualified_name);
                            defer self.alloc.free(to_cn);
                            try self.printI("_self_raw = unsafe {{ {s}::{s}_as_{s}(_self_raw) }};\n", .{ ffi, from_cn, to_cn });
                            try self.printI("if _self_raw.is_null() {{ return {s}; }}\n", .{retired_expr});
                        }
                        break;
                    }
                }
            }
        }

        // Pre-declare parameter C locals (zeroed/empty/null) so OOM cleanup is always safe.
        var cb_reg_idx: ?usize = null;
        var cb_reg_cn: ?[]u8 = null;
        defer if (cb_reg_cn) |s| self.alloc.free(s);
        var needs_prep_closure = false;

        for (op.params, 0..) |p, idx| {
            const pname = try paramRustName(self.alloc, p.name, idx);
            defer self.alloc.free(pname);
            const resolved = cdr_skip.resolveAlias(p.type_ref);

            if (isEntityRef(p.type_ref)) {
                const target_iface = resolved.named.interface;
                const target_cn = try cName(self.alloc, self.opts, target_iface.qualified_name);
                defer self.alloc.free(target_cn);
                switch (p.mode) {
                    .in_ => try self.printI("let (_cp{d}, _cg{d}) = match {s}.enter_{s}_call() {{ ::core::option::Option::Some((p, g)) => (p, ::core::option::Option::Some(g)), ::core::option::Option::None => (::core::ptr::null_mut(), ::core::option::Option::None) }};\n", .{ idx, idx, pname, target_cn }),
                    .out => try self.printI("let mut _cp{d}: *mut ::core::ffi::c_void = ::core::ptr::null_mut();\n", .{idx}),
                    .inout => {
                        const target_rust = try self.qualifiedRustPath(target_iface.qualified_name);
                        defer self.alloc.free(target_rust);
                        try self.printI("let (mut _cp{d}, _cg{d}) = match {s}.as_ref().and_then(|e| <{s} as {s}Handle>::enter_{s}_call(e)) {{ ::core::option::Option::Some((p, g)) => (p, ::core::option::Option::Some(g)), ::core::option::Option::None => (::core::ptr::null_mut(), ::core::option::Option::None) }};\n", .{ idx, idx, pname, target_rust, target_rust, target_cn });
                    },
                }
            } else if (isCallbackRef(p.type_ref)) {
                const cb_iface = resolved.named.interface;
                const cb_cn = try cName(self.alloc, self.opts, cb_iface.qualified_name);
                cb_reg_idx = idx;
                cb_reg_cn = cb_cn;
                try self.printI("let (_cb_holder_{d}, _cb_reg_{d}): (::core::option::Option<{s}::C_{s}>, *mut ::core::ffi::c_void) = match {s} {{\n", .{ idx, idx, ffi, cb_cn, pname });
                self.depth += 1;
                try self.printI("::core::option::Option::Some(_arc) => {{ let (c, r) = {s}::build_c_{s}(_arc); (::core::option::Option::Some(c), r) }}\n", .{ ffi, cb_cn });
                try self.writeI("::core::option::Option::None => (::core::option::Option::None, ::core::ptr::null_mut()),\n");
                self.depth -= 1;
                try self.writeI("};\n");
                try self.printI("let _cp{d} = _cb_holder_{d}.as_ref().map(|c| c as *const {s}::C_{s}).unwrap_or(::core::ptr::null());\n", .{ idx, idx, ffi, cb_cn });
            } else switch (resolved) {
                .base => |b| switch (p.mode) {
                    .in_ => {
                        if (b == .char) {
                            try self.printI("let _cp{d} = {s} as ::core::ffi::c_char;\n", .{ idx, pname });
                        } else {
                            try self.printI("let _cp{d} = {s};\n", .{ idx, pname });
                        }
                    },
                    .out => {
                        const cty = rustBaseCType(b);
                        try self.printI("let mut _cp{d}: {s} = unsafe {{ ::core::mem::zeroed() }};\n", .{ idx, cty });
                    },
                    .inout => {
                        if (b == .char) {
                            try self.printI("let mut _cp{d} = (*{s}) as ::core::ffi::c_char;\n", .{ idx, pname });
                        } else {
                            try self.printI("let mut _cp{d} = *{s};\n", .{ idx, pname });
                        }
                    },
                },
                .string => |bound| switch (p.mode) {
                    .in_ => {
                        needs_prep_closure = true;
                        try self.printI("let mut _cs{d}: *mut ::core::ffi::c_char = ::core::ptr::null_mut();\n", .{idx});
                    },
                    .out => {
                        if (bound) |n| {
                            try self.printI("let mut _cp{d}: [::core::ffi::c_char; {d}] = [0; {d}];\n", .{ idx, n + 1, n + 1 });
                        } else {
                            try self.printI("let mut _cp{d}: *mut ::core::ffi::c_char = ::core::ptr::null_mut();\n", .{idx});
                        }
                    },
                    .inout => {
                        if (bound) |n| {
                            try self.printI("let mut _cp{d} = unsafe {{ {s}::copy_bounded_str_to_c::<{d}>({s}) }};\n", .{ idx, ffi, n + 1, pname });
                        } else {
                            needs_prep_closure = true;
                            try self.printI("let mut _cp{d}: *mut ::core::ffi::c_char = ::core::ptr::null_mut();\n", .{idx});
                        }
                    },
                },
                .wstring => |bound| switch (p.mode) {
                    .in_ => {
                        needs_prep_closure = true;
                        try self.printI("let mut _cws{d}: *mut u16 = ::core::ptr::null_mut();\n", .{idx});
                    },
                    .out => {
                        if (bound) |n| {
                            try self.printI("let mut _cp{d}: [u16; {d}] = [0; {d}];\n", .{ idx, n + 1, n + 1 });
                        } else {
                            try self.printI("let mut _cp{d}: *mut u16 = ::core::ptr::null_mut();\n", .{idx});
                        }
                    },
                    .inout => {
                        if (bound) |n| {
                            try self.printI("let mut _cp{d} = unsafe {{ {s}::copy_bounded_wstr_to_c::<{d}>({s}) }};\n", .{ idx, ffi, n + 1, pname });
                        } else {
                            needs_prep_closure = true;
                            try self.printI("let mut _cp{d}: *mut u16 = ::core::ptr::null_mut();\n", .{idx});
                        }
                    },
                },
                .sequence, .map => {
                    const cty = try marshal.cTypeForTypeRef(p.type_ref, &.{});
                    defer self.alloc.free(cty);
                    try self.printI("let mut _cp{d}: {s} = {s}::CSeq::empty();\n", .{ idx, cty, ffi });
                    if (p.mode != .out) needs_prep_closure = true;
                },
                .named => |td| switch (td) {
                    .enum_ => switch (p.mode) {
                        .in_ => try self.printI("let _cp{d} = {s}.as_raw();\n", .{ idx, pname }),
                        .out => try self.printI("let mut _cp{d}: i32 = 0;\n", .{idx}),
                        .inout => try self.printI("let mut _cp{d}: i32 = {s}.as_raw();\n", .{ idx, pname }),
                    },
                    .bitmask => |bm| switch (p.mode) {
                        .in_ => try self.printI("let _cp{d} = {s}.bits();\n", .{ idx, pname }),
                        .out => try self.printI("let mut _cp{d}: {s} = 0;\n", .{ idx, bitmaskCType(bm.annotations.bit_bound) }),
                        .inout => try self.printI("let mut _cp{d} = {s}.bits();\n", .{ idx, pname }),
                    },
                    .struct_, .union_, .typedef => {
                        const cty = try marshal.cTypeForTypeRef(p.type_ref, &.{});
                        defer self.alloc.free(cty);
                        try self.printI("let mut _cp{d}: {s} = unsafe {{ ::core::mem::zeroed() }};\n", .{ idx, cty });
                        if (p.mode != .out) needs_prep_closure = true;
                    },
                    .native => switch (p.mode) {
                        .in_ => try self.printI("let _cp{d} = {s};\n", .{ idx, pname }),
                        .out => try self.printI("let mut _cp{d}: *mut ::core::ffi::c_void = ::core::ptr::null_mut();\n", .{idx}),
                        .inout => try self.printI("let mut _cp{d} = *{s};\n", .{ idx, pname }),
                    },
                    else => return error.UnsupportedRustCAbiType,
                },
                else => return error.UnsupportedRustCAbiType,
            }
        }

        // Convert allocating / composite input parameters with checked allocation and cleanup on failure.
        if (needs_prep_closure) {
            try self.writeI("let _prep_res: ::core::result::Result<(), ()> = (|| unsafe {\n");
            self.depth += 1;
            const body_pad = try self.indentString();
            defer self.alloc.free(body_pad);
            for (op.params, 0..) |p, idx| {
                if (p.mode == .out or isEntityRef(p.type_ref) or isCallbackRef(p.type_ref)) continue;
                const pname = try paramRustName(self.alloc, p.name, idx);
                defer self.alloc.free(pname);
                const resolved = cdr_skip.resolveAlias(p.type_ref);
                switch (resolved) {
                    .string => |bound| {
                        if (p.mode == .in_) {
                            try self.printI("_cs{d} = {s}::string_to_c_checked({s})?;\n", .{ idx, ffi, pname });
                        } else if (bound == null) {
                            try self.printI("_cp{d} = {s}::string_to_c_checked({s})?;\n", .{ idx, ffi, pname });
                        }
                    },
                    .wstring => |bound| {
                        if (p.mode == .in_) {
                            try self.printI("_cws{d} = {s}::wstring_to_c_checked({s})?;\n", .{ idx, ffi, pname });
                        } else if (bound == null) {
                            try self.printI("_cp{d} = {s}::wstring_to_c_checked({s})?;\n", .{ idx, ffi, pname });
                        }
                    },
                    .sequence, .map => {
                        const dst = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                        defer self.alloc.free(dst);
                        const src = try std.fmt.allocPrint(self.alloc, "(*{s})", .{pname});
                        defer self.alloc.free(src);
                        try marshal.emitAssignToC(p.type_ref, &.{}, dst, src, body_pad);
                    },
                    .named => |td| switch (td) {
                        .struct_, .union_, .typedef => {
                            const dst = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                            defer self.alloc.free(dst);
                            const src = try std.fmt.allocPrint(self.alloc, "(*{s})", .{pname});
                            defer self.alloc.free(src);
                            try marshal.emitAssignToC(p.type_ref, &.{}, dst, src, body_pad);
                        },
                        else => {},
                    },
                    else => {},
                }
            }
            try self.writeI("Ok(())\n");
            self.depth -= 1;
            try self.writeI("})();\n");

            var has_err_cleanup = cb_reg_idx != null;
            if (!has_err_cleanup) {
                for (op.params) |p| {
                    if (p.mode == .out or isEntityRef(p.type_ref) or isCallbackRef(p.type_ref)) continue;
                    const resolved = cdr_skip.resolveAlias(p.type_ref);
                    switch (resolved) {
                        .string => |bound| if (p.mode == .in_ or bound == null) {
                            has_err_cleanup = true;
                            break;
                        },
                        .wstring => |bound| if (p.mode == .in_ or bound == null) {
                            has_err_cleanup = true;
                            break;
                        },
                        .sequence, .map => {
                            has_err_cleanup = true;
                            break;
                        },
                        .named => |td| switch (td) {
                            .struct_, .union_, .typedef => if (FfiGen.cValueNeedsFree(p.type_ref)) {
                                has_err_cleanup = true;
                                break;
                            },
                            else => {},
                        },
                        else => {},
                    }
                }
            }

            try self.writeI("if _prep_res.is_err() {\n");
            self.depth += 1;
            if (has_err_cleanup) {
                try self.writeI("unsafe {\n");
                self.depth += 1;
                const err_pad = try self.indentString();
                defer self.alloc.free(err_pad);
                for (op.params, 0..) |p, idx| {
                    if (p.mode == .out or isEntityRef(p.type_ref) or isCallbackRef(p.type_ref)) continue;
                    const resolved = cdr_skip.resolveAlias(p.type_ref);
                    switch (resolved) {
                        .string => |bound| {
                            if (p.mode == .in_) {
                                try self.printI("{s}::c_free_str(_cs{d});\n", .{ ffi, idx });
                            } else if (bound == null) {
                                try self.printI("{s}::c_free_str(_cp{d});\n", .{ ffi, idx });
                            }
                        },
                        .wstring => |bound| {
                            if (p.mode == .in_) {
                                try self.printI("{s}::c_free_wstr(_cws{d});\n", .{ ffi, idx });
                            } else if (bound == null) {
                                try self.printI("{s}::c_free_wstr(_cp{d});\n", .{ ffi, idx });
                            }
                        },
                        .sequence, .map => {
                            const expr = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                            defer self.alloc.free(expr);
                            try marshal.emitFreeCValue(p.type_ref, &.{}, expr, err_pad);
                        },
                        .named => |td| switch (td) {
                            .struct_, .union_, .typedef => {
                                const expr = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                                defer self.alloc.free(expr);
                                try marshal.emitFreeCValue(p.type_ref, &.{}, expr, err_pad);
                            },
                            else => {},
                        },
                        else => {},
                    }
                }
                if (cb_reg_idx) |cidx| {
                    try self.printI("if !_cb_reg_{d}.is_null() {{ {s}::drop_failed_{s}(_cb_reg_{d}); }}\n", .{ cidx, ffi, cb_reg_cn.?, cidx });
                }
                self.depth -= 1;
                try self.writeI("}\n");
            }
            try self.writeI("panic!(\"zidl: C-ABI allocation failed\");\n");
            self.depth -= 1;
            try self.writeI("}\n");
        }

        // Bind const pointer views for `in` string/wstring parameters
        for (op.params, 0..) |p, idx| {
            if (p.mode != .in_) continue;
            const resolved = cdr_skip.resolveAlias(p.type_ref);
            switch (resolved) {
                .string => try self.printI("let _cp{d} = _cs{d} as *const ::core::ffi::c_char;\n", .{ idx, idx }),
                .wstring => try self.printI("let _cp{d} = _cws{d} as *const u16;\n", .{ idx, idx }),
                else => {},
            }
        }

        // Invoke extern "C" function
        try self.ind();
        try self.print("let _raw_ret = unsafe {{ {s}::{s}_{s}(", .{ ffi, cn, op.name });
        var call_argc: usize = 0;
        if (!is_assoc) {
            try self.write("_self_raw");
            call_argc += 1;
        }
        for (op.params, 0..) |p, idx| {
            if (call_argc > 0) try self.write(", ");
            switch (p.mode) {
                .in_ => {
                    if (isCPrimitive(p.type_ref) or isCallbackRef(p.type_ref)) {
                        try self.print("_cp{d}", .{idx});
                    } else {
                        try self.print("&_cp{d}", .{idx});
                    }
                },
                .out, .inout => try self.print("&mut _cp{d}", .{idx}),
            }
            call_argc += 1;
        }
        try self.write(") };\n");

        // On failed listener registration, drop the boxed listener registration so it doesn't leak.
        if (cb_reg_idx) |cidx| {
            if (op.return_type) |rt| {
                if (ir.successResult(rt)) |ok| {
                    try self.printI("if (_raw_ret as i64) != {d} && !_cb_reg_{d}.is_null() {{\n", .{ ok, cidx });
                    self.depth += 1;
                    try self.printI("unsafe {{ {s}::drop_failed_{s}(_cb_reg_{d}); }}\n", .{ ffi, cb_reg_cn.?, cidx });
                    self.depth -= 1;
                    try self.writeI("}\n");
                } else if (isEntityRef(rt)) {
                    try self.printI("if _raw_ret.is_null() && !_cb_reg_{d}.is_null() {{\n", .{cidx});
                    self.depth += 1;
                    try self.printI("unsafe {{ {s}::drop_failed_{s}(_cb_reg_{d}); }}\n", .{ ffi, cb_reg_cn.?, cidx });
                    self.depth -= 1;
                    try self.writeI("}\n");
                }
            }
        }

        // Unmarshal out/inout parameters and free temporary C allocations
        for (op.params, 0..) |p, idx| {
            const pname = try paramRustName(self.alloc, p.name, idx);
            defer self.alloc.free(pname);
            const resolved = cdr_skip.resolveAlias(p.type_ref);

            if (isEntityRef(p.type_ref)) {
                if (p.mode != .in_) {
                    const target_rust = try self.qualifiedRustPath(resolved.named.interface.qualified_name);
                    defer self.alloc.free(target_rust);
                    try self.printI("*{s} = unsafe {{ {s}::from_raw_handle(_cp{d}) }};\n", .{ pname, target_rust, idx });
                }
            } else if (isCallbackRef(p.type_ref)) {
                // Ownership transferred to provider on success (or dropped above on failure).
            } else switch (resolved) {
                .base => |b| if (p.mode != .in_) {
                    if (b == .char) {
                        try self.printI("*{s} = _cp{d} as u8;\n", .{ pname, idx });
                    } else {
                        try self.printI("*{s} = _cp{d};\n", .{ pname, idx });
                    }
                },
                .string => |bound| switch (p.mode) {
                    .in_ => try self.printI("unsafe {{ {s}::c_free_str(_cs{d}); }}\n", .{ ffi, idx }),
                    .out, .inout => {
                        if (bound) |n| {
                            try self.printI("*{s} = unsafe {{ {s}::bounded_str_from_c::<{d}>(&_cp{d}) }};\n", .{ pname, ffi, n + 1, idx });
                        } else {
                            try self.printI("*{s} = unsafe {{ {s}::c_to_string(_cp{d}) }};\n", .{ pname, ffi, idx });
                            try self.printI("unsafe {{ {s}::c_free_str(_cp{d}); }}\n", .{ ffi, idx });
                        }
                    },
                },
                .wstring => |bound| switch (p.mode) {
                    .in_ => try self.printI("unsafe {{ {s}::c_free_wstr(_cws{d}); }}\n", .{ ffi, idx }),
                    .out, .inout => {
                        if (bound) |n| {
                            try self.printI("*{s} = unsafe {{ {s}::bounded_wstr_from_c::<{d}>(&_cp{d}) }};\n", .{ pname, ffi, n + 1, idx });
                        } else {
                            try self.printI("*{s} = unsafe {{ {s}::c_to_wstring(_cp{d}) }};\n", .{ pname, ffi, idx });
                            try self.printI("unsafe {{ {s}::c_free_wstr(_cp{d}); }}\n", .{ ffi, idx });
                        }
                    },
                },
                .sequence, .map => {
                    const src = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                    defer self.alloc.free(src);
                    if (p.mode != .in_) {
                        const dst = try std.fmt.allocPrint(self.alloc, "*{s}", .{pname});
                        defer self.alloc.free(dst);
                        try self.writeI("unsafe {\n");
                        self.depth += 1;
                        const pad = try self.indentString();
                        defer self.alloc.free(pad);
                        try marshal.emitAssignFromC(p.type_ref, &.{}, dst, src, pad, false);
                        self.depth -= 1;
                        try self.writeI("}\n");
                    }
                    try self.writeI("unsafe {\n");
                    self.depth += 1;
                    const pad = try self.indentString();
                    defer self.alloc.free(pad);
                    try marshal.emitFreeCValue(p.type_ref, &.{}, src, pad);
                    self.depth -= 1;
                    try self.writeI("}\n");
                },
                .named => |td| switch (td) {
                    .enum_ => |e| if (p.mode != .in_) {
                        const eq = try self.qualifiedRustPath(e.qualified_name);
                        defer self.alloc.free(eq);
                        try self.printI("*{s} = {s}::from_raw(_cp{d});\n", .{ pname, eq, idx });
                    },
                    .bitmask => |bm| if (p.mode != .in_) {
                        const bq = try self.qualifiedRustPath(bm.qualified_name);
                        defer self.alloc.free(bq);
                        try self.printI("*{s} = {s}::from_bits(_cp{d});\n", .{ pname, bq, idx });
                    },
                    .struct_, .union_, .typedef => {
                        const src = try std.fmt.allocPrint(self.alloc, "_cp{d}", .{idx});
                        defer self.alloc.free(src);
                        if (p.mode != .in_) {
                            const dst = try std.fmt.allocPrint(self.alloc, "*{s}", .{pname});
                            defer self.alloc.free(dst);
                            try self.writeI("unsafe {\n");
                            self.depth += 1;
                            const pad = try self.indentString();
                            defer self.alloc.free(pad);
                            try marshal.emitAssignFromC(p.type_ref, &.{}, dst, src, pad, false);
                            self.depth -= 1;
                            try self.writeI("}\n");
                        }
                        if (FfiGen.cValueNeedsFree(p.type_ref)) {
                            try self.writeI("unsafe {\n");
                            self.depth += 1;
                            const pad = try self.indentString();
                            defer self.alloc.free(pad);
                            try marshal.emitFreeCValue(p.type_ref, &.{}, src, pad);
                            self.depth -= 1;
                            try self.writeI("}\n");
                        }
                    },
                    .native => if (p.mode != .in_) {
                        try self.printI("*{s} = _cp{d};\n", .{ pname, idx });
                    },
                    else => {},
                },
                else => {},
            }
        }

        // @destructor / @finalizer retirement (atomically completes DestroyGuard)
        if (is_destructor_op) {
            if (ir.isFinalizerOp(op)) {
                try self.writeI("_self_guard.finish_retire();\n");
            } else if (ir.isDestructorOp(op)) {
                if (op.return_type) |rt| {
                    if (ir.successResult(rt)) |ok| {
                        try self.printI("if (_raw_ret as i64) == {d} {{ _self_guard.finish_retire(); }}\n", .{ok});
                    } else {
                        try self.writeI("_self_guard.finish_retire();\n");
                    }
                } else {
                    try self.writeI("_self_guard.finish_retire();\n");
                }
            }
        }

        // Convert return value
        if (is_constructor) {
            try self.writeI("unsafe { Self::from_raw_handle(_raw_ret) }\n");
            return;
        }
        const rt = op.return_type orelse return;
        const resolved_rt = cdr_skip.resolveAlias(rt);
        if (isEntityRef(rt)) {
            const rq = try self.qualifiedRustPath(resolved_rt.named.interface.qualified_name);
            defer self.alloc.free(rq);
            try self.printI("unsafe {{ {s}::from_raw_handle(_raw_ret) }}\n", .{rq});
        } else if (isCallbackRef(rt)) {
            const rcn = try cName(self.alloc, self.opts, resolved_rt.named.interface.qualified_name);
            defer self.alloc.free(rcn);
            try self.printI("unsafe {{ {s}::recover_c_{s}(_raw_ret) }}\n", .{ ffi, rcn });
        } else switch (resolved_rt) {
            .string => try self.printI("unsafe {{ {s}::c_to_string(_raw_ret) }}\n", .{ffi}),
            .wstring => try self.printI("unsafe {{ {s}::c_to_wstring(_raw_ret) }}\n", .{ffi}),
            .base => |b| if (b == .char) {
                try self.writeI("_raw_ret as u8\n");
            } else {
                try self.writeI("_raw_ret\n");
            },
            .sequence, .map => {
                try self.writeI("let mut _ret_c = _raw_ret;\n");
                try self.writeI("let _ret_rs = unsafe {\n");
                self.depth += 1;
                const pad = try self.indentString();
                defer self.alloc.free(pad);
                try marshal.emitAssignFromC(rt, &.{}, "_ret_val", "_ret_c", pad, true);
                try self.writeI("_ret_val\n");
                self.depth -= 1;
                try self.writeI("};\n");
                try self.writeI("unsafe {\n");
                self.depth += 1;
                const fpad = try self.indentString();
                defer self.alloc.free(fpad);
                try marshal.emitFreeCValue(rt, &.{}, "_ret_c", fpad);
                self.depth -= 1;
                try self.writeI("}\n");
                try self.writeI("_ret_rs\n");
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const eq = try self.qualifiedRustPath(e.qualified_name);
                    defer self.alloc.free(eq);
                    try self.printI("{s}::from_raw(_raw_ret)\n", .{eq});
                },
                .bitmask => |bm| {
                    const bq = try self.qualifiedRustPath(bm.qualified_name);
                    defer self.alloc.free(bq);
                    try self.printI("{s}::from_bits(_raw_ret)\n", .{bq});
                },
                .struct_, .union_ => {
                    const scn = try cName(self.alloc, self.opts, ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(scn);
                    try self.printI("let mut _ret_c = _raw_ret;\n", .{});
                    try self.printI("let _ret_rs = unsafe {{ {s}::from_c_{s}(&_ret_c) }};\n", .{ ffi, scn });
                    try self.printI("unsafe {{ {s}::free_c_{s}(&mut _ret_c); }}\n", .{ ffi, scn });
                    try self.writeI("_ret_rs\n");
                },
                .native => try self.writeI("_raw_ret\n"),
                else => return error.UnsupportedRustCAbiType,
            },
            else => return error.UnsupportedRustCAbiType,
        }
    }

    fn indentString(self: *const Writer) ![]u8 {
        const buf = try self.alloc.alloc(u8, self.depth * 4);
        @memset(buf, ' ');
        return buf;
    }

    fn emitEntityAttr(self: *Writer, iface: *const ir.Interface, owner: *const ir.Interface, attr: ir.Attribute) !void {
        const get_op = ir.Operation{
            .name = try std.fmt.allocPrint(self.alloc, "get_{s}", .{attr.name}),
            .span = attr.span,
            .is_oneway = false,
            .return_type = attr.type_ref,
            .params = &.{},
            .raises = &.{},
            .raw = &.{},
        };
        defer self.alloc.free(get_op.name);
        try self.emitEntityMethod(iface, owner, &get_op, false, false);

        if (!attr.readonly) {
            const set_params = [_]ir.Parameter{.{
                .name = "value",
                .span = attr.span,
                .mode = .in_,
                .type_ref = attr.type_ref,
                .raw = &.{},
            }};
            const set_op = ir.Operation{
                .name = try std.fmt.allocPrint(self.alloc, "set_{s}", .{attr.name}),
                .span = attr.span,
                .is_oneway = false,
                .return_type = null,
                .params = &set_params,
                .raises = &.{},
                .raw = &.{},
            };
            defer self.alloc.free(set_op.name);
            try self.emitEntityMethod(iface, owner, &set_op, false, false);
        }
    }
};
