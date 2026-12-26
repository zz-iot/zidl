//! Types that contain themselves. IDL allows it only through an `@external`
//! member or a sequence's element (IDL 4.2 §7.4.1.4.4.4.4, XTypes 1.3
//! §7.2.2.4.9). A backend whose external members are never empty (Rust's
//! `Box`) cannot build a default value for a type whose default holds itself.

const std = @import("std");
const types = @import("types.zig");

/// An `@external` member through which its own type's default value holds
/// itself.
pub const ExternalCycle = struct {
    /// The type holding the member.
    qualified_name: []const u8,
    member: []const u8,
};

/// The first `@external` struct or exception member, or union case, in `spec`
/// whose default value holds the type holding it, if any. A default holds a
/// struct's base and its members that aren't `@optional` (an exception's
/// likewise), and a union's first case; it holds no sequence or map elements.
pub fn findExternalDefaultCycle(alloc: std.mem.Allocator, spec: *const types.Spec) !?ExternalCycle {
    return findInItems(alloc, spec.items);
}

fn findInItems(alloc: std.mem.Allocator, items: []const types.ModuleItem) !?ExternalCycle {
    for (items) |item| switch (item) {
        .module => |m| if (try findInItems(alloc, m.items)) |hit| return hit,
        .type_decl => |td| switch (td) {
            inline .struct_, .exception => |s| for (s.members) |m| {
                if (m.annotations.is_external and !m.annotations.is_optional and try defaultHolds(alloc, m.type_ref, td))
                    return .{ .qualified_name = s.qualified_name, .member = m.name };
            },
            .union_ => |u| if (u.cases.len > 0) {
                const c = u.cases[0];
                if (c.annotations.is_external and try defaultHolds(alloc, c.type_ref, td))
                    return .{ .qualified_name = u.qualified_name, .member = c.name };
            },
            else => {},
        },
        .const_ => {},
    };
    return null;
}

/// Whether `from`'s default value is, or holds, `target`.
fn defaultHolds(alloc: std.mem.Allocator, from: types.TypeRef, target: types.TypeDecl) !bool {
    var seen: std.AutoHashMapUnmanaged(*const anyopaque, void) = .empty;
    defer seen.deinit(alloc);
    return defaultHoldsSeen(alloc, from, declPtr(target), &seen);
}

fn declPtr(td: types.TypeDecl) *const anyopaque {
    return switch (td) {
        inline else => |p| p,
    };
}

fn defaultHoldsSeen(alloc: std.mem.Allocator, from: types.TypeRef, target: *const anyopaque, seen: *std.AutoHashMapUnmanaged(*const anyopaque, void)) !bool {
    const td = switch (from) {
        .named => |td| td,
        else => return false,
    };
    const p = declPtr(td);
    if (p == target) return true;
    if ((try seen.getOrPut(alloc, p)).found_existing) return false;
    switch (td) {
        .struct_ => |s| {
            if (s.base) |b| if (try defaultHoldsSeen(alloc, .{ .named = b }, target, seen)) return true;
            for (s.members) |m| {
                if (!m.annotations.is_optional and try defaultHoldsSeen(alloc, m.type_ref, target, seen)) return true;
            }
        },
        .exception => |e| for (e.members) |m| {
            if (!m.annotations.is_optional and try defaultHoldsSeen(alloc, m.type_ref, target, seen)) return true;
        },
        .union_ => |u| if (u.cases.len > 0) return defaultHoldsSeen(alloc, u.cases[0].type_ref, target, seen),
        .typedef => |t| return defaultHoldsSeen(alloc, t.type_ref, target, seen),
        else => {},
    }
    return false;
}

test "findExternalDefaultCycle: the external member through which a default value holds its own type" {
    const parser_mod = @import("../parser.zig");
    const semantic_mod = @import("../semantic/root.zig");
    const builder = @import("builder.zig");
    const alloc = std.testing.allocator;
    const Case = struct { []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ "struct Leaf { long v; }; struct Plain { @external Leaf a; sequence<Leaf> b; };", null },
        .{ "struct List { long v; @external @optional List next; };", null },
        .{ "struct A; struct B { @external @optional A a; }; struct A { @external B b; };", null },
        .{ "struct Loop { long v; @external Loop next; };", "Loop.next" },
        // Through a union's first case, and not through a later one.
        .{ "union Node; struct Wrap { @external Node child; }; union Node switch (octet) { case 1: Wrap w; case 2: long v; };", "Wrap.child" },
        .{ "union Node; struct Wrap { @external Node child; }; union Node switch (octet) { case 1: long v; case 2: Wrap w; };", null },
        .{ "union U switch (long) { case 1: @external U inner; case 2: long leaf; };", "U.inner" },
        .{ "union U switch (long) { case 2: long leaf; case 1: @external U inner; };", null },
        // A sequence or map holds no default elements.
        .{ "struct S { long v; @external sequence<S> kids; @external map<long, S> more; };", null },
        // Through a base, a typedef, and an array.
        .{ "struct A; struct C { @external A one; }; struct B : C { long x; }; struct A { @external B b; };", "C.one" },
        .{ "struct A; typedef A As[2]; struct B { @external As a; }; struct A { B b; };", "B.a" },
        .{ "struct D; struct E { @external D d; }; struct D : E { long x; };", "E.d" },
        .{ "struct Base { long v; }; struct Derived : Base { @external Base b; };", null },
        // An exception's members count as a struct's do.
        .{ "exception E { long v; @external E again; };", "E.again" },
        .{ "exception E { long v; @external @optional E again; };", null },
        .{ "struct A; struct B { @external A a; }; exception X { B b; }; struct A { X x; };", "B.a" },
        .{ "struct A; struct B { @external A a; }; exception X { @optional B b; }; struct A { X x; };", null },
        // A type reached twice is followed once.
        .{ "struct Leaf { long v; }; struct P { Leaf a; Leaf b; }; struct Q { @external P p; };", null },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var p = parser_mod.Parser.init(case[0], arena.allocator());
        const spec = try p.parseSpecification();
        var az = try semantic_mod.Analyzer.init(alloc);
        defer az.deinit();
        try az.analyze(&spec);
        var ir_spec = try builder.build(alloc, &spec, az.global_scope, &.{});
        defer ir_spec.deinit();
        const hit = try findExternalDefaultCycle(alloc, &ir_spec);
        if (case[1]) |want| {
            const got = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ hit.?.qualified_name, hit.?.member });
            defer alloc.free(got);
            try std.testing.expectEqualStrings(want, got);
        } else try std.testing.expect(hit == null);
    }
}
