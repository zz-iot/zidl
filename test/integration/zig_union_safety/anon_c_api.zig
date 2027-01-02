// The Zig C ABI's mirror conversions of arrays of unbounded sequences copy
// each element, so the Zig value and the mirror free their own buffers. The
// conversions allocate through the registered CDR allocator, here the
// testing allocator, which fails the test on a double free or a leak.

const std = @import("std");
const testing = std.testing;
const bindings = @import("zidl_bindings");
const fixture = @import("fixture");

fn cAlloc(_: ?*anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8 {
    return testing.allocator.rawAlloc(len, .fromByteUnits(alignment), @returnAddress());
}
fn cResize(_: ?*anyopaque, ptr: ?[*]u8, old_len: usize, new_len: usize, alignment: usize) callconv(.c) bool {
    return testing.allocator.rawResize(ptr.?[0..old_len], .fromByteUnits(alignment), new_len, @returnAddress());
}
fn cFree(_: ?*anyopaque, ptr: ?[*]u8, len: usize, alignment: usize) callconv(.c) void {
    testing.allocator.rawFree(ptr.?[0..len], .fromByteUnits(alignment), @returnAddress());
}
const testing_c_allocator: bindings.ZidlAllocator = .{ .ctx = null, .alloc = cAlloc, .resize = cResize, .free = cFree };

export fn zidl_cdr_get_allocator() callconv(.c) ?*const bindings.ZidlAllocator {
    return &testing_c_allocator;
}

fn seqOf(comptime T: type, alloc: std.mem.Allocator, values: []const i32) !T {
    const buf = try alloc.dupe(i32, values);
    return .{ ._maximum = @intCast(buf.len), ._length = @intCast(buf.len), ._buffer = buf.ptr, ._release = true };
}

fn items(seq: anytype) []const i32 {
    return if (seq._buffer) |b| b[0..seq._length] else &.{};
}

test "arrays of unbounded sequences cross the C ABI as copies" {
    const alloc = bindings.toAllocator(&testing_c_allocator);
    const Arr = @typeInfo(@FieldType(fixture.AnonCApiHolder, "arr")).array.child;
    const Named = @typeInfo(@FieldType(fixture.AnonCApiHolder, "named")).array.child;
    const CaseArr = @typeInfo(@FieldType(@FieldType(fixture.AnonCApi, "_u"), "arr")).array.child;
    const CaseNamed = @typeInfo(@FieldType(@FieldType(fixture.AnonCApi, "_u"), "named")).array.child;
    const cases = [_]fixture.AnonCApi{
        .{ ._d = 2, ._u = .{ .arr = .{ try seqOf(CaseArr, alloc, &.{ 1, 2 }), .{} } } },
        .{ ._d = 3, ._u = .{ .named = .{ .{}, try seqOf(CaseNamed, alloc, &.{3}) } } },
    };
    for (cases) |case| {
        var value: fixture.AnonCApiHolder = .{
            .u = case,
            .arr = .{ try seqOf(Arr, alloc, &.{ 4, 5, 6 }), .{} },
            .named = .{ try seqOf(Named, alloc, &.{7}), try seqOf(Named, alloc, &.{ 8, 9 }) },
        };
        defer value.deinit(alloc);
        var mirror: fixture.AnonCApiHolderCAbi = .{};
        defer fixture.AnonCApiHolderCAbiFree(&mirror);
        fixture.AnonCApiHolderToCAbi(&value, &mirror);
        try testing.expect(mirror.arr[0]._buffer != value.arr[0]._buffer);
        var back = fixture.AnonCApiHolderFromCAbi(&mirror);
        defer back.deinit(alloc);
        try testing.expect(back.arr[0]._buffer != mirror.arr[0]._buffer);
        try testing.expectEqualSlices(i32, &.{ 4, 5, 6 }, items(back.arr[0]));
        try testing.expectEqualSlices(i32, &.{}, items(back.arr[1]));
        try testing.expectEqualSlices(i32, &.{7}, items(back.named[0]));
        try testing.expectEqualSlices(i32, &.{ 8, 9 }, items(back.named[1]));
        try testing.expectEqual(case._d, back.u._d);
        switch (case._d) {
            2 => try testing.expectEqualSlices(i32, &.{ 1, 2 }, items(back.u._u.arr[0])),
            3 => try testing.expectEqualSlices(i32, &.{3}, items(back.u._u.named[1])),
            else => unreachable,
        }
    }
}
