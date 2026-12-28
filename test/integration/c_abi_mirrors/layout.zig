//! Every type the C header (`-b c`) declares, against the Zig type that
//! crosses the C ABI for it (`{T}CAbi` when there is a mirror, else `T`):
//! same size, alignment and field offsets, recursively through fields,
//! union cases, arrays and what pointers point at.
const std = @import("std");
const c = @import("mirrors_c");
const Mir = @import("mirrors").Mir;

const prefix = "Mir_";

fn crossing(comptime name: []const u8) ?type {
    @setEvalBranchQuota(1_000_000);
    if (@hasDecl(Mir, name ++ "CAbi")) return @field(Mir, name ++ "CAbi");
    if (!@hasDecl(Mir, name)) return null;
    const T = @field(Mir, name);
    // A typedef is the type it names, and crosses as that type's mirror.
    inline for (comptime std.meta.declarations(Mir)) |other| {
        if (comptime std.mem.endsWith(u8, other, "CAbi")) continue;
        if (@TypeOf(@field(Mir, other)) == type and @field(Mir, other) == T and @hasDecl(Mir, other ++ "CAbi")) return @field(Mir, other ++ "CAbi");
    }
    return T;
}

test "the Zig C ABI lays out every C header type as C does" {
    @setEvalBranchQuota(1_000_000);
    var checked: usize = 0;
    inline for (comptime std.meta.declarations(c)) |decl_name| {
        const d = .{ .name = decl_name };
        if (comptime !std.mem.startsWith(u8, d.name, prefix)) continue;
        // Sequences (`_seq`, anonymous on the Zig side, are checked where
        // they appear), functions and macros: mirrors.idl's type names have
        // no underscore.
        if (comptime std.mem.indexOfScalar(u8, d.name[prefix.len..], '_') != null) continue;
        const value = @field(c, d.name);
        if (@TypeOf(value) != type) continue;
        const CT = value;
        switch (@typeInfo(CT)) {
            .@"struct", .@"union" => {},
            else => continue,
        }
        const name = d.name[prefix.len..];
        const ZT = crossing(name) orelse {
            std.debug.print("no Zig type for {s}\n", .{d.name});
            return error.Missing;
        };
        try same(CT, ZT, d.name, 0);
        checked += 1;
    }
    // Inner, Plain, Nothing, Scalar, Mixed, ByKind, Flag, MixedSeq,
    // InnerAlias, Base, Holder, Node, Bag, Wide, WideChild, Boxed, Bounded,
    // Pointed, Lone, Ext, Watcher.
    try std.testing.expectEqual(@as(usize, 24), checked);
}

fn same(comptime CT: type, comptime ZT: type, comptime path: []const u8, comptime depth: usize) !void {
    @setEvalBranchQuota(1_000_000);
    // Recursive types (Node) come back to themselves through a pointer.
    if (depth > 6) return;
    if (@sizeOf(CT) != @sizeOf(ZT) or @alignOf(CT) != @alignOf(ZT)) {
        std.debug.print("{s}: C {d} bytes align {d}, Zig {s} {d} bytes align {d}\n", .{ path, @sizeOf(CT), @alignOf(CT), @typeName(ZT), @sizeOf(ZT), @alignOf(ZT) });
        return error.LayoutDiffers;
    }
    switch (@typeInfo(CT)) {
        inline .@"struct", .@"union" => |info, tag| {
            const zinfo = switch (@typeInfo(ZT)) {
                tag => |z| z,
                else => {
                    std.debug.print("{s}: Zig {s} is no {s}\n", .{ path, @typeName(ZT), @tagName(tag) });
                    return error.LayoutDiffers;
                },
            };
            if (zinfo.layout != .@"extern") {
                std.debug.print("{s}: Zig {s} is not extern\n", .{ path, @typeName(ZT) });
                return error.LayoutDiffers;
            }
            if (info.field_names.len != zinfo.field_names.len) {
                std.debug.print("{s}: C {d} fields, Zig {d}\n", .{ path, info.field_names.len, zinfo.field_names.len });
                return error.LayoutDiffers;
            }
            inline for (info.field_names, info.field_types) |name, FT| {
                if (!@hasField(ZT, name)) {
                    std.debug.print("{s}: Zig {s} has no field {s}\n", .{ path, @typeName(ZT), name });
                    return error.LayoutDiffers;
                }
                if (tag == .@"struct" and @offsetOf(CT, name) != @offsetOf(ZT, name)) {
                    std.debug.print("{s}.{s}: C offset {d}, Zig {d}\n", .{ path, name, @offsetOf(CT, name), @offsetOf(ZT, name) });
                    return error.LayoutDiffers;
                }
                try same(FT, @FieldType(ZT, name), path ++ "." ++ name, depth + 1);
            }
        },
        .array => |a| {
            const za = @typeInfo(ZT).array;
            if (a.len != za.len) return error.LayoutDiffers;
            try same(a.child, za.child, path ++ "[]", depth + 1);
        },
        .pointer => |p| try sameTarget(p.child, ZT, path, depth),
        .optional => |o| try sameTarget(@typeInfo(o.child).pointer.child, ZT, path, depth),
        else => {},
    }
}

/// What a C pointer to `CChild` and Zig pointer type `ZT` point at.
fn sameTarget(comptime CChild: type, comptime ZT: type, comptime path: []const u8, comptime depth: usize) !void {
    // A listener's callback: its parameters are each checked as types.
    if (@typeInfo(CChild) == .@"fn") return;
    const zp = switch (@typeInfo(ZT)) {
        .pointer => |p| p,
        .optional => |o| @typeInfo(o.child).pointer,
        else => {
            std.debug.print("{s}: Zig {s} is no pointer\n", .{ path, @typeName(ZT) });
            return error.LayoutDiffers;
        },
    };
    if (CChild == anyopaque or zp.child == anyopaque) return;
    try same(CChild, zp.child, path ++ ".*", depth + 1);
}
