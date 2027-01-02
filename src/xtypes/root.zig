//! XTypes 1.3 TypeObjects and TypeIdentifiers for IR types.
//!
//! Computes, at code-generation time, the minimal and complete TypeObject of
//! every named type and the TypeIdentifier that names it (DDS-XTypes 1.3,
//! Annex B and 7.3.4). Backends emit the results as byte constants.
//!
//! Types reached through mutual or self references are identified as one
//! strongly connected component (7.3.4.9). Types that 1.3 cannot describe
//! (`fixed`, `native`, `any`, interfaces, out-of-range union labels, ...) make
//! every type that reaches them fail with `error.Undescribable`, and
//! `Registry.diagnostic` says why; there are no placeholder identifiers.

const std = @import("std");
const ir = @import("../ir/root.zig");
const ast = @import("../ast.zig");
const x = @import("zidl_xtypes");

const Allocator = std.mem.Allocator;

pub const Error = error{Undescribable} || Allocator.Error;

pub const Equivalence = enum(u1) {
    minimal,
    complete,

    pub fn kind(self: Equivalence) u8 {
        return switch (self) {
            .minimal => x.EK_MINIMAL,
            .complete => x.EK_COMPLETE,
        };
    }
};

/// The TypeIdentifier of a type that has a TypeObject.
pub const Ident = union(enum) {
    /// EK_MINIMAL or EK_COMPLETE followed by the 14-byte EquivalenceHash.
    hash: [15]u8,
    /// TI_STRONGLY_CONNECTED_COMPONENT: the component's hash, its size and
    /// this type's 1-based position in it.
    scc: struct { kind: u8, hash: [14]u8, length: i32, index: i32 },

    /// The identifier's XCDR2 bytes, written at a 4-aligned position (as in
    /// a TypeIdentifierTypeObjectPair).
    pub fn bytes(self: Ident, alloc: Allocator) Allocator.Error![]u8 {
        var enc: Encoder = .{};
        errdefer enc.deinit(alloc);
        try enc.writeIdent(alloc, self);
        return enc.buf.toOwnedSlice(alloc);
    }
};

/// Why a type has no TypeObject. Strings borrow the IR or are static.
pub const Diagnostic = struct {
    /// Qualified name of the type at fault (not necessarily the one asked for).
    type_name: []const u8,
    /// Member, case, literal or field name; empty for the type itself.
    member: []const u8 = "",
    reason: []const u8,
};

/// First 4 bytes of MD5 of a UTF-8 name without terminator (NameHash).
pub fn nameHash(name: []const u8) [4]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name, &digest, .{});
    return digest[0..4].*;
}

/// EquivalenceHash: first 14 bytes of MD5 of an XCDR2 little-endian
/// TypeObject, without encapsulation header (7.3.4.5).
pub fn equivalenceHash(object: []const u8) [14]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(object, &digest, .{});
    return digest[0..14].*;
}

/// Computes and caches the TypeObjects and identifiers of named IR types.
/// Each type is computed once per equivalence; results live until `deinit`.
pub const Registry = struct {
    alloc: Allocator,
    entries: [2]std.AutoHashMapUnmanaged(usize, Entry) = .{ .empty, .empty },
    /// Set when a call fails with `error.Undescribable`.
    diagnostic: ?Diagnostic = null,

    pub const Entry = struct {
        ident: Ident,
        /// XCDR2 LE TypeObject, starting with its DHEADER (no encapsulation).
        object: []const u8,
    };

    pub fn init(alloc: Allocator) Registry {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Registry) void {
        for (&self.entries) |*map| {
            var it = map.valueIterator();
            while (it.next()) |e| self.alloc.free(e.object);
            map.deinit(self.alloc);
        }
    }

    /// The TypeObject and identifier of a named type.
    pub fn get(self: *Registry, eq: Equivalence, td: ir.TypeDecl) Error!Entry {
        if (self.entries[@backingInt(eq)].get(declKey(td))) |e| return e;
        var walk: Walk = .init(self, eq);
        defer walk.deinit();
        _ = try walk.visit(declVertex(td));
        return self.entries[@backingInt(eq)].get(declKey(td)).?;
    }

    /// Whether XTypes 1.3 can describe struct `s`: whether it has metadata.
    pub fn describes(self: *Registry, s: *const ir.Struct) Allocator.Error!bool {
        const md = (try self.metadataIfDescribable(.{ .struct_ = @constCast(s) })) orelse return false;
        md.deinit(self.alloc);
        return true;
    }

    /// `metadata`, or null for a type XTypes 1.3 cannot describe (the CLI
    /// warns about those, `warnUndescribable`).
    pub fn metadataIfDescribable(self: *Registry, td: ir.TypeDecl) Allocator.Error!?Metadata {
        return self.metadata(td) catch |err| switch (err) {
            error.Undescribable => null,
            else => |e| e,
        };
    }

    /// TypeInformation and TypeObjects of a topic type (7.6.3.2.1). Caller
    /// frees with `Metadata.deinit`.
    pub fn metadata(self: *Registry, td: ir.TypeDecl) Error!Metadata {
        const a = self.alloc;
        var closures: [2]Closure = .{ .{}, .{} };
        defer for (&closures) |*c| c.deinit(a);
        inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq|
            closures[@backingInt(eq)] = try self.closure(eq, td);

        var info: Encoder = .{};
        errdefer info.deinit(a);
        const dh = try info.reserveDheader(a); // TypeInformation is @mutable
        inline for (.{ Equivalence.minimal, Equivalence.complete }, .{ 0x1001, 0x1002 }) |eq, id| {
            try info.writeU32(a, 0x4000_0000 | id); // EMHEADER: LC 4, NEXTINT is the length
            const next = try info.reserveDheader(a);
            try writeWithDependencies(a, &info, &closures[@backingInt(eq)]);
            info.patchDheader(next);
        }
        info.patchDheader(dh);

        var pairs: Encoder = .{};
        errdefer pairs.deinit(a);
        const seq = try pairs.reserveDheader(a);
        const count = try pairs.reserveDheader(a);
        var n: u32 = 0;
        for (&closures) |*c| for (c.entries.items, 0..) |e, i| {
            // Types with equal objects (aliases of one type, say) share an identifier.
            for (c.entries.items[0..i]) |prev| {
                if (std.meta.eql(prev.ident, e.ident)) break;
            } else {
                try pairs.writeIdent(a, e.ident); // TypeIdentifierTypeObjectPair is @final
                try pairs.writePad(a, 4);
                try pairs.writeBytes(a, e.object);
                n += 1;
            }
        };
        std.mem.writeInt(u32, pairs.buf.items[count..][0..4], n, .little);
        pairs.patchDheader(seq);

        const type_objects = try pairs.buf.toOwnedSlice(a);
        errdefer a.free(type_objects);
        return .{ .type_information = try info.buf.toOwnedSlice(a), .type_objects = type_objects };
    }

    /// Every type the TypeObject of `td` reaches, and the identifiers it
    /// depends on.
    fn closure(self: *Registry, eq: Equivalence, td: ir.TypeDecl) Error!Closure {
        const root = try self.get(eq, td);
        var c: Closure = .{};
        errdefer c.deinit(self.alloc);
        var walk: Walk = .init(self, eq);
        defer walk.deinit();
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(self.alloc);
        try c.entries.append(self.alloc, root);
        try seen.put(self.alloc, declKey(td), {});
        try self.reach(&walk, &seen, &c, declVertex(td));
        for (c.deps.items) |*d| if (d.ident == .scc) {
            d.size = componentSize(c.entries.items, d.ident.scc);
        };
        return c;
    }

    /// Depth-first, in the order the types are referred to (base, discriminant,
    /// members, elements), as the reference implementations list them.
    fn reach(self: *Registry, walk: *Walk, seen: *std.AutoHashMapUnmanaged(usize, void), c: *Closure, v: Vertex) Allocator.Error!void {
        const a = self.alloc;
        var refs: std.ArrayList(Vertex) = .empty;
        defer refs.deinit(a);
        try walk.edges(v, &refs);
        for (refs.items) |r| {
            const entry = self.entries[@backingInt(walk.eq)].get(r.key);
            if (entry) |e| try c.addDependency(a, e);
            if ((try seen.getOrPut(a, r.key)).found_existing) continue;
            if (entry) |e| try c.entries.append(a, e);
            try self.reach(walk, seen, c, r);
        }
    }

    fn fail(self: *Registry, type_name: []const u8, member: []const u8, reason: []const u8) error{Undescribable} {
        self.diagnostic = .{ .type_name = type_name, .member = member, .reason = reason };
        return error.Undescribable;
    }

    fn entryOf(self: *Registry, eq: Equivalence, td: ir.TypeDecl) Entry {
        return self.entries[@backingInt(eq)].get(declKey(td)).?;
    }
};

/// A topic type's metadata, as XCDR2 little-endian bytes without encapsulation.
pub const Metadata = struct {
    /// TypeInformation (7.6.3.2.1), the value of PID_TYPE_INFORMATION.
    type_information: []const u8,
    /// TypeIdentifierTypeObjectPairSeq: the minimal, then the complete,
    /// TypeObject of the type and of every type it depends on, each once.
    /// Members of a strongly connected component are listed one by one.
    type_objects: []const u8,

    pub fn deinit(self: Metadata, alloc: Allocator) void {
        alloc.free(self.type_information);
        alloc.free(self.type_objects);
    }
};

/// The types one TypeObject reaches.
const Closure = struct {
    /// The root's entry, then every other type with a TypeObject it reaches,
    /// each once.
    entries: std.ArrayList(Registry.Entry) = .empty,
    /// The identifiers TypeInformation lists as dependencies, each once:
    /// hash identifiers, and a component's identifier with `index` 0 for its
    /// members (7.3.4.9.3), including the root's own component.
    deps: std.ArrayList(Dependency) = .empty,

    const Dependency = struct { ident: Ident, size: u32 };

    fn deinit(self: *Closure, alloc: Allocator) void {
        self.entries.deinit(alloc);
        self.deps.deinit(alloc);
    }

    fn addDependency(self: *Closure, alloc: Allocator, e: Registry.Entry) Allocator.Error!void {
        var ident = e.ident;
        if (ident == .scc) ident.scc.index = 0;
        for (self.deps.items) |d| if (std.meta.eql(d.ident, ident)) return;
        // A component's size is known once all its members are reached.
        try self.deps.append(alloc, .{ .ident = ident, .size = @intCast(e.object.len) });
    }
};

/// Serialized size of a component's TypeObjectSeq: DHEADER, length, and each
/// member's object, 4-aligned, in index order.
fn componentSize(entries: []const Registry.Entry, id: @FieldType(Ident, "scc")) u32 {
    var size: usize = 8;
    var index: i32 = 1;
    while (index <= id.length) : (index += 1) {
        // Members reach each other, so reaching one reaches all.
        for (entries) |e| {
            if (e.ident == .scc and e.ident.scc.index == index and
                e.ident.scc.kind == id.kind and std.mem.eql(u8, &e.ident.scc.hash, &id.hash))
            {
                size = std.mem.alignForward(usize, size, 4) + e.object.len;
                break;
            }
        } else unreachable;
    }
    return @intCast(size);
}

/// TypeIdentifierWithDependencies (@appendable).
fn writeWithDependencies(a: Allocator, enc: *Encoder, c: *const Closure) Allocator.Error!void {
    const dh = try enc.reserveDheader(a);
    const root = c.entries.items[0];
    try writeWithSize(a, enc, root.ident, @intCast(root.object.len));
    try enc.writeU32(a, @intCast(c.deps.items.len)); // dependent_typeid_count: all of them
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(c.deps.items.len));
    for (c.deps.items) |d| try writeWithSize(a, enc, d.ident, d.size);
    enc.patchDheader(seq);
    enc.patchDheader(dh);
}

/// TypeIdentfierWithSize (@appendable; the spec's spelling).
fn writeWithSize(a: Allocator, enc: *Encoder, ident: Ident, size: u32) Allocator.Error!void {
    const dh = try enc.reserveDheader(a);
    try enc.writeIdent(a, ident);
    try enc.writeU32(a, size);
    enc.patchDheader(dh);
}

/// TypeInformation and TypeObjects of struct `s`, or null when XTypes 1.3
/// cannot describe it. Caller frees with `Metadata.deinit`.
pub fn structMetadata(alloc: Allocator, s: *const ir.Struct) Allocator.Error!?Metadata {
    var reg = Registry.init(alloc);
    defer reg.deinit();
    return reg.metadataIfDescribable(.{ .struct_ = @constCast(s) });
}

/// Whether the direct base of struct `s` has TypeObject constants, which a
/// derived struct without its own would inherit. A base that hides its own
/// base's constants passes the hiding on.
pub fn baseHasMetadata(alloc: Allocator, s: *const ir.Struct) Allocator.Error!bool {
    const base = s.base orelse return false;
    const md = (try structMetadata(alloc, base.struct_)) orelse return false; // IR bases are structs
    md.deinit(alloc);
    return true;
}

/// Print a warning for each struct declared in `items` (imported modules
/// excluded) that gets no TypeObject, naming what XTypes 1.3 cannot describe.
pub fn warnUndescribable(alloc: Allocator, items: []const ir.ModuleItem, w: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!void {
    var reg = Registry.init(alloc);
    defer reg.deinit();
    try warnItems(&reg, items, w);
}

fn warnItems(reg: *Registry, items: []const ir.ModuleItem, w: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!void {
    for (items) |item| switch (item) {
        .module => |m| if (!m.is_imported) try warnItems(reg, m.items, w),
        .type_decl => |td| if (td == .struct_) {
            _ = reg.get(.minimal, td) catch |err| switch (err) {
                error.Undescribable => {
                    const d = reg.diagnostic.?;
                    try w.print("warning: no XTypes TypeObject for '{s}': ", .{td.struct_.qualified_name});
                    if (!std.mem.eql(u8, d.type_name, td.struct_.qualified_name)) try w.print("'{s}' ", .{d.type_name});
                    if (d.member.len > 0) try w.print("member '{s}' ", .{d.member});
                    try w.print("({s})\n", .{d.reason});
                },
                else => |e| return e,
            };
        },
        .const_ => {},
    };
}

fn declKey(td: ir.TypeDecl) usize {
    return switch (td) {
        inline else => |p| @intFromPtr(p),
    };
}

// ── Strongly connected components (Tarjan) ───────────────────────────────────

/// A vertex of the type dependency digraph (7.3.4.8.1): a named type, or an
/// anonymous sequence, map or array at a member, alias or element position.
/// Anonymous collections only get a TypeObject when they are part of a cycle;
/// otherwise they are plain types named by their TypeIdentifier alone.
const Vertex = struct {
    key: usize,
    node: union(enum) {
        decl: ir.TypeDecl,
        /// The sequence or map `tr`, or an array of `tr` when `dims` is set.
        anon: Anon,
    },
    /// Sort label within a component (7.3.4.9.2 step 4b, spelled out by
    /// 7.3.3.10.2 in XTypes 1.4): the qualified name of a named type; for an
    /// anonymous type, its container's label plus ".member", ".t" (alias),
    /// ".s" / ".a" (element) or ".k" / ".v" (map key / value).
    label: []const u8,
};

const Anon = struct { tr: *const ir.TypeRef, dims: []const u64 };

// Anonymous vertices are keyed by the address of their TypeRef, tagged in the
// low bits so they never collide with a declaration's own address.
comptime {
    std.debug.assert(@alignOf(ir.TypeRef) >= 4);
}

fn anonKey(tr: *const ir.TypeRef, dims: []const u64) usize {
    return @intFromPtr(tr) | @as(usize, if (dims.len > 0) 2 else 1);
}

fn declVertex(td: ir.TypeDecl) Vertex {
    return .{ .key = declKey(td), .node = .{ .decl = td }, .label = ir.typeDeclQualifiedName(td) };
}

const Walk = struct {
    reg: *Registry,
    eq: Equivalence,
    /// Labels of anonymous vertices.
    arena: std.heap.ArenaAllocator,
    next: u32 = 0,
    index: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    low: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    on_stack: std.AutoHashMapUnmanaged(usize, void) = .empty,
    stack: std.ArrayList(Vertex) = .empty,

    fn init(reg: *Registry, eq: Equivalence) Walk {
        return .{ .reg = reg, .eq = eq, .arena = .init(reg.alloc) };
    }

    fn deinit(self: *Walk) void {
        const a = self.reg.alloc;
        self.index.deinit(a);
        self.low.deinit(a);
        self.on_stack.deinit(a);
        self.stack.deinit(a);
        self.arena.deinit();
    }

    fn resolved(self: *Walk, v: Vertex) bool {
        return self.reg.entries[@backingInt(self.eq)].contains(v.key);
    }

    /// The vertex for the type at a member, alias or element position, if it
    /// is a named type or an anonymous collection.
    fn position(self: *Walk, out: *std.ArrayList(Vertex), tr: *const ir.TypeRef, dims: []const u64, label: []const u8) Allocator.Error!void {
        const a = self.reg.alloc;
        if (dims.len == 0) switch (tr.*) {
            .named => |td| return out.append(a, declVertex(td)),
            .sequence, .map => {},
            .base, .string, .wstring, .fixed_pt => return,
        };
        try out.append(a, .{ .key = anonKey(tr, dims), .node = .{ .anon = .{ .tr = tr, .dims = dims } }, .label = label });
    }

    fn sub(self: *Walk, label: []const u8, suffix: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(self.arena.allocator(), u8, &.{ label, suffix });
    }

    fn member(self: *Walk, label: []const u8, name: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(self.arena.allocator(), u8, &.{ label, ".", name });
    }

    fn edges(self: *Walk, v: Vertex, out: *std.ArrayList(Vertex)) Allocator.Error!void {
        switch (v.node) {
            .decl => |td| switch (td) {
                .struct_ => |s| {
                    if (s.base) |b| try out.append(self.reg.alloc, declVertex(b));
                    for (s.members) |*m| try self.position(out, &m.type_ref, m.dimensions, try self.member(v.label, m.name));
                },
                .union_ => |u| {
                    try self.position(out, &u.discriminant, &.{}, v.label);
                    for (u.cases) |*c| try self.position(out, &c.type_ref, c.dimensions, try self.member(v.label, c.name));
                },
                .typedef => |t| try self.position(out, &t.type_ref, t.dimensions, try self.sub(v.label, ".t")),
                .enum_, .bitmask, .bitset, .exception, .native, .interface => {},
            },
            .anon => |an| if (an.dims.len > 0) {
                try self.position(out, an.tr, &.{}, try self.sub(v.label, ".a"));
            } else switch (an.tr.*) {
                .sequence => |sq| try self.position(out, sq.element, &.{}, try self.sub(v.label, ".s")),
                .map => |m| {
                    try self.position(out, m.key, &.{}, try self.sub(v.label, ".k"));
                    try self.position(out, m.value, &.{}, try self.sub(v.label, ".v"));
                },
                else => unreachable,
            },
        }
    }

    /// Visit `v`; returns its low-link.
    fn visit(self: *Walk, v: Vertex) Error!u32 {
        const a = self.reg.alloc;
        const k = v.key;
        const my = self.next;
        self.next += 1;
        try self.index.put(a, k, my);
        try self.low.put(a, k, my);
        try self.stack.append(a, v);
        try self.on_stack.put(a, k, {});

        if (v.node == .decl) try check(self.reg, v.node.decl);

        var refs: std.ArrayList(Vertex) = .empty;
        defer refs.deinit(a);
        try self.edges(v, &refs);
        var self_loop = false;
        for (refs.items) |r| {
            if (r.key == k) self_loop = true;
            if (self.resolved(r)) continue;
            if (self.index.get(r.key)) |ri| {
                if (self.on_stack.contains(r.key)) {
                    const cur = self.low.get(k).?;
                    if (ri < cur) try self.low.put(a, k, ri);
                }
            } else {
                const rl = try self.visit(r);
                const cur = self.low.get(k).?;
                if (rl < cur) try self.low.put(a, k, rl);
            }
        }

        const low = self.low.get(k).?;
        if (low != my) return low;

        // `v` roots a component: everything above it on the stack.
        var start = self.stack.items.len;
        while (true) {
            start -= 1;
            _ = self.on_stack.remove(self.stack.items[start].key);
            if (self.stack.items[start].key == k) break;
        }
        const members = self.stack.items[start..];
        try finishComponent(self.reg, self.eq, members, members.len > 1 or self_loop);
        self.stack.shrinkRetainingCapacity(start);
        return low;
    }
};

fn finishComponent(reg: *Registry, eq: Equivalence, members: []Vertex, cyclic: bool) Error!void {
    const a = reg.alloc;
    const map = &reg.entries[@backingInt(eq)];
    if (!cyclic) {
        // An anonymous collection outside any cycle is a plain type.
        const td = switch (members[0].node) {
            .decl => |td| td,
            .anon => return,
        };
        const object = try encodeObject(reg, eq, td);
        errdefer a.free(object);
        var id: [15]u8 = undefined;
        id[0] = eq.kind();
        id[1..15].* = equivalenceHash(object);
        try map.put(a, members[0].key, .{ .ident = .{ .hash = id }, .object = object });
        return;
    }

    // 7.3.4.9.2 step 4b: order by sort label and identify each type by a
    // zero-hash component identifier while building the objects; then hash
    // the objects as one XCDR2 TypeObjectSeq (steps 4c-4e, a sequence of a
    // non-primitive type, so it has a DHEADER) and rebuild them with the
    // final identifiers, which is how they are published.
    std.mem.sort(Vertex, members, {}, struct {
        fn lessThan(_: void, l: Vertex, r: Vertex) bool {
            return std.mem.order(u8, l.label, r.label) == .lt;
        }
    }.lessThan);
    const length: i32 = std.math.cast(i32, members.len) orelse {
        // Fail on a named member: anonymous labels die with the walk.
        for (members) |m| if (m.node == .decl) return reg.fail(m.label, "", "too many mutually dependent types");
        unreachable; // every component has a named type
    };
    errdefer for (members) |m| {
        if (map.fetchRemove(m.key)) |kv| a.free(kv.value.object);
    };
    for (members, 0..) |m, i| {
        try map.put(a, m.key, .{
            .ident = .{ .scc = .{ .kind = eq.kind(), .hash = @splat(0), .length = length, .index = @intCast(i + 1) } },
            .object = &.{},
        });
    }
    var seq: Encoder = .{};
    defer seq.deinit(a);
    const dh = try seq.reserveDheader(a);
    try seq.writeU32(a, @intCast(members.len));
    for (members) |m| {
        const object = try encodeVertex(reg, eq, m);
        defer a.free(object);
        try seq.writePad(a, 4);
        try seq.writeBytes(a, object);
    }
    seq.patchDheader(dh);
    const hash = equivalenceHash(seq.buf.items);
    for (members) |m| map.getPtr(m.key).?.ident.scc.hash = hash;
    for (members) |m| map.getPtr(m.key).?.object = try encodeVertex(reg, eq, m);
}

fn encodeVertex(reg: *Registry, eq: Equivalence, v: Vertex) Error![]u8 {
    return switch (v.node) {
        .decl => |td| encodeObject(reg, eq, td),
        .anon => |an| encodeAnonymous(reg, eq, an),
    };
}

// ── Describability ───────────────────────────────────────────────────────────

const name_max = 256; // MemberName / QualifiedTypeName bound
const annotation_string_max = 128; // ANNOTATION_STR_VALUE_MAX_LEN
const verbatim_word_max = 32; // AppliedVerbatimAnnotation placement / language

/// Fail unless `td` itself can be described (its references are checked when
/// visited).
fn check(reg: *Registry, td: ir.TypeDecl) Error!void {
    const qn = ir.typeDeclQualifiedName(td);
    if (qn.len > name_max) return reg.fail(qn, "", "qualified name longer than 256 characters");
    switch (td) {
        .exception => return reg.fail(qn, "", "exceptions have no XTypes type"),
        .native => return reg.fail(qn, "", "native types have no XTypes type"),
        .interface => return reg.fail(qn, "", "interfaces have no XTypes type"),
        .struct_ => |s| {
            if (s.exception) return reg.fail(qn, "", "exceptions have no XTypes type");
            if (s.base) |b| if (b != .struct_) return reg.fail(qn, "", "base type is not a structure");
            try checkTypeAnnotations(reg, qn, s.annotations.raw);
            for (s.members) |m| try checkMember(reg, qn, m.name, m.type_ref, m.dimensions, m.annotations.raw);
        },
        .union_ => |u| {
            try checkTypeAnnotations(reg, qn, u.annotations.raw);
            try checkTypeRef(reg, qn, "discriminator", u.discriminant);
            for (u.cases) |c| {
                try checkMember(reg, qn, c.name, c.type_ref, c.dimensions, c.annotations.raw);
                for (c.labels) |l| if (l != .default and std.math.cast(i32, labelValue(l, u.discriminant)) == null)
                    return reg.fail(qn, c.name, "case label outside the 32-bit range XTypes 1.3 can describe");
            }
        },
        .enum_ => |e| {
            try checkTypeAnnotations(reg, qn, e.annotations.raw);
            for (e.enumerators) |en| {
                if (en.name.len > name_max) return reg.fail(qn, en.name, "name longer than 256 characters");
                if (en.value > std.math.maxInt(i32)) return reg.fail(qn, en.name, "literal value outside the 32-bit range");
            }
        },
        .bitmask => |b| {
            try checkTypeAnnotations(reg, qn, b.annotations.raw);
            for (b.bits) |bit| if (bit.name.len > name_max) return reg.fail(qn, bit.name, "name longer than 256 characters");
        },
        .bitset => |b| {
            if (b.base != null) return reg.fail(qn, "", "bitset inheritance has no XTypes 1.3 representation");
            try checkTypeAnnotations(reg, qn, b.raw);
            var position: u32 = 0; // CommonBitfield.position is a u16
            for (b.fields) |f| {
                if (f.names.len == 0) position += f.bits;
                for (f.names) |n| {
                    if (n.len > name_max) return reg.fail(qn, n, "name longer than 256 characters");
                    if (position > std.math.maxInt(u16)) return reg.fail(qn, n, "bit position beyond the 16-bit range XTypes 1.3 can describe");
                    position += f.bits;
                }
            }
        },
        .typedef => |t| {
            try checkTypeAnnotations(reg, qn, t.raw);
            try checkMember(reg, qn, "", t.type_ref, t.dimensions, t.raw);
        },
    }
}

fn checkMember(reg: *Registry, qn: []const u8, name: []const u8, tr: ir.TypeRef, dims: []const u64, raw: []const ir.RawAnnotation) Error!void {
    if (name.len > name_max) return reg.fail(qn, name, "name longer than 256 characters");
    for (dims) |d| if (d == 0 or d > std.math.maxInt(u32)) return reg.fail(qn, name, "array dimension outside 1..2^32-1");
    try checkTypeRef(reg, qn, name, tr);
    const b = builtinMember(raw, tr);
    inline for (.{ b.min, b.max }) |v| if (v) |value| if (!annotationValueDescribable(value))
        return reg.fail(qn, name, "@min/@max/@range value an XTypes 1.3 annotation value cannot hold");
}

fn checkTypeAnnotations(reg: *Registry, qn: []const u8, raw: []const ir.RawAnnotation) Error!void {
    if (verbatimOf(raw)) |v| {
        if (v.placement.len > verbatim_word_max or v.language.len > verbatim_word_max)
            return reg.fail(qn, "", "@verbatim placement or language longer than 32 characters");
    }
}

fn checkTypeRef(reg: *Registry, qn: []const u8, name: []const u8, tr: ir.TypeRef) Error!void {
    switch (tr) {
        .base => |b| switch (b) {
            .any => return reg.fail(qn, name, "'any' has no XTypes type"),
            .object => return reg.fail(qn, name, "'Object' has no XTypes type"),
            .value_base => return reg.fail(qn, name, "'ValueBase' has no XTypes type"),
            else => {},
        },
        .fixed_pt => return reg.fail(qn, name, "fixed-point types have no XTypes 1.3 type"),
        .string, .wstring => |bound| if (bound) |n| if (n > std.math.maxInt(u32)) return reg.fail(qn, name, "bound above 2^32-1"),
        .sequence => |s| {
            if (s.bound) |n| if (n > std.math.maxInt(u32)) return reg.fail(qn, name, "bound above 2^32-1");
            try checkTypeRef(reg, qn, name, s.element.*);
        },
        .map => |m| {
            if (m.bound) |n| if (n > std.math.maxInt(u32)) return reg.fail(qn, name, "bound above 2^32-1");
            try checkTypeRef(reg, qn, name, m.key.*);
            try checkTypeRef(reg, qn, name, m.value.*);
        },
        .named => {},
    }
}

// ── Annotations carried by complete TypeObjects ──────────────────────────────

/// A `@min` / `@max` value: an IDL value, or an enumerator of the member's
/// enumerated type (AnnotationParameterValue's TK_ENUM arm holds its value).
const AnnValue = union(enum) {
    value: ir.AnnotationParamValue,
    enumerated: i32,
};

const BuiltinMember = struct {
    unit: ?[]const u8 = null,
    min: ?AnnValue = null,
    max: ?AnnValue = null,
    hash_id: ?[]const u8 = null,

    fn present(self: BuiltinMember) bool {
        return self.unit != null or self.min != null or self.max != null or self.hash_id != null;
    }
};

fn param(a: ir.RawAnnotation, name: []const u8, position: usize) ?ir.AnnotationParamValue {
    for (a.params) |p| if (p.name) |n| if (std.ascii.eqlIgnoreCase(n, name)) return p.value;
    var i: usize = 0;
    for (a.params) |p| if (p.name == null) {
        if (i == position) return p.value;
        i += 1;
    };
    return null;
}

/// The built-in member annotations in `raw`, for a member of type `tr`.
fn builtinMember(raw: []const ir.RawAnnotation, tr: ir.TypeRef) BuiltinMember {
    var b: BuiltinMember = .{};
    for (raw) |a| {
        if (std.ascii.eqlIgnoreCase(a.name, "unit")) {
            if (param(a, "value", 0)) |v| if (v == .string) {
                b.unit = v.string;
            };
        } else if (std.ascii.eqlIgnoreCase(a.name, "min")) {
            if (param(a, "value", 0)) |v| b.min = annValue(v, tr);
        } else if (std.ascii.eqlIgnoreCase(a.name, "max")) {
            if (param(a, "value", 0)) |v| b.max = annValue(v, tr);
        } else if (std.ascii.eqlIgnoreCase(a.name, "range")) {
            if (param(a, "min", 0)) |v| b.min = annValue(v, tr);
            if (param(a, "max", 1)) |v| b.max = annValue(v, tr);
        }
    }
    return b;
}

/// A name that is an enumerator of `tr`'s enumerated type (through aliases and
/// sequence elements, as array dimensions already step to the element) becomes
/// that enumerator's value; anything else stays as written.
fn annValue(v: ir.AnnotationParamValue, tr: ir.TypeRef) AnnValue {
    if (v != .scoped_name) return .{ .value = v };
    var cur = tr;
    while (true) switch (cur) {
        .sequence => |sq| cur = sq.element.*,
        .named => |td| switch (td) {
            .typedef => |t| cur = t.type_ref,
            .enum_ => |e| {
                for (e.enumerators) |en| if (std.mem.eql(u8, en.name, v.scoped_name)) {
                    if (std.math.cast(i32, en.value)) |n| return .{ .enumerated = n };
                };
                break;
            },
            else => break,
        },
        else => break,
    };
    return .{ .value = v };
}

fn hasRaw(raw: []const ir.RawAnnotation, name: []const u8) bool {
    for (raw) |a| if (std.ascii.eqlIgnoreCase(a.name, name)) return true;
    return false;
}

fn annotationValueDescribable(av: AnnValue) bool {
    const v = switch (av) {
        .enumerated => return true,
        .value => |v| v,
    };
    return switch (v) {
        .integer => |i| i >= std.math.minInt(i64) and i <= std.math.maxInt(u64),
        .float, .long_float, .boolean, .character => true,
        .wide_character => |c| c <= 0xFFFF and (c < 0xD800 or c > 0xDFFF), // a BMP code point
        .string => |s| s.len <= annotation_string_max,
        .wide_string => |s| utf16Len(s) != null and utf16Len(s).? <= annotation_string_max,
        // A name left over is not an enumerator of the member's type.
        .fixed_pt, .scoped_name => false,
    };
}

/// UTF-16 code units of a string of code points; null if one is invalid.
fn utf16Len(s: []const u32) ?usize {
    var n: usize = 0;
    for (s) |cp| {
        if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
        n += if (cp > 0xFFFF) 2 else 1;
    }
    return n;
}

const Verbatim = struct { placement: []const u8, language: []const u8, text: []const u8 };

/// The first `@verbatim` (1.3 has room for one per type).
fn verbatimOf(raw: []const ir.RawAnnotation) ?Verbatim {
    for (raw) |a| {
        if (!std.ascii.eqlIgnoreCase(a.name, "verbatim")) continue;
        var v: Verbatim = .{ .placement = "BEFORE_DECLARATION", .language = "*", .text = "" };
        if (param(a, "language", 0)) |p| v.language = textOf(p) orelse v.language;
        if (param(a, "placement", 1)) |p| v.placement = textOf(p) orelse v.placement;
        if (param(a, "text", 2)) |p| v.text = textOf(p) orelse v.text;
        return v;
    }
    return null;
}

fn textOf(v: ir.AnnotationParamValue) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .scoped_name => |s| if (std.mem.lastIndexOf(u8, s, "::")) |i| s[i + 2 ..] else s,
        else => null,
    };
}

/// The TRY_CONSTRUCT bits of a `@try_construct` kind.
fn tryConstructFlags(kind: ir.TryConstruct) u16 {
    return switch (kind) {
        .discard => x.TRY_CONSTRUCT1,
        .use_default => x.TRY_CONSTRUCT2,
        .trim => x.TRY_CONSTRUCT1 | x.TRY_CONSTRUCT2,
    };
}

// ── TypeIdentifiers ───────────────────────────────────────────────────────────

/// Whether `tr`'s TypeIdentifier fully describes it (no TypeObject needed).
pub fn fullyDescriptive(tr: ir.TypeRef) bool {
    return switch (tr) {
        .base, .string, .wstring => true,
        .sequence => |s| fullyDescriptive(s.element.*),
        .map => |m| fullyDescriptive(m.key.*) and fullyDescriptive(m.value.*),
        .named, .fixed_pt => false,
    };
}

fn baseKind(b: ast.BaseTypeSpec) u8 {
    return switch (b) {
        .boolean => x.TK_BOOLEAN,
        // IDL `octet` is the XTypes Byte type; only `uint8` is TK_UINT8.
        .octet => x.TK_BYTE,
        .uint8 => x.TK_UINT8,
        .char => x.TK_CHAR8,
        .wchar => x.TK_CHAR16,
        .int8 => x.TK_INT8,
        .short, .int16 => x.TK_INT16,
        .long, .int32 => x.TK_INT32,
        .long_long, .int64 => x.TK_INT64,
        .unsigned_short, .uint16 => x.TK_UINT16,
        .unsigned_long, .uint32 => x.TK_UINT32,
        .unsigned_long_long, .uint64 => x.TK_UINT64,
        .float => x.TK_FLOAT32,
        .double => x.TK_FLOAT64,
        .long_double => x.TK_FLOAT128,
        .any, .object, .value_base => unreachable, // rejected by check()
    };
}

/// Write the TypeIdentifier of `tr` (an array of it when `dims` is not empty).
/// An anonymous collection that is part of a cycle has a component identifier.
fn writeTypeId(reg: *Registry, enc: *Encoder, eq: Equivalence, tr: *const ir.TypeRef, dims: []const u64) Allocator.Error!void {
    const a = reg.alloc;
    if (dims.len > 0 or tr.* == .sequence or tr.* == .map) {
        if (reg.entries[@backingInt(eq)].get(anonKey(tr, dims))) |e| return enc.writeIdent(a, e.ident);
    }
    if (dims.len > 0) {
        var small = true;
        for (dims) |d| small = small and d < 256;
        try enc.writeU8(a, if (small) x.TI_PLAIN_ARRAY_SMALL else x.TI_PLAIN_ARRAY_LARGE);
        try enc.writeU8(a, if (fullyDescriptive(tr.*)) x.EK_BOTH else eq.kind());
        try enc.writeU16(a, x.TRY_CONSTRUCT_DISCARD);
        try enc.writeU32(a, @intCast(dims.len));
        for (dims) |d| {
            if (small) try enc.writeU8(a, @intCast(d)) else try enc.writeU32(a, @intCast(d));
        }
        return writeTypeId(reg, enc, eq, tr, &.{});
    }
    switch (tr.*) {
        .base => |b| try enc.writeU8(a, baseKind(b)),
        .string, .wstring => |bound| {
            const wide = tr.* == .wstring;
            const n = bound orelse 0;
            if (n < 256) {
                try enc.writeU8(a, if (wide) x.TI_STRING16_SMALL else x.TI_STRING8_SMALL);
                try enc.writeU8(a, @intCast(n));
            } else {
                try enc.writeU8(a, if (wide) x.TI_STRING16_LARGE else x.TI_STRING8_LARGE);
                try enc.writeU32(a, @intCast(n));
            }
        },
        .sequence => |s| {
            const n = s.bound orelse 0;
            try enc.writeU8(a, if (n < 256) x.TI_PLAIN_SEQUENCE_SMALL else x.TI_PLAIN_SEQUENCE_LARGE);
            try enc.writeU8(a, if (fullyDescriptive(s.element.*)) x.EK_BOTH else eq.kind());
            try enc.writeU16(a, tryConstructFlags(s.element_try_construct));
            if (n < 256) try enc.writeU8(a, @intCast(n)) else try enc.writeU32(a, @intCast(n));
            try writeTypeId(reg, enc, eq, s.element, &.{});
        },
        .map => |m| {
            const n = m.bound orelse 0;
            try enc.writeU8(a, if (n < 256) x.TI_PLAIN_MAP_SMALL else x.TI_PLAIN_MAP_LARGE);
            try enc.writeU8(a, if (fullyDescriptive(tr.*)) x.EK_BOTH else eq.kind());
            try enc.writeU16(a, tryConstructFlags(m.value_try_construct));
            if (n < 256) try enc.writeU8(a, @intCast(n)) else try enc.writeU32(a, @intCast(n));
            try writeTypeId(reg, enc, eq, m.value, &.{});
            try enc.writeU16(a, tryConstructFlags(m.key_try_construct));
            try writeTypeId(reg, enc, eq, m.key, &.{});
        },
        .named => |td| try enc.writeIdent(a, reg.entryOf(eq, td).ident),
        .fixed_pt => unreachable, // rejected by check()
    }
}

// ── TypeObjects ──────────────────────────────────────────────────────────────

/// The XCDR2 LE TypeObject of `td`, starting with its DHEADER. Every type it
/// refers to must already have an entry. Caller owns the bytes.
fn encodeObject(reg: *Registry, eq: Equivalence, td: ir.TypeDecl) Error![]u8 {
    const a = reg.alloc;
    var enc: Encoder = .{};
    errdefer enc.deinit(a);
    const to = try enc.reserveDheader(a); // TypeObject is @appendable
    try enc.writeU8(a, eq.kind());
    switch (td) {
        .struct_ => |s| try writeStruct(reg, &enc, eq, s),
        .union_ => |u| try writeUnion(reg, &enc, eq, u),
        .enum_ => |e| try writeEnum(reg, &enc, eq, e),
        .bitmask => |b| try writeBitmask(reg, &enc, eq, b),
        .bitset => |b| try writeBitset(reg, &enc, eq, b),
        .typedef => |t| try writeAlias(reg, &enc, eq, t),
        .exception, .native, .interface => unreachable, // rejected by check()
    }
    enc.patchDheader(to);
    return enc.buf.toOwnedSlice(a);
}

/// The TypeObject of an anonymous collection in a cycle: a Minimal/Complete
/// SequenceType, MapType or ArrayType. Anonymous types have no name (1.4
/// 7.2.2.2.2), so the optional collection detail is absent and the array
/// detail, which is not optional, carries an empty name.
fn encodeAnonymous(reg: *Registry, eq: Equivalence, an: Anon) Error![]u8 {
    const a = reg.alloc;
    var enc: Encoder = .{};
    errdefer enc.deinit(a);
    const to = try enc.reserveDheader(a); // TypeObject is @appendable
    try enc.writeU8(a, eq.kind());
    if (an.dims.len > 0) {
        try enc.writeU8(a, x.TK_ARRAY);
        // CompleteArrayType is @appendable, MinimalArrayType @final.
        const body = if (eq == .complete) try enc.reserveDheader(a) else null;
        try enc.writeU16(a, 0); // CollectionTypeFlag: unused
        const header = try enc.reserveDheader(a); // array header is @appendable
        try enc.writeU32(a, @intCast(an.dims.len));
        for (an.dims) |d| try enc.writeU32(a, @intCast(d));
        if (eq == .complete) try writeTypeDetail(reg, &enc, "", &.{});
        enc.patchDheader(header);
        try writeElement(reg, &enc, eq, an.tr, .discard);
        if (body) |dh| enc.patchDheader(dh);
    } else {
        try enc.writeU8(a, if (an.tr.* == .map) x.TK_MAP else x.TK_SEQUENCE);
        try enc.writeU16(a, 0); // CollectionTypeFlag: unused
        const header = try enc.reserveDheader(a); // collection header is @appendable
        try enc.writeU32(a, @intCast(switch (an.tr.*) {
            .sequence => |sq| sq.bound orelse 0,
            .map => |m| m.bound orelse 0,
            else => unreachable,
        }));
        if (eq == .complete) try enc.writeU8(a, 0); // detail: absent for anonymous types
        enc.patchDheader(header);
        switch (an.tr.*) {
            .sequence => |sq| try writeElement(reg, &enc, eq, sq.element, sq.element_try_construct),
            .map => |m| {
                try writeElement(reg, &enc, eq, m.key, m.key_try_construct);
                try writeElement(reg, &enc, eq, m.value, m.value_try_construct);
            },
            else => unreachable,
        }
    }
    enc.patchDheader(to);
    return enc.buf.toOwnedSlice(a);
}

/// Minimal/CompleteCollectionElement (@appendable).
fn writeElement(reg: *Registry, enc: *Encoder, eq: Equivalence, tr: *const ir.TypeRef, try_construct: ir.TryConstruct) Allocator.Error!void {
    const a = reg.alloc;
    const dh = try enc.reserveDheader(a);
    try enc.writeU16(a, tryConstructFlags(try_construct)); // CollectionElementFlag
    try writeTypeId(reg, enc, eq, tr, &.{});
    if (eq == .complete) {
        try enc.writeU8(a, 0); // CompleteElementDetail.ann_builtin: absent
        try enc.writeU8(a, 0); // CompleteElementDetail.ann_custom: absent
    }
    enc.patchDheader(dh);
}

/// CompleteTypeDetail (@final).
fn writeTypeDetail(reg: *Registry, enc: *Encoder, name: []const u8, raw: []const ir.RawAnnotation) Allocator.Error!void {
    const a = reg.alloc;
    if (verbatimOf(raw)) |v| {
        try enc.writeU8(a, 1); // ann_builtin present
        const dh = try enc.reserveDheader(a); // AppliedBuiltinTypeAnnotations
        try enc.writeU8(a, 1); // verbatim present
        try enc.writeString(a, v.placement);
        try enc.writeString(a, v.language);
        try enc.writeString(a, v.text);
        enc.patchDheader(dh);
    } else try enc.writeU8(a, 0);
    try enc.writeU8(a, 0); // ann_custom absent
    try enc.writeString(a, name);
}

/// CompleteMemberDetail (@final).
fn writeMemberDetail(reg: *Registry, enc: *Encoder, name: []const u8, b: BuiltinMember) Allocator.Error!void {
    const a = reg.alloc;
    try enc.writeString(a, name);
    try writeBuiltinMember(reg, enc, b);
    try enc.writeU8(a, 0); // ann_custom absent
}

/// `@optional AppliedBuiltinMemberAnnotations ann_builtin`.
fn writeBuiltinMember(reg: *Registry, enc: *Encoder, b: BuiltinMember) Allocator.Error!void {
    const a = reg.alloc;
    if (!b.present()) return enc.writeU8(a, 0);
    try enc.writeU8(a, 1);
    const dh = try enc.reserveDheader(a); // @appendable
    if (b.unit) |s| {
        try enc.writeU8(a, 1);
        try enc.writeString(a, s);
    } else try enc.writeU8(a, 0);
    inline for (.{ b.min, b.max }) |v| {
        if (v) |value| {
            try enc.writeU8(a, 1);
            try writeAnnotationValue(reg, enc, value);
        } else try enc.writeU8(a, 0);
    }
    if (b.hash_id) |s| {
        try enc.writeU8(a, 1);
        try enc.writeString(a, s);
    } else try enc.writeU8(a, 0);
    enc.patchDheader(dh);
}

/// AnnotationParameterValue (@final union): the literal's own kind.
fn writeAnnotationValue(reg: *Registry, enc: *Encoder, av: AnnValue) Allocator.Error!void {
    const a = reg.alloc;
    const v = switch (av) {
        .enumerated => |n| {
            try enc.writeU8(a, x.TK_ENUM);
            return enc.writeU32(a, @bitCast(n));
        },
        .value => |v| v,
    };
    switch (v) {
        .integer => |i| if (std.math.cast(i32, i)) |n| {
            try enc.writeU8(a, x.TK_INT32);
            try enc.writeU32(a, @bitCast(n));
        } else if (std.math.cast(i64, i)) |n| {
            try enc.writeU8(a, x.TK_INT64);
            try enc.writeU64(a, @bitCast(n));
        } else {
            try enc.writeU8(a, x.TK_UINT64);
            try enc.writeU64(a, @intCast(i));
        },
        .float => |f| {
            try enc.writeU8(a, x.TK_FLOAT64);
            try enc.writeU64(a, @bitCast(f));
        },
        .long_float => |f| {
            try enc.writeU8(a, x.TK_FLOAT128);
            try enc.writePad(a, 4);
            var b: [16]u8 = undefined;
            std.mem.writeInt(u128, &b, @bitCast(f), .little);
            try enc.writeBytes(a, &b);
        },
        .boolean => |b| {
            try enc.writeU8(a, x.TK_BOOLEAN);
            try enc.writeU8(a, @intFromBool(b));
        },
        .character => |c| {
            try enc.writeU8(a, x.TK_CHAR8);
            try enc.writeU8(a, c);
        },
        .wide_character => |c| {
            try enc.writeU8(a, x.TK_CHAR16);
            try enc.writeU16(a, @intCast(c));
        },
        .string => |s| {
            try enc.writeU8(a, x.TK_STRING8);
            try enc.writeString(a, s);
        },
        .wide_string => |s| {
            // XCDR2 wstring: byte length, UTF-16 code units, no terminator.
            try enc.writeU8(a, x.TK_STRING16);
            try enc.writeU32(a, @intCast(2 * utf16Len(s).?));
            for (s) |cp| {
                if (cp > 0xFFFF) {
                    try enc.writeU16(a, @intCast(0xD800 + ((cp - 0x10000) >> 10)));
                    try enc.writeU16(a, @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)));
                } else try enc.writeU16(a, @intCast(cp));
            }
        },
        .fixed_pt, .scoped_name => unreachable, // rejected by check()
    }
}

fn typeFlags(ext: ir.Extensibility) u16 {
    return switch (ext) {
        .final => x.IS_FINAL,
        .appendable => x.IS_APPENDABLE,
        .mutable => x.IS_MUTABLE,
    };
}

fn memberFlags(ann: ir.MemberAnnotations) u16 {
    var flags = tryConstructFlags(ann.try_construct);
    if (ann.is_external) flags |= x.IS_EXTERNAL;
    if (ann.is_optional) flags |= x.IS_OPTIONAL;
    // Explicit @must_understand only: 1.3 keeps IS_KEY separate (Annex B).
    if (ann.must_understand) flags |= x.IS_MUST_UNDERSTAND;
    if (ann.is_key) flags |= x.IS_KEY;
    return flags;
}

fn baseMemberCount(base: ?ir.TypeDecl) usize {
    const b = base orelse return 0;
    return switch (b) {
        .struct_ => |s| baseMemberCount(s.base) + s.members.len,
        else => 0,
    };
}

fn writeStruct(reg: *Registry, enc: *Encoder, eq: Equivalence, s: *const ir.Struct) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_STRUCTURE);
    var flags = typeFlags(s.annotations.extensibility);
    if (s.annotations.is_nested) flags |= x.IS_NESTED;
    if (s.annotations.autoid == .hash) flags |= x.IS_AUTOID_HASH;
    try enc.writeU16(a, flags);

    const header = try enc.reserveDheader(a); // Struct header is @appendable
    if (s.base) |b| try enc.writeIdent(a, reg.entryOf(eq, b).ident) else try enc.writeU8(a, x.TK_NONE);
    if (eq == .complete) try writeTypeDetail(reg, enc, s.qualified_name, s.annotations.raw);
    enc.patchDheader(header);

    // Members in declaration order (member_index), minimal ones too:
    // 7.3.4.5 is normative over Annex B's "ordered by member_id" comment.
    const first = baseMemberCount(s.base);
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(s.members.len));
    for (s.members, 0..) |*m, i| {
        const dh = try enc.reserveDheader(a); // Struct member is @appendable
        try enc.writeU32(a, m.annotations.memberId(@intCast(first + i)));
        try enc.writeU16(a, memberFlags(m.annotations));
        try writeTypeId(reg, enc, eq, &m.type_ref, m.dimensions);
        if (eq == .complete) {
            var b = builtinMember(m.annotations.raw, m.type_ref);
            b.hash_id = m.annotations.hash_id;
            try writeMemberDetail(reg, enc, m.name, b);
        } else try enc.writeBytes(a, &nameHash(m.name));
        enc.patchDheader(dh);
    }
    enc.patchDheader(seq);
}

fn labelValue(label: ir.UnionLabel, discriminant: ir.TypeRef) i128 {
    return switch (label) {
        .integer => |v| v,
        .boolean => |v| @intFromBool(v),
        .enumerator => |name| switch (ir.resolveAlias(discriminant)) {
            .named => |td| switch (td) {
                .enum_ => |e| for (e.enumerators) |en| {
                    if (std.mem.eql(u8, en.name, name)) break @intCast(en.value);
                } else 0,
                else => 0,
            },
            else => 0,
        },
        .default => 0,
    };
}

fn writeUnion(reg: *Registry, enc: *Encoder, eq: Equivalence, u: *const ir.Union) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_UNION);
    var flags = typeFlags(u.annotations.extensibility);
    if (u.annotations.is_nested) flags |= x.IS_NESTED;
    try enc.writeU16(a, flags);

    const header = try enc.reserveDheader(a); // Union header is @appendable
    if (eq == .complete) try writeTypeDetail(reg, enc, u.qualified_name, u.annotations.raw);
    enc.patchDheader(header);

    const disc = try enc.reserveDheader(a); // Discriminator member is @appendable
    // The discriminator is always understood (7.2.2.4.4.4.6).
    try enc.writeU16(a, tryConstructFlags(u.discriminant_try_construct) | x.IS_MUST_UNDERSTAND);
    try writeTypeId(reg, enc, eq, &u.discriminant, &.{});
    if (eq == .complete) {
        try enc.writeU8(a, 0); // ann_builtin absent
        try enc.writeU8(a, 0); // ann_custom absent
    }
    enc.patchDheader(disc);

    var labels: std.ArrayList(i32) = .empty;
    defer labels.deinit(a);
    // Cases in declaration order (7.3.4.5), as for structs.
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(u.cases.len));
    for (u.cases, 0..) |*c, i| {
        const dh = try enc.reserveDheader(a); // Union member is @appendable
        // The discriminator is member 0; cases default to index + 1.
        try enc.writeU32(a, c.annotations.memberId(@intCast(i + 1)));
        labels.clearRetainingCapacity();
        // The builder marks a default arm with a `.default` label; hand-built
        // IR may leave its labels empty.
        var is_default = c.labels.len == 0;
        for (c.labels) |l| {
            if (l == .default) is_default = true else try labels.append(a, @intCast(labelValue(l, u.discriminant)));
        }
        var case_flags = tryConstructFlags(c.annotations.try_construct);
        if (c.annotations.is_external) case_flags |= x.IS_EXTERNAL;
        if (is_default) case_flags |= x.IS_DEFAULT;
        try enc.writeU16(a, case_flags);
        try writeTypeId(reg, enc, eq, &c.type_ref, c.dimensions);
        std.mem.sort(i32, labels.items, {}, std.sort.asc(i32));
        try enc.writeU32(a, @intCast(labels.items.len));
        for (labels.items) |v| try enc.writeU32(a, @bitCast(v));
        if (eq == .complete) {
            var b = builtinMember(c.annotations.raw, c.type_ref);
            b.hash_id = c.annotations.hash_id;
            try writeMemberDetail(reg, enc, c.name, b);
        } else try enc.writeBytes(a, &nameHash(c.name));
        enc.patchDheader(dh);
    }
    enc.patchDheader(seq);
}

/// The enumerator annotated `@default_literal`, else the first declared one.
fn defaultLiteral(e: *const ir.Enum) []const u8 {
    return if (e.defaultEnumerator()) |en| en.name else "";
}

/// Minimal or complete enumerated header (@appendable).
fn writeEnumHeader(reg: *Registry, enc: *Encoder, eq: Equivalence, bit_bound: u16, name: []const u8, raw: []const ir.RawAnnotation) Allocator.Error!void {
    const dh = try enc.reserveDheader(reg.alloc);
    try enc.writeU16(reg.alloc, bit_bound);
    if (eq == .complete) try writeTypeDetail(reg, enc, name, raw);
    enc.patchDheader(dh);
}

fn writeEnum(reg: *Registry, enc: *Encoder, eq: Equivalence, e: *const ir.Enum) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_ENUM);
    try enc.writeU16(a, typeFlags(e.annotations.extensibility));
    try writeEnumHeader(reg, enc, eq, e.annotations.bit_bound orelse 32, e.qualified_name, e.annotations.raw);

    const sorted = try a.dupe(ir.Enumerator, e.enumerators);
    defer a.free(sorted);
    std.mem.sort(ir.Enumerator, sorted, {}, struct {
        fn lessThan(_: void, l: ir.Enumerator, r: ir.Enumerator) bool {
            return l.value < r.value;
        }
    }.lessThan);
    const default = defaultLiteral(e);
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(sorted.len));
    for (sorted) |en| {
        const dh = try enc.reserveDheader(a); // Literal is @appendable
        const common = try enc.reserveDheader(a); // CommonEnumeratedLiteral is @appendable
        try enc.writeU32(a, @intCast(en.value));
        try enc.writeU16(a, if (std.mem.eql(u8, en.name, default)) x.IS_DEFAULT else 0);
        enc.patchDheader(common);
        if (eq == .complete) try writeMemberDetail(reg, enc, en.name, .{}) else try enc.writeBytes(a, &nameHash(en.name));
        enc.patchDheader(dh);
    }
    enc.patchDheader(seq);
}

fn writeBitmask(reg: *Registry, enc: *Encoder, eq: Equivalence, b: *const ir.Bitmask) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_BITMASK);
    const body = try enc.reserveDheader(a); // Bitmask type is @appendable
    try enc.writeU16(a, typeFlags(b.annotations.extensibility));
    try writeEnumHeader(reg, enc, eq, b.annotations.bit_bound orelse 32, b.qualified_name, b.annotations.raw);
    // Annex B: a BitflagSeq is ordered by Bitflag.position.
    const sorted = try a.dupe(ir.BitmaskBit, b.bits);
    defer a.free(sorted);
    std.mem.sort(ir.BitmaskBit, sorted, {}, struct {
        fn lessThan(_: void, l: ir.BitmaskBit, r: ir.BitmaskBit) bool {
            return l.position < r.position;
        }
    }.lessThan);
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(sorted.len));
    for (sorted) |bit| {
        const dh = try enc.reserveDheader(a); // Bitflag is @appendable
        try enc.writeU16(a, bit.position);
        try enc.writeU16(a, 0); // BitflagFlag: unused
        if (eq == .complete) try writeMemberDetail(reg, enc, bit.name, .{}) else try enc.writeBytes(a, &nameHash(bit.name));
        enc.patchDheader(dh);
    }
    enc.patchDheader(seq);
    enc.patchDheader(body);
}

/// IDL 4.2 7.4.13.4.3.3: an untyped bitfield is held in the smallest type
/// that fits it.
fn holderKind(f: ir.BitsetField) u8 {
    if (f.type_ref) |tr| switch (tr) {
        .base => |b| return baseKind(b),
        else => {},
    };
    return if (f.bits <= 1) x.TK_BOOLEAN else if (f.bits <= 8) x.TK_BYTE else if (f.bits <= 16) x.TK_UINT16 else if (f.bits <= 32) x.TK_UINT32 else x.TK_UINT64;
}

fn writeBitset(reg: *Registry, enc: *Encoder, eq: Equivalence, b: *const ir.Bitset) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_BITSET);
    const body = try enc.reserveDheader(a); // Bitset type is @appendable
    try enc.writeU16(a, 0); // BitsetTypeFlag: unused
    const header = try enc.reserveDheader(a);
    if (eq == .complete) try writeTypeDetail(reg, enc, b.qualified_name, b.raw);
    enc.patchDheader(header);

    var count: usize = 0;
    for (b.fields) |f| count += f.names.len;
    const seq = try enc.reserveDheader(a);
    try enc.writeU32(a, @intCast(count));
    var position: u32 = 0; // written as u16; check() bounds named positions
    for (b.fields) |f| {
        // Each name is its own field; an unnamed one only reserves bits.
        if (f.names.len == 0) position += f.bits;
        for (f.names) |name| {
            const dh = try enc.reserveDheader(a); // Bitfield is @appendable
            try enc.writeU16(a, @intCast(position));
            try enc.writeU16(a, 0); // BitsetMemberFlag: unused
            try enc.writeU8(a, f.bits);
            try enc.writeU8(a, holderKind(f));
            if (eq == .complete) try writeMemberDetail(reg, enc, name, .{}) else try enc.writeBytes(a, &nameHash(name));
            enc.patchDheader(dh);
            position += f.bits;
        }
    }
    enc.patchDheader(seq);
    enc.patchDheader(body);
}

fn writeAlias(reg: *Registry, enc: *Encoder, eq: Equivalence, t: *const ir.Typedef) Error!void {
    const a = reg.alloc;
    try enc.writeU8(a, x.TK_ALIAS);
    try enc.writeU16(a, 0); // AliasTypeFlag: unused
    const header = try enc.reserveDheader(a);
    if (eq == .complete) try writeTypeDetail(reg, enc, t.qualified_name, t.raw);
    enc.patchDheader(header);
    const body = try enc.reserveDheader(a);
    try enc.writeU16(a, 0); // AliasMemberFlag: unused
    try writeTypeId(reg, enc, eq, &t.type_ref, t.dimensions);
    if (eq == .complete) {
        try writeBuiltinMember(reg, enc, builtinMember(t.raw, t.type_ref));
        try enc.writeU8(a, 0); // ann_custom absent
    }
    enc.patchDheader(body);
}

// ── XCDR2 little-endian encoder ──────────────────────────────────────────────
//
// XCDR2 aligns to at most 4 bytes, measured from the start of the stream.
// TypeObjects are written from position 0 and only ever embedded at 4-aligned
// positions, so their bytes do not depend on where they are embedded.

const Encoder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *Encoder, alloc: Allocator) void {
        self.buf.deinit(alloc);
    }

    fn writePad(self: *Encoder, alloc: Allocator, boundary: usize) Allocator.Error!void {
        const rem = self.buf.items.len % boundary;
        if (rem != 0) try self.buf.appendNTimes(alloc, 0, boundary - rem);
    }

    fn writeU8(self: *Encoder, alloc: Allocator, v: u8) Allocator.Error!void {
        try self.buf.append(alloc, v);
    }

    fn writeU16(self: *Encoder, alloc: Allocator, v: u16) Allocator.Error!void {
        try self.writePad(alloc, 2);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    fn writeU32(self: *Encoder, alloc: Allocator, v: u32) Allocator.Error!void {
        try self.writePad(alloc, 4);
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    fn writeU64(self: *Encoder, alloc: Allocator, v: u64) Allocator.Error!void {
        try self.writePad(alloc, 4);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    fn writeBytes(self: *Encoder, alloc: Allocator, bytes: []const u8) Allocator.Error!void {
        try self.buf.appendSlice(alloc, bytes);
    }

    /// CDR string: length including the terminator, bytes, NUL.
    fn writeString(self: *Encoder, alloc: Allocator, s: []const u8) Allocator.Error!void {
        try self.writeU32(alloc, @intCast(s.len + 1));
        try self.buf.appendSlice(alloc, s);
        try self.buf.append(alloc, 0);
    }

    /// Reserve a DHEADER; returns its offset for `patchDheader`.
    fn reserveDheader(self: *Encoder, alloc: Allocator) Allocator.Error!usize {
        try self.writePad(alloc, 4);
        const off = self.buf.items.len;
        try self.buf.appendNTimes(alloc, 0, 4);
        return off;
    }

    fn patchDheader(self: *Encoder, off: usize) void {
        const len: u32 = @intCast(self.buf.items.len - off - 4);
        std.mem.writeInt(u32, self.buf.items[off..][0..4], len, .little);
    }

    fn writeIdent(self: *Encoder, alloc: Allocator, id: Ident) Allocator.Error!void {
        switch (id) {
            .hash => |h| try self.writeBytes(alloc, &h),
            .scc => |s| {
                try self.writeU8(alloc, x.TI_STRONGLY_CONNECTED_COMPONENT);
                const dh = try self.reserveDheader(alloc); // StronglyConnectedComponentId is @appendable
                try self.writeU8(alloc, s.kind);
                try self.writeBytes(alloc, &s.hash);
                try self.writeU32(alloc, @bitCast(s.length));
                try self.writeU32(alloc, @bitCast(s.index));
                self.patchDheader(dh);
            },
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic = @import("../semantic/root.zig");

fn buildSpec(alloc: Allocator, source: []const u8) !ir.Spec {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    try testing.expectEqual(@as(usize, 0), az.diagnostics.items.len);
    return ir.build(alloc, &spec, az.global_scope, &.{});
}

fn collectDecls(alloc: Allocator, items: []const ir.ModuleItem, out: *std.ArrayList(ir.TypeDecl)) !void {
    for (items) |item| switch (item) {
        .module => |m| try collectDecls(alloc, m.items, out),
        .type_decl => |td| try out.append(alloc, td),
        .const_ => {},
    };
}

fn findDecl(decls: []const ir.TypeDecl, name: []const u8) ?ir.TypeDecl {
    for (decls) |td| if (std.mem.eql(u8, ir.typeDeclQualifiedName(td), name)) return td;
    return null;
}

/// Metadata of struct `name` declared in IDL `source`; the bytes backend
/// tests expect. Caller frees with `Metadata.deinit`.
pub fn testMetadata(alloc: Allocator, source: []const u8, name: []const u8) !Metadata {
    var spec = try buildSpec(alloc, source);
    defer spec.deinit();
    var decls: std.ArrayList(ir.TypeDecl) = .empty;
    defer decls.deinit(alloc);
    try collectDecls(alloc, spec.items, &decls);
    return (try structMetadata(alloc, findDecl(decls.items, name).?.struct_)).?;
}

/// Every reference pair and root identifier must match ours exactly.
fn expectReference(idl: []const u8, vectors: []const u8, want_infos: usize) !void {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc, idl);
    defer spec.deinit();
    var decls: std.ArrayList(ir.TypeDecl) = .empty;
    defer decls.deinit(alloc);
    try collectDecls(alloc, spec.items, &decls);

    var reg = Registry.init(alloc);
    defer reg.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    for (decls.items) |td| {
        inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq| _ = try reg.get(eq, td);
    }
    // Every entry, including anonymous collections in components.
    var ours: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (&reg.entries) |*map| {
        var it = map.valueIterator();
        while (it.next()) |e| {
            const id = try e.ident.bytes(aa);
            try ours.put(aa, try std.fmt.allocPrint(aa, "{x}", .{id}), try std.fmt.allocPrint(aa, "{x}", .{e.object}));
        }
    }

    var pairs: usize = 0;
    var infos: usize = 0;
    var failures: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const tag = f.next().?;
        if (std.mem.eql(u8, tag, "pair")) {
            const id = f.next().?;
            const object = f.next().?;
            const got = ours.get(id) orelse {
                std.debug.print("no type has identifier {s}\n", .{id});
                failures += 1;
                continue;
            };
            if (!std.mem.eql(u8, got, object)) {
                std.debug.print("identifier {s}\n  want {s}\n  got  {s}\n", .{ id, object, got });
                failures += 1;
            }
            pairs += 1;
        } else if (std.mem.eql(u8, tag, "root")) {
            const name = f.next().?;
            const td = findDecl(decls.items, name) orelse return error.TestUnexpectedResult;
            inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq| {
                const want = f.next().?;
                const id = try (try reg.get(eq, td)).ident.bytes(aa);
                const got = try std.fmt.allocPrint(aa, "{x}", .{id});
                if (!std.mem.eql(u8, want, got)) {
                    std.debug.print("{s} {t} identifier\n  want {s}\n  got  {s}\n", .{ name, eq, want, got });
                    failures += 1;
                }
            }
        } else if (std.mem.eql(u8, tag, "typeinfo")) {
            const name = f.next().?;
            const want = f.next().?;
            const td = findDecl(decls.items, name) orelse return error.TestUnexpectedResult;
            const md = try reg.metadata(td);
            defer md.deinit(alloc);
            const got = try std.fmt.allocPrint(aa, "{x}", .{md.type_information});
            if (!std.mem.eql(u8, want, got)) {
                std.debug.print("{s} TypeInformation\n  want {s}\n  got  {s}\n", .{ name, want, got });
                failures += 1;
            }
            infos += 1;
        }
    }
    if (failures > 0) for (decls.items) |td| {
        inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq| {
            const e = try reg.get(eq, td);
            std.debug.print("OURS {s} {t} {x} {x}\n", .{ ir.typeDeclQualifiedName(td), eq, try e.ident.bytes(aa), e.object });
        }
    };
    try testing.expectEqual(@as(usize, 0), failures);
    try testing.expect(pairs > 0);
    try testing.expectEqual(want_infos, infos);
}

test "xtypes: TypeObjects match reference implementation A" {
    try expectReference(@embedFile("testdata/typeobjects.idl"), @embedFile("testdata/reference_a.txt"), 10);
}

test "xtypes: TypeObjects match reference implementation B" {
    // That implementation builds TypeInformation at run time, so B has none.
    try expectReference(@embedFile("testdata/typeobjects_b.idl"), @embedFile("testdata/reference_b.txt"), 0);
}

/// The declaration named `name` in `spec`.
fn declNamed(spec: *const ir.Spec, name: []const u8) !ir.TypeDecl {
    var decls: std.ArrayList(ir.TypeDecl) = .empty;
    defer decls.deinit(testing.allocator);
    try collectDecls(testing.allocator, spec.items, &decls);
    return findDecl(decls.items, name) orelse error.TestUnexpectedResult;
}

/// The registry entry of the anonymous collection at a member.
fn anonEntry(reg: *Registry, eq: Equivalence, m: anytype) ?Registry.Entry {
    return reg.entries[@backingInt(eq)].get(anonKey(&m.type_ref, m.dimensions));
}

fn sccIndex(e: Registry.Entry) i32 {
    return e.ident.scc.index;
}

test "xtypes: components sort anonymous types by member name" {
    // 7.3.4.9.2 step 4b labels "M::Rev.zeta" and "M::Rev.alpha": alpha sorts
    // first although it is declared second.
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { struct Rev; struct Rev { sequence<Rev> zeta; sequence<Rev> alpha; }; };
    );
    defer spec.deinit();
    const rev = try declNamed(&spec, "M::Rev");
    var reg = Registry.init(alloc);
    defer reg.deinit();
    inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq| {
        const e = try reg.get(eq, rev);
        try testing.expectEqual(@as(i32, 3), e.ident.scc.length);
        try testing.expectEqual(@as(i32, 1), sccIndex(e));
        try testing.expectEqual(@as(i32, 3), sccIndex(anonEntry(&reg, eq, &rev.struct_.members[0]).?));
        try testing.expectEqual(@as(i32, 2), sccIndex(anonEntry(&reg, eq, &rev.struct_.members[1]).?));
    }
}

test "xtypes: alias and array element labels order a component" {
    // Labels: M::Q, M::Q.extra, M::Q.grid (array), M::Q.grid.a (its element),
    // M::QSeq, M::QSeq.t (the aliased sequence).
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct Q;
        \\  typedef sequence<Q> QSeq;
        \\  struct Q { sequence<Q> grid[2]; QSeq named; sequence<Q> extra; };
        \\};
    );
    defer spec.deinit();
    const qseq = (try declNamed(&spec, "M::QSeq")).typedef;
    const q = try declNamed(&spec, "M::Q");
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const e = try reg.get(.minimal, q);
    try testing.expectEqual(@as(i32, 6), e.ident.scc.length);
    try testing.expectEqual(@as(i32, 1), sccIndex(e));
    const grid = &q.struct_.members[0];
    try testing.expectEqual(@as(i32, 2), sccIndex(anonEntry(&reg, .minimal, &q.struct_.members[2]).?));
    try testing.expectEqual(@as(i32, 3), sccIndex(reg.entries[0].get(anonKey(&grid.type_ref, grid.dimensions)).?));
    try testing.expectEqual(@as(i32, 4), sccIndex(reg.entries[0].get(anonKey(&grid.type_ref, &.{})).?));
    try testing.expectEqual(@as(i32, 5), sccIndex(reg.entries[0].get(declKey(.{ .typedef = qseq })).?));
    try testing.expectEqual(@as(i32, 6), sccIndex(reg.entries[0].get(anonKey(&qseq.type_ref, &.{})).?));

    // An anonymous array has no name; its complete header detail is empty.
    _ = try reg.get(.complete, q);
    const arr = reg.entries[1].get(anonKey(&grid.type_ref, grid.dimensions)).?;
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, arr.object, "M::Q"));
}

test "xtypes: a union can be part of a component" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { union T; union T switch (long) { case 1: sequence<T> kids; case 2: long leaf; }; };
    );
    defer spec.deinit();
    const t = try declNamed(&spec, "M::T");
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const e = try reg.get(.minimal, t);
    try testing.expectEqual(@as(i32, 2), e.ident.scc.length);
    const kids = anonEntry(&reg, .minimal, &t.union_.cases[0]).?;
    try testing.expectEqual(@as(i32, 2), sccIndex(kids));
    // Objects carry the final component hash, not the provisional zero one.
    try testing.expect(std.mem.indexOf(u8, e.object, &e.ident.scc.hash) != null);
    try testing.expect(std.mem.indexOf(u8, kids.object, &e.ident.scc.hash) != null);
}

test "xtypes: a type referring to itself directly is a component of one" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { struct S; struct S { @external S next; long v; }; };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const e = try reg.get(.complete, try declNamed(&spec, "M::S"));
    try testing.expectEqual(@as(i32, 1), e.ident.scc.length);
    try testing.expectEqual(@as(i32, 1), sccIndex(e));
}

test "xtypes: an exception's struct view gets no TypeObject" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { exception E { long v; }; };
    );
    defer spec.deinit();
    const e = (try declNamed(&spec, "M::E")).exception;
    try testing.expect(e.as_struct.exception);
    try testing.expect(try structMetadata(alloc, e.as_struct) == null);
}

test "xtypes: types XTypes 1.3 cannot describe get no TypeObject" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct F { fixed<9,2> amount; long ok; };
        \\  struct G { F inner; };
        \\  union W switch (long long) { case 5000000000: long a; };
        \\  struct H { W un; };
        \\  struct Fine { long x; };
        \\  struct Node; struct Node { sequence<Node> kids; };
        \\};
    );
    defer spec.deinit();
    const items = spec.items[0].module.items;
    var reg = Registry.init(alloc);
    defer reg.deinit();
    try testing.expectError(error.Undescribable, reg.get(.minimal, items[1].type_decl));
    try testing.expectEqualStrings("M::F", reg.diagnostic.?.type_name);
    try testing.expectEqualStrings("amount", reg.diagnostic.?.member);
    try testing.expectError(error.Undescribable, reg.get(.complete, items[3].type_decl));
    try testing.expectEqualStrings("M::W", reg.diagnostic.?.type_name);
    try testing.expectEqualStrings("a", reg.diagnostic.?.member);
    _ = try reg.get(.minimal, items[4].type_decl);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try warnUndescribable(alloc, spec.items, &out.writer);
    try testing.expectEqualStrings(
        \\warning: no XTypes TypeObject for 'M::F': member 'amount' (fixed-point types have no XTypes 1.3 type)
        \\warning: no XTypes TypeObject for 'M::G': 'M::F' member 'amount' (fixed-point types have no XTypes 1.3 type)
        \\warning: no XTypes TypeObject for 'M::H': 'M::W' member 'a' (case label outside the 32-bit range XTypes 1.3 can describe)
        \\
    , out.written());
}

test "xtypes: bitset fields get positions and holder types" {
    // Untyped holders follow IDL 4.2: boolean (1 bit), octet (2-8),
    // unsigned short (9-16); each name is its own field and an anonymous
    // field only reserves bits.
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\bitset BS { bitfield<3> a b; bitfield<2>; bitfield<9> c; bitfield<1> d; bitfield<4, long> e; };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const object = (try reg.get(.minimal, spec.items[0].type_decl)).object;
    // TypeObject DHEADER, EK, TK, pad, body DHEADER, flags, pad, header
    // DHEADER, field sequence DHEADER and count; then one field per name.
    try testing.expectEqual(@as(u32, 5), std.mem.readInt(u32, object[24..28], .little));
    const want = [_]struct { pos: u16, bits: u8, holder: u8 }{
        .{ .pos = 0, .bits = 3, .holder = x.TK_BYTE },
        .{ .pos = 3, .bits = 3, .holder = x.TK_BYTE },
        .{ .pos = 8, .bits = 9, .holder = x.TK_UINT16 },
        .{ .pos = 17, .bits = 1, .holder = x.TK_BOOLEAN },
        .{ .pos = 18, .bits = 4, .holder = x.TK_INT32 },
    };
    var p: usize = 28;
    for (want) |w| {
        const len = std.mem.readInt(u32, object[p..][0..4], .little);
        try testing.expectEqual(w.pos, std.mem.readInt(u16, object[p + 4 ..][0..2], .little));
        try testing.expectEqual(w.bits, object[p + 8]);
        try testing.expectEqual(w.holder, object[p + 9]);
        p = std.mem.alignForward(usize, p + 4 + len, 4);
    }
}

test "xtypes: bit flags are at their @position, ordered by it" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\@bit_bound(40 + 8) bitmask BM { @position(40) hi, @position(3) mid, next, @position(0) lo };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const object = (try reg.get(.minimal, spec.items[0].type_decl)).object;
    // TypeObject DHEADER, EK, TK, pad, body DHEADER, flags, pad, header
    // DHEADER and bit_bound, pad, flag sequence DHEADER and count; then one
    // flag per bit value: DHEADER, position, flags, name hash.
    try testing.expectEqual(@as(u16, 48), std.mem.readInt(u16, object[20..22], .little));
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, object[28..32], .little));
    const want = [_]struct { pos: u16, name: []const u8 }{
        .{ .pos = 0, .name = "lo" },
        .{ .pos = 3, .name = "mid" },
        .{ .pos = 4, .name = "next" },
        .{ .pos = 40, .name = "hi" },
    };
    var p: usize = 32;
    for (want) |w| {
        const len = std.mem.readInt(u32, object[p..][0..4], .little);
        try testing.expectEqual(w.pos, std.mem.readInt(u16, object[p + 4 ..][0..2], .little));
        try testing.expectEqualSlices(u8, &nameHash(w.name), object[p + 8 ..][0..4]);
        p = std.mem.alignForward(usize, p + 4 + len, 4);
    }
}

test "xtypes: @verbatim goes into the complete type detail only" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\@verbatim(language="c", text="hello") struct V { long a; };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const td = spec.items[0].type_decl;
    const complete = (try reg.get(.complete, td)).object;
    inline for (.{ "BEFORE_DECLARATION\x00", "c\x00", "hello\x00" }) |s| {
        try testing.expect(std.mem.indexOf(u8, complete, s) != null);
    }
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, (try reg.get(.minimal, td)).object, "hello"));
}

test "xtypes: @try_construct sets the member flags" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\struct T { @try_construct(USE_DEFAULT) long a; @try_construct(TRIM) string s; long d; };
    );
    defer spec.deinit();
    const members = spec.items[0].type_decl.struct_.members;
    try testing.expectEqual(x.TRY_CONSTRUCT2, memberFlags(members[0].annotations));
    try testing.expectEqual(x.TRY_CONSTRUCT1 | x.TRY_CONSTRUCT2, memberFlags(members[1].annotations));
    try testing.expectEqual(x.TRY_CONSTRUCT1, memberFlags(members[2].annotations));
}

test "xtypes: bare @try_construct is USE_DEFAULT" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc, "struct T { @try_construct long a; @try_construct(DISCARD) long b; };");
    defer spec.deinit();
    const members = spec.items[0].type_decl.struct_.members;
    try testing.expectEqual(x.TRY_CONSTRUCT2, memberFlags(members[0].annotations));
    try testing.expectEqual(x.TRY_CONSTRUCT1, memberFlags(members[1].annotations));
}

/// The 16-bit flags field where objects `a` and `b` first differ, as (a, b);
/// with `only`, the one place they differ.
fn objectFlagsDifference(a: []const u8, b: []const u8, only: bool) ![2]u16 {
    try testing.expectEqual(a.len, b.len);
    // The flags tested differ in their low byte, which comes first.
    var diff: ?usize = null;
    for (a, b, 0..) |p, q, i| if (p != q) {
        if (diff != null and only) return error.TestUnexpectedResult;
        if (diff == null) diff = i;
    };
    const start = diff orelse return error.TestUnexpectedResult;
    return .{ std.mem.readInt(u16, a[start..][0..2], .little), std.mem.readInt(u16, b[start..][0..2], .little) };
}

/// `objectFlagsDifference` of the minimal objects of the last declarations
/// of `plain` and `annotated`.
fn flagsDifference(alloc: Allocator, plain: []const u8, annotated: []const u8) ![2]u16 {
    var spec_a = try buildSpec(alloc, plain);
    defer spec_a.deinit();
    var spec_b = try buildSpec(alloc, annotated);
    defer spec_b.deinit();
    var reg_a = Registry.init(alloc);
    defer reg_a.deinit();
    var reg_b = Registry.init(alloc);
    defer reg_b.deinit();
    return objectFlagsDifference(
        (try reg_a.get(.minimal, spec_a.items[spec_a.items.len - 1].type_decl)).object,
        (try reg_b.get(.minimal, spec_b.items[spec_b.items.len - 1].type_decl)).object,
        true,
    );
}

test "xtypes: an annotated sequence in a component carries its element flags" {
    // The sequence is one of the component's objects (7.3.4.9), written by
    // writeElement rather than as a plain TypeIdentifier. The component's
    // hash, later in the object, differs too.
    const alloc = testing.allocator;
    var plain = try buildSpec(alloc, "struct Rev; struct Rev { sequence<Rev> kids; };");
    defer plain.deinit();
    var annotated = try buildSpec(alloc, "struct Rev; struct Rev { sequence<@try_construct Rev> kids; };");
    defer annotated.deinit();
    const rev_a = try declNamed(&plain, "Rev");
    const rev_b = try declNamed(&annotated, "Rev");
    var reg_a = Registry.init(alloc);
    defer reg_a.deinit();
    var reg_b = Registry.init(alloc);
    defer reg_b.deinit();
    inline for (.{ Equivalence.minimal, Equivalence.complete }) |eq| {
        _ = try reg_a.get(eq, rev_a);
        _ = try reg_b.get(eq, rev_b);
        try testing.expectEqual([2]u16{ x.TRY_CONSTRUCT1, x.TRY_CONSTRUCT2 }, try objectFlagsDifference(
            anonEntry(&reg_a, eq, &rev_a.struct_.members[0]).?.object,
            anonEntry(&reg_b, eq, &rev_b.struct_.members[0]).?.object,
            false,
        ));
    }
}

test "xtypes: @try_construct sets element, key, value and discriminator flags" {
    const alloc = testing.allocator;
    const D = x.TRY_CONSTRUCT1;
    try testing.expectEqual([2]u16{ D, x.TRY_CONSTRUCT1 | x.TRY_CONSTRUCT2 }, try flagsDifference(
        alloc,
        "struct T { sequence<string<4>, 10> a; };",
        "struct T { sequence<@try_construct(TRIM) string<4>, 10> a; };",
    ));
    try testing.expectEqual([2]u16{ D, x.TRY_CONSTRUCT2 }, try flagsDifference(
        alloc,
        "struct T { map<string, long, 5> m; };",
        "struct T { map<string, @try_construct long, 5> m; };",
    ));
    try testing.expectEqual([2]u16{ D, x.TRY_CONSTRUCT2 }, try flagsDifference(
        alloc,
        "struct T { map<string, long, 5> m; };",
        "struct T { map<@try_construct(USE_DEFAULT) string, long, 5> m; };",
    ));
    try testing.expectEqual([2]u16{ D | x.IS_MUST_UNDERSTAND, x.TRY_CONSTRUCT2 | x.IS_MUST_UNDERSTAND }, try flagsDifference(
        alloc,
        "enum E { A, B }; union U switch (E) { case A: long x; };",
        "enum E { A, B }; union U switch (@try_construct E) { case A: long x; };",
    ));
}

test "xtypes: @external sets IS_EXTERNAL, and @external(FALSE) does not" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\struct T { @external long a; @external(FALSE) long b; @external(TRUE) long c; };
    );
    defer spec.deinit();
    const members = spec.items[0].type_decl.struct_.members;
    // TRY_CONSTRUCT1 is the default DISCARD.
    try testing.expectEqual(x.TRY_CONSTRUCT1 | x.IS_EXTERNAL, memberFlags(members[0].annotations));
    try testing.expectEqual(x.TRY_CONSTRUCT1, memberFlags(members[1].annotations));
    try testing.expectEqual(x.TRY_CONSTRUCT1 | x.IS_EXTERNAL, memberFlags(members[2].annotations));
}

test "xtypes: a get that runs out of memory leaves the registry usable" {
    // Fail each allocation in turn; the registry must leak nothing and, once
    // memory is back, compute the same objects as a registry that never failed
    // (no half-built component entries left behind).
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct Node; struct Node { long v; sequence<Node> kids; map<string, Node> named; };
        \\  struct A; struct B;
        \\  struct A { sequence<B> bs; Node grid[2]; };
        \\  struct B { sequence<A> as_; };
        \\  struct Top { A first; @unit("m") double d; };
        \\};
    );
    defer spec.deinit();
    const top = try declNamed(&spec, "M::Top");
    var clean = Registry.init(alloc);
    defer clean.deinit();
    const want = try clean.get(.complete, top);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var reg = Registry.init(failing.allocator());
        defer reg.deinit();
        const done = if (reg.get(.complete, top)) |_| true else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            break :blk false;
        };
        failing.fail_index = std.math.maxInt(usize);
        const got = try reg.get(.complete, top);
        try testing.expectEqualSlices(u8, want.object, got.object);
        try testing.expect(std.meta.eql(want.ident, got.ident));
        const a = try reg.get(.minimal, try declNamed(&spec, "M::A"));
        const a_clean = try clean.get(.minimal, try declNamed(&spec, "M::A"));
        try testing.expectEqualSlices(u8, a_clean.object, a.object);
        if (done) break;
    }
}

test "xtypes: metadata that runs out of memory leaks nothing" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct Node; struct Node { long v; sequence<Node> kids; };
        \\  typedef long L;
        \\  struct Top { Node head; L size; sequence<Node> ns; };
        \\};
    );
    defer spec.deinit();
    const top = try declNamed(&spec, "M::Top");
    var clean = Registry.init(alloc);
    defer clean.deinit();
    const want = try clean.metadata(top);
    defer want.deinit(alloc);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var reg = Registry.init(failing.allocator());
        defer reg.deinit();
        const got = reg.metadata(top) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer got.deinit(failing.allocator());
        try testing.expectEqualSlices(u8, want.type_information, got.type_information);
        try testing.expectEqualSlices(u8, want.type_objects, got.type_objects);
        break;
    }
}

test "xtypes: declarators of one member are separate anonymous types" {
    // `sequence<sequence<Q> > a, b;` has four anonymous positions: Q.a,
    // Q.a.s, Q.b, Q.b.s; the same as writing the members on two lines.
    const alloc = testing.allocator;
    var one = try buildSpec(alloc,
        \\module M { struct Q; struct Q { sequence<sequence<Q> > a, b; }; };
    );
    defer one.deinit();
    var two = try buildSpec(alloc,
        \\module M { struct Q; struct Q { sequence<sequence<Q> > a; sequence<sequence<Q> > b; }; };
    );
    defer two.deinit();
    var r1 = Registry.init(alloc);
    defer r1.deinit();
    var r2 = Registry.init(alloc);
    defer r2.deinit();
    const e1 = try r1.get(.complete, try declNamed(&one, "M::Q"));
    const e2 = try r2.get(.complete, try declNamed(&two, "M::Q"));
    try testing.expectEqual(@as(i32, 5), e1.ident.scc.length);
    try testing.expect(std.meta.eql(e2.ident, e1.ident));
    try testing.expectEqualSlices(u8, e2.object, e1.object);
}

/// Whether `object` holds an AnnotationParameterValue of `kind` and `value`:
/// the kind octet, up to 3 pad bytes (values are 4-aligned in XCDR2), the value.
fn hasAnnotationValue(object: []const u8, kind: u8, value: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, object, from, value)) |i| : (from = i + 1) {
        var k = i;
        while (k > 0 and i - k < 4) {
            k -= 1;
            if (object[k] == kind) return std.mem.allEqual(u8, object[k + 1 .. i], 0);
            if (object[k] != 0) break;
        }
    }
    return false;
}

test "xtypes: constant @min/@max/@range/@unit values reach complete objects" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  const long LIMIT = 40;
        \\  const string UNIT = "km";
        \\  struct S { @range(min=-1.5, max=2*LIMIT) double r; @unit(UNIT) @min(LIMIT) long v; };
        \\};
    );
    defer spec.deinit();
    const s = try declNamed(&spec, "M::S");
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const object = (try reg.get(.complete, s)).object;
    try testing.expect(hasAnnotationValue(object, x.TK_FLOAT64, &@as([8]u8, @bitCast(@as(f64, -1.5)))));
    try testing.expect(hasAnnotationValue(object, x.TK_INT32, &@as([4]u8, @bitCast(@as(i32, 80)))));
    try testing.expect(hasAnnotationValue(object, x.TK_INT32, &@as([4]u8, @bitCast(@as(i32, 40)))));
    try testing.expect(std.mem.indexOf(u8, object, "km\x00") != null);
}

test "xtypes: bitfield positions past 16 bits are undescribable" {
    // CommonBitfield.position is a u16: 1025 fields of 64 bits put the last
    // one at bit 65536. Semantic analysis allows no bitset over 64 bits, so
    // the fields are given to the IR directly.
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc, "bitset Wide { bitfield<1> a; };\n");
    defer spec.deinit();
    const bs = spec.items[0].type_decl.bitset;
    const declared = bs.fields;
    defer bs.fields = declared;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const fields = try a.alloc(ir.BitsetField, 1025);
    for (fields, 0..) |*f, i| {
        const name = try a.alloc([]const u8, 1);
        name[0] = try std.fmt.allocPrint(a, "f{d}", .{i});
        f.* = .{ .names = name, .bits = 64, .type_ref = null, .span = declared[0].span };
    }
    bs.fields = fields;
    var reg = Registry.init(alloc);
    defer reg.deinit();
    try testing.expectError(error.Undescribable, reg.get(.minimal, spec.items[0].type_decl));
    try testing.expectEqualStrings("f1024", reg.diagnostic.?.member);

    // 1024 fields end exactly at bit 65536 (the last starts at 65472), with
    // trailing reserved bits too: describable.
    fields[1024].names = &.{};
    var fresh = Registry.init(alloc);
    defer fresh.deinit();
    _ = try fresh.get(.minimal, spec.items[0].type_decl);
}

test "xtypes: enumerator, wide and alias annotation values are encoded" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  const double TOP = 9.5;
        \\  enum Color { RED, GREEN, BLUE };
        \\  typedef Color Shade;
        \\  @range(min=0.5, max=TOP) typedef double Speed;
        \\  typedef sequence<Color> Colors;
        \\  struct S { @max(BLUE) Shade c; @min(GREEN) Colors cs; @min(L'a') wchar w; @min(L"é😀") wstring ws; Speed sp; };
        \\};
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const object = (try reg.get(.complete, try declNamed(&spec, "M::S"))).object;
    try testing.expect(hasAnnotationValue(object, x.TK_ENUM, &@as([4]u8, @bitCast(@as(i32, 2)))));
    try testing.expect(hasAnnotationValue(object, x.TK_ENUM, &@as([4]u8, @bitCast(@as(i32, 1)))));
    try testing.expect(hasAnnotationValue(object, x.TK_CHAR16, &.{ 'a', 0 }));
    // Byte length 6, then é and the surrogate pair for U+1F600.
    try testing.expect(hasAnnotationValue(object, x.TK_STRING16, &.{ 6, 0, 0, 0, 0xE9, 0, 0x3D, 0xD8, 0x00, 0xDE }));
    const alias = (try reg.get(.complete, try declNamed(&spec, "M::Speed"))).object;
    try testing.expect(hasAnnotationValue(alias, x.TK_FLOAT64, &@as([8]u8, @bitCast(@as(f64, 9.5)))));

    // A name that is not an enumerator of the member's type cannot be held.
    var bad = try buildSpec(alloc,
        \\module M { enum Color { RED, GREEN }; struct T { @max(GREEN) long n; }; };
    );
    defer bad.deinit();
    try testing.expectError(error.Undescribable, reg.get(.minimal, try declNamed(&bad, "M::T")));
}

/// One TypeIdentifierWithDependencies, decoded from TypeInformation.
const Decoded = struct {
    top: []const u8,
    size: u32,
    count: i32,
    deps: [8]struct { ident: []const u8, size: u32 } = undefined,
    n: usize = 0,
};

/// Decode a TypeInformation: identifiers come back with any trailing pad.
fn decodeInfo(b: []const u8) ![2]Decoded {
    const rd = struct {
        fn u(bytes: []const u8, p: usize) u32 {
            return std.mem.readInt(u32, bytes[p..][0..4], .little);
        }
    }.u;
    var out: [2]Decoded = undefined;
    try testing.expectEqual(b.len - 4, rd(b, 0));
    var p: usize = 4;
    for (&out, [_]u32{ 0x4000_1001, 0x4000_1002 }) |*d, emh| {
        try testing.expectEqual(emh, rd(b, p));
        const end = p + 8 + rd(b, p + 4);
        try testing.expectEqual(end - p - 12, rd(b, p + 8)); // the member's DHEADER
        p += 12; // EMHEADER, NEXTINT, DHEADER
        var len = rd(b, p);
        d.* = .{ .top = b[p + 4 .. p + len], .size = rd(b, p + len), .count = @bitCast(rd(b, p + 4 + len)) };
        p += 4 + len + 4 + 4; // TypeIdentfierWithSize, count, sequence DHEADER
        d.n = rd(b, p);
        p += 4;
        for (d.deps[0..d.n]) |*dep| {
            p = std.mem.alignForward(usize, p, 4);
            len = rd(b, p);
            dep.* = .{ .ident = b[p + 4 .. p + len], .size = rd(b, p + len) };
            p += 4 + len;
        }
        try testing.expectEqual(end, p);
        p = std.mem.alignForward(usize, p, 4);
    }
    try testing.expectEqual(b.len, p);
    return out;
}

/// The identifiers of a TypeIdentifierTypeObjectPairSeq, checking each object
/// against the registry.
fn decodePairs(reg: *Registry, b: []const u8, out: *std.ArrayList(Ident)) !void {
    try testing.expectEqual(b.len - 4, std.mem.readInt(u32, b[0..4], .little));
    const n = std.mem.readInt(u32, b[4..8], .little);
    var p: usize = 8;
    for (0..n) |_| {
        var found = false;
        for (&reg.entries) |*map| {
            var it = map.valueIterator();
            while (it.next()) |e| {
                var enc: Encoder = .{ .buf = .fromOwnedSlice(try testing.allocator.dupe(u8, b[0..p])) };
                defer enc.deinit(testing.allocator);
                try enc.writeIdent(testing.allocator, e.ident);
                if (!std.mem.eql(u8, enc.buf.items[p..], b[p..@min(b.len, enc.buf.items.len)])) continue;
                const q = std.mem.alignForward(usize, enc.buf.items.len, 4);
                if (!std.mem.startsWith(u8, b[q..], e.object)) continue;
                try out.append(testing.allocator, e.ident);
                p = q + e.object.len;
                found = true;
                break;
            }
            if (found) break;
        }
        try testing.expect(found);
    }
    try testing.expectEqual(b.len, p);
}

test "xtypes: TypeInformation lists a component once, by its identifier with index 0" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct Node { long v; sequence<Node> kids; };
        \\  struct User { Node n; sequence<Node> ns; long x; };
        \\  struct Self { long v; @external Self next; };
        \\};
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const node = try declNamed(&spec, "M::Node");
    const kids = &node.struct_.members[1].type_ref;

    inline for (.{ Equivalence.minimal, Equivalence.complete }, 0..) |eq, i| {
        const n = try reg.get(eq, node);
        const anon = reg.entries[@backingInt(eq)].get(anonKey(kids, &.{})).?;
        var component = n.ident;
        component.scc.index = 0;
        const component_bytes = try component.bytes(alloc);
        defer alloc.free(component_bytes);
        const node_bytes = try n.ident.bytes(alloc);
        defer alloc.free(node_bytes);
        // DHEADER, length, then both objects 4-aligned in index order.
        const first, const second = if (n.ident.scc.index == 1) .{ n, anon } else .{ anon, n };
        const seq_size = std.mem.alignForward(usize, 8 + first.object.len, 4) + second.object.len;

        // A user of the component depends on it, once, with the sequence's size.
        const user_md = try reg.metadata(try declNamed(&spec, "M::User"));
        defer user_md.deinit(alloc);
        const user = (try decodeInfo(user_md.type_information))[i];
        try testing.expectEqual(@as(i32, 1), user.count);
        try testing.expectEqual(@as(usize, 1), user.n);
        try testing.expectEqualSlices(u8, component_bytes, user.deps[0].ident);
        try testing.expectEqual(seq_size, user.deps[0].size);

        // A recursive topic type is announced by its own identifier, and
        // depends on its component.
        const node_md = try reg.metadata(node);
        defer node_md.deinit(alloc);
        const own = (try decodeInfo(node_md.type_information))[i];
        try testing.expectEqualSlices(u8, node_bytes, own.top);
        try testing.expectEqual(n.object.len, own.size);
        try testing.expectEqual(@as(usize, 1), own.n);
        try testing.expectEqualSlices(u8, component_bytes, own.deps[0].ident);

        // So does a type that refers to itself directly.
        const self_md = try reg.metadata(try declNamed(&spec, "M::Self"));
        defer self_md.deinit(alloc);
        const self_info = (try decodeInfo(self_md.type_information))[i];
        try testing.expectEqual(@as(usize, 1), self_info.n);
        try testing.expectEqual(@as(u8, x.TI_STRONGLY_CONNECTED_COMPONENT), self_info.deps[0].ident[0]);
    }

    // The objects: every component member individually, minimal then complete.
    const md = try reg.metadata(try declNamed(&spec, "M::User"));
    defer md.deinit(alloc);
    var ids: std.ArrayList(Ident) = .empty;
    defer ids.deinit(alloc);
    try decodePairs(&reg, md.type_objects, &ids);
    try testing.expectEqual(@as(usize, 6), ids.items.len);
    for (ids.items, 0..) |id, k| {
        const kind = switch (id) {
            .hash => |h| h[0],
            .scc => |c| c.kind,
        };
        try testing.expectEqual(if (k < 3) x.EK_MINIMAL else x.EK_COMPLETE, kind);
    }
    try testing.expect(ids.items[0] == .hash and ids.items[1] == .scc and ids.items[2] == .scc);
}

test "xtypes: equal minimal objects are listed once" {
    // Minimal alias objects have no name, so A and B share one.
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { typedef long A; typedef long B; struct T { A first; B second; }; };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const md = try reg.metadata(try declNamed(&spec, "M::T"));
    defer md.deinit(alloc);
    const info = try decodeInfo(md.type_information);
    try testing.expectEqual(@as(i32, 1), info[0].count);
    try testing.expectEqual(@as(i32, 2), info[1].count);
    var ids: std.ArrayList(Ident) = .empty;
    defer ids.deinit(alloc);
    try decodePairs(&reg, md.type_objects, &ids);
    try testing.expectEqual(@as(usize, 2 + 3), ids.items.len);
}

test "xtypes: metadata of a type that cannot be described fails" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { struct F { fixed<5,2> amount; }; struct T { F inner; }; };
    );
    defer spec.deinit();
    var reg = Registry.init(alloc);
    defer reg.deinit();
    try testing.expectError(error.Undescribable, reg.metadata(try declNamed(&spec, "M::T")));
}

test "xtypes: baseHasMetadata asks the direct base only" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M {
        \\  struct A { long x; };
        \\  struct B : A { fixed<5,2> f; }; struct C : B { long y; };
        \\  struct U { fixed<5,2> f; }; struct V : U { long y; };
        \\};
    );
    defer spec.deinit();
    const cases = .{ .{ "M::A", false }, .{ "M::B", true }, .{ "M::C", false }, .{ "M::V", false } };
    inline for (cases) |c| try testing.expectEqual(c[1], try baseHasMetadata(alloc, (try declNamed(&spec, c[0])).struct_));
}

test "xtypes: structMetadata is null for a type that cannot be described" {
    const alloc = testing.allocator;
    var spec = try buildSpec(alloc,
        \\module M { struct F { fixed<5,2> amount; }; struct T { long x; }; };
    );
    defer spec.deinit();
    try testing.expectEqual(null, try structMetadata(alloc, (try declNamed(&spec, "M::F")).struct_));
    const md = (try structMetadata(alloc, (try declNamed(&spec, "M::T")).struct_)).?;
    defer md.deinit(alloc);
    var reg = Registry.init(alloc);
    defer reg.deinit();
    const want = try reg.metadata(try declNamed(&spec, "M::T"));
    defer want.deinit(alloc);
    try testing.expectEqualSlices(u8, want.type_information, md.type_information);
    try testing.expectEqualSlices(u8, want.type_objects, md.type_objects);
}
