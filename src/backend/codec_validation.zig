//! Reject unsupported codec values and backend-specific container mappings.
const std = @import("std");
const ir = @import("../ir/root.zig");

pub fn validate(alloc: std.mem.Allocator, spec: *const ir.Spec) !void {
    try validateWithOptions(alloc, spec, .{});
}

pub const Options = struct {
    reject_dynamic: bool = true,
    reject_long_double: bool = true,
    check_interface_types: bool = false,
    /// The Zig C ABI mirrors are in use, by `--zig-generate-c-api` or by
    /// callback interfaces alone: they convert a binary128 member or case.
    zig_c_abi_scalar_binary128: bool = false,
    /// `--zig-generate-c-api`: the exported functions are generated too.
    zig_c_abi_exports: bool = false,
    zig_map_keys: bool = false,
};

/// Whether a field is an array whose innermost element is binary128.
pub fn isBinary128Array(tr: ir.TypeRef, has_dimensions: bool) bool {
    var current = tr;
    var array = has_dimensions;
    while (current == .named and current.named == .typedef) {
        const td = current.named.typedef;
        array = array or td.dimensions.len != 0;
        current = td.type_ref;
    }
    return array and current == .base and current.base == .long_double;
}

pub fn validateWithOptions(alloc: std.mem.Allocator, spec: *const ir.Spec, opts: Options) !void {
    var visitor = Visitor{ .alloc = alloc, .opts = opts };
    defer visitor.seen.deinit(alloc);
    try visitor.items(spec.items);
}

/// Walk only the value graph reachable from a Zig C ABI entry point.
/// C bit-fields have implementation-defined allocation units and cannot
/// share storage with the Zig packed bitset, even through a pointer.
pub fn validateZigAbiLayout(alloc: std.mem.Allocator, root: ir.TypeDecl) !void {
    var visitor = Visitor{
        .alloc = alloc,
        .opts = .{ .reject_dynamic = false, .reject_long_double = false, .check_interface_types = true },
        .check_bitset_layout = true,
    };
    defer visitor.seen.deinit(alloc);
    try visitor.named(root, false);
}

const Visitor = struct {
    check_bitset_layout: bool = false,
    alloc: std.mem.Allocator,
    opts: Options,
    seen: std.AutoHashMapUnmanaged(struct { address: usize, restricted: bool }, void) = .empty,

    fn items(self: *Visitor, list: []const ir.ModuleItem) anyerror!void {
        for (list) |item| switch (item) {
            .module => |m| try self.items(m.items),
            .type_decl => |td| switch (td) {
                // Native and interface declarations are valid opaque binding
                // declarations. They are rejected only as encoded value fields.
                .native => {},
                .interface => if (self.opts.check_interface_types) try self.named(td, false),
                .typedef => |td_alias| {
                    // The Zig C ABI emits a free function for a sequence
                    // typedef even when no other declaration uses it.
                    if (self.opts.zig_c_abi_exports and td_alias.type_ref == .sequence) {
                        const seq = td_alias.type_ref.sequence;
                        if (td_alias.dimensions.len == 0) if (sequenceElement(td_alias.type_ref)) |elem| if (elem == .named and (elem.named == .struct_ or elem.named == .union_)) {
                            // Its free function frees mirrors.
                            try self.named(elem.named, false);
                            continue;
                        };
                        if (td_alias.dimensions.len != 0 or !isBinary128Scalar(seq.element.*)) {
                            try self.named(td, true);
                        }
                    }
                    // A standalone alias is a binding declaration, not a codec
                    // root. Reaching it from an encoded field still validates
                    // its complete value family below. Container mapping checks
                    // apply even to declarations and use a separate seen set.
                    if (self.opts.zig_map_keys) {
                        var declarations = Visitor{ .alloc = self.alloc, .opts = .{ .reject_dynamic = false, .reject_long_double = false, .zig_map_keys = true } };
                        defer declarations.seen.deinit(self.alloc);
                        try declarations.ref(td_alias.type_ref);
                    }
                },
                else => try self.named(td, false),
            },
            else => {},
        };
    }

    fn named(self: *Visitor, td: ir.TypeDecl, restricted: bool) anyerror!void {
        const address = switch (td) {
            inline else => |p| @intFromPtr(p),
        };
        const entry = try self.seen.getOrPut(self.alloc, .{ .address = address, .restricted = restricted });
        if (entry.found_existing) return;
        const zig_scalar = self.opts.zig_c_abi_scalar_binary128 and !restricted;
        switch (td) {
            // The Zig C ABI mirrors a member or case of any of these, a
            // derived struct's base, and an optional or array one (see
            // zig.zig's C-ABI mirror section), binary128 included.
            .struct_ => |s| {
                if (s.base) |base| try self.named(base, restricted);
                for (s.members) |m| try self.memberOrCase(m.type_ref, m.dimensions, zig_scalar, restricted);
            },
            .union_ => |u| {
                try self.refWithMode(u.discriminant, restricted or zig_scalar);
                for (u.cases) |c| try self.memberOrCase(c.type_ref, c.dimensions, zig_scalar, restricted);
            },
            .exception => |e| for (e.members) |m| try self.refWithMode(m.type_ref, restricted or zig_scalar),
            .typedef => |t| try self.refWithMode(t.type_ref, restricted or (zig_scalar and t.dimensions.len != 0)),
            .interface => |iface| {
                if (self.opts.reject_dynamic) return error.UnsupportedOpaqueCdrValue;
                if (self.opts.check_interface_types) {
                    const scalar_ops = zig_scalar and !ir.isCallbackInterface(iface);
                    const restrict_ops = restricted or (zig_scalar and !scalar_ops);
                    for (iface.bases) |base| try self.named(base, restrict_ops);
                    // An unused nested declaration does not cross the ABI.
                    if (!self.check_bitset_layout) {
                        for (iface.type_decls) |nested| try self.named(nested, restricted or zig_scalar);
                    }
                    for (iface.attributes) |attr| try self.refWithMode(attr.type_ref, restricted or zig_scalar);
                    for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| {
                        for (ops) |op| {
                            if (op.return_type) |ret| {
                                if (scalar_ops) {
                                    if (!(ret == .named and isBinary128Sequence(ret))) try self.scalarOrRef(ret);
                                } else try self.refWithMode(ret, restrict_ops);
                            }
                            for (op.params) |param| {
                                if (scalar_ops and param.type_ref == .named and isBinary128Sequence(param.type_ref)) continue;
                                // Mirrors convert both ways, so every mode takes them.
                                if (scalar_ops) {
                                    try self.scalarOrRef(param.type_ref);
                                } else {
                                    try self.refWithMode(param.type_ref, restricted or zig_scalar);
                                }
                            }
                        }
                    }
                }
            },
            .bitset => if (self.check_bitset_layout) return error.UnsupportedZigCAbiBitset,
            .native => if (self.opts.reject_dynamic) {
                return error.UnsupportedOpaqueCdrValue;
            },
            else => {},
        }
    }

    fn memberOrCase(self: *Visitor, tr: ir.TypeRef, dims: []const u64, zig_scalar: bool, restricted: bool) anyerror!void {
        if (!zig_scalar) return self.refWithMode(tr, restricted);
        if (isBinary128Array(tr, dims.len != 0) or (dims.len == 0 and isBinary128Sequence(tr))) return;
        // A sequence of structs or unions is mirrored element by element.
        if (dims.len == 0) if (sequenceElement(tr)) |elem| switch (elem) {
            .named => |td| switch (td) {
                .struct_, .union_ => return self.named(td, false),
                else => {},
            },
            else => {},
        };
        try self.scalarOrRef(tr);
    }

    /// The element type of the sequence `tr` is, through typedefs without
    /// dimensions (and of the element, likewise).
    fn sequenceElement(tr: ir.TypeRef) ?ir.TypeRef {
        var t = tr;
        while (t == .named and t.named == .typedef and t.named.typedef.dimensions.len == 0) t = t.named.typedef.type_ref;
        if (t != .sequence) return null;
        var e = t.sequence.element.*;
        while (e == .named and e.named == .typedef and e.named.typedef.dimensions.len == 0) e = e.named.typedef.type_ref;
        return e;
    }

    fn isBinary128Scalar(tr: ir.TypeRef) bool {
        const resolved = ir.resolveAlias(tr);
        return resolved == .base and resolved.base == .long_double;
    }

    fn isBinary128Sequence(tr: ir.TypeRef) bool {
        const resolved = ir.resolveAlias(tr);
        return resolved == .sequence and isBinary128Scalar(resolved.sequence.element.*);
    }

    fn scalarOrRef(self: *Visitor, tr: ir.TypeRef) anyerror!void {
        if (isBinary128Scalar(tr)) return;
        try self.ref(tr);
    }

    fn ref(self: *Visitor, tr: ir.TypeRef) anyerror!void {
        try self.refWithMode(tr, false);
    }

    fn refWithMode(self: *Visitor, tr: ir.TypeRef, restricted: bool) anyerror!void {
        const restrict_containers = restricted or self.opts.zig_c_abi_scalar_binary128;
        switch (tr) {
            .base => |b| switch (b) {
                .any, .object, .value_base => if (self.opts.reject_dynamic) {
                    return error.UnsupportedDynamicCdrValue;
                },
                .long_double => if (self.opts.reject_long_double) {
                    return error.UnsupportedLongDoubleCdrValue;
                },
                else => {},
            },
            .named => |td| {
                // An interface value crosses as a handle. Its methods are
                // checked when generating the corresponding entry points.
                if (self.check_bitset_layout and td == .interface) return;
                try self.named(td, restricted);
            },
            .sequence => |s| try self.refWithMode(s.element.*, restrict_containers),
            .map => |m| {
                if (self.opts.zig_map_keys) switch (@import("cdr_skip.zig").resolveAlias(m.key.*)) {
                    .string => |bound| if (bound != null) {
                        return error.UnsupportedZigMapKey;
                    },
                    .base => |b| switch (b) {
                        .float, .double, .long_double, .any, .object, .value_base => return error.UnsupportedZigMapKey,
                        else => {},
                    },
                    .named => |td| switch (td) {
                        .enum_, .bitmask => {},
                        else => return error.UnsupportedZigMapKey,
                    },
                    else => return error.UnsupportedZigMapKey,
                };
                try self.refWithMode(m.key.*, restrict_containers);
                try self.refWithMode(m.value.*, restrict_containers);
            },
            else => {},
        }
    }
};

test "binding aliases do not imply wire codecs; encoded uses still reject" {
    const cases = [_]struct { source: []const u8, expected: ?anyerror }{
        .{ .source = "interface Handle {}; typedef sequence<Handle> Handles; struct S { long value; };", .expected = null },
        .{ .source = "interface Handle {}; typedef sequence<Handle> Handles; struct S { Handles values; };", .expected = error.UnsupportedOpaqueCdrValue },
        .{ .source = "typedef long double Wide; struct S { long value; };", .expected = null },
        .{ .source = "typedef long double Wide; struct S { Wide value; };", .expected = error.UnsupportedLongDoubleCdrValue },
        .{ .source = "typedef any Dynamic; struct S { Dynamic value; };", .expected = error.UnsupportedDynamicCdrValue },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = @import("../parser.zig").Parser.init(case.source, arena.allocator());
        const ast = try parser.parseSpecification();
        var analyzer = try @import("../semantic/root.zig").Analyzer.init(std.testing.allocator);
        defer analyzer.deinit();
        try analyzer.analyze(&ast);
        var spec = try ir.build(std.testing.allocator, &ast, analyzer.global_scope, &.{});
        defer spec.deinit();
        if (case.expected) |expected| try std.testing.expectError(expected, validate(std.testing.allocator, &spec)) else try validate(std.testing.allocator, &spec);
    }
}
