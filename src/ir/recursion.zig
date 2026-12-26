//! Types that contain themselves. IDL allows it only through an `@external`
//! member or a sequence's element (IDL 4.2 §7.4.1.4.4.4.4, XTypes 1.3
//! §7.2.2.4.9); a backend that holds external members by value cannot.

const std = @import("std");
const types = @import("types.zig");

/// An `@external` member through which its own type contains itself.
pub const ExternalCycle = struct {
    /// The type holding the member.
    qualified_name: []const u8,
    member: []const u8,
};

/// The first `@external` struct member or union case in `spec` whose type
/// leads back to the type holding it, if any.
pub fn findExternalCycle(alloc: std.mem.Allocator, spec: *const types.Spec) !?ExternalCycle {
    return findInItems(alloc, spec.items);
}

fn findInItems(alloc: std.mem.Allocator, items: []const types.ModuleItem) !?ExternalCycle {
    for (items) |item| switch (item) {
        .module => |m| if (try findInItems(alloc, m.items)) |hit| return hit,
        .type_decl => |td| switch (td) {
            .struct_ => |s| for (s.members) |m| {
                if (m.annotations.is_external and try reaches(alloc, m.type_ref, td)) return .{ .qualified_name = s.qualified_name, .member = m.name };
            },
            .union_ => |u| for (u.cases) |c| {
                if (c.annotations.is_external and try reaches(alloc, c.type_ref, td)) return .{ .qualified_name = u.qualified_name, .member = c.name };
            },
            else => {},
        },
        .const_ => {},
    };
    return null;
}

/// Whether `from` is, or holds, `target`.
fn reaches(alloc: std.mem.Allocator, from: types.TypeRef, target: types.TypeDecl) !bool {
    var seen: std.AutoHashMapUnmanaged(*const anyopaque, void) = .empty;
    defer seen.deinit(alloc);
    return reachesSeen(alloc, from, declPtr(target), &seen);
}

fn declPtr(td: types.TypeDecl) *const anyopaque {
    return switch (td) {
        inline else => |p| p,
    };
}

fn reachesSeen(alloc: std.mem.Allocator, from: types.TypeRef, target: *const anyopaque, seen: *std.AutoHashMapUnmanaged(*const anyopaque, void)) !bool {
    switch (from) {
        .sequence => |s| return reachesSeen(alloc, s.element.*, target, seen),
        .map => |m| return try reachesSeen(alloc, m.key.*, target, seen) or try reachesSeen(alloc, m.value.*, target, seen),
        .named => |td| {
            const p = declPtr(td);
            if (p == target) return true;
            if ((try seen.getOrPut(alloc, p)).found_existing) return false;
            switch (td) {
                .struct_ => |s| {
                    if (s.base) |b| if (try reachesSeen(alloc, .{ .named = b }, target, seen)) return true;
                    for (s.members) |m| if (try reachesSeen(alloc, m.type_ref, target, seen)) return true;
                },
                .union_ => |u| for (u.cases) |c| if (try reachesSeen(alloc, c.type_ref, target, seen)) return true,
                .typedef => |t| return reachesSeen(alloc, t.type_ref, target, seen),
                else => {},
            }
            return false;
        },
        else => return false,
    }
}

test "findExternalCycle: the external member a type leads back to itself through" {
    const parser_mod = @import("../parser.zig");
    const semantic_mod = @import("../semantic/root.zig");
    const builder = @import("builder.zig");
    const alloc = std.testing.allocator;
    const Case = struct { []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ "struct Leaf { long v; }; struct Plain { @external Leaf a; sequence<Leaf> b; };", null },
        .{ "struct List { long v; @external @optional List next; };", "List.next" },
        .{ "union Node; struct Wrap { @external Node child; }; union Node switch (octet) { case 1: long v; case 2: Wrap w; };", "Wrap.child" },
        .{ "struct T; typedef sequence<T> Ts; union U switch (long) { case 1: @external T t; }; struct T { Ts more; U u; };", "U.t" },
        .{ "struct Base { long v; }; struct Derived : Base { @external Base b; };", null },
        // Through a base, and a map's value.
        .{ "struct A; struct C { sequence<A> all; }; struct B : C { long x; }; struct A { @external B b; };", "A.b" },
        .{ "struct S { long v; @external map<long, S> more; };", "S.more" },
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
        const hit = try findExternalCycle(alloc, &ir_spec);
        if (case[1]) |want| {
            const got = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ hit.?.qualified_name, hit.?.member });
            defer alloc.free(got);
            try std.testing.expectEqualStrings(want, got);
        } else try std.testing.expect(hit == null);
    }
}
