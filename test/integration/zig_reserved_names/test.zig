// Calls an interface whose parameters are named as Zig keywords and
// primitives through its generated forwarder; compiling is most of the test.

const std = @import("std");
const testing = std.testing;
const names = @import("names");
const R = names.R;

const Impl = struct {
    usize_value: i32 = 0,

    fn set(ctx: *anyopaque, p: *const R.Point, a: i32, e: [*:0]const u8, b: i32, io: *i32, seq: ?*const R.LongSeq) i32 {
        _ = ctx;
        io.* += 1;
        const n: i32 = if (seq) |s| @intCast(s._length) else -1;
        return p.x + a + @as(i32, @intCast(std.mem.len(e))) + b + n;
    }
    fn getUsize(ctx: *anyopaque) i32 {
        const self: *Impl = @ptrCast(@alignCast(ctx));
        return self.usize_value;
    }
    fn setUsize(ctx: *anyopaque, v: i32) void {
        const self: *Impl = @ptrCast(@alignCast(ctx));
        self.usize_value = v;
    }
    fn deinit(_: *anyopaque) void {}
    fn handle(ctx: *anyopaque) *anyopaque {
        return ctx;
    }
    fn allocator(_: *anyopaque) std.mem.Allocator {
        return testing.allocator;
    }
    const vtable: R.Builder.Vtable = .{
        .set = set,
        .get_usize = getUsize,
        .set_usize = setUsize,
        .deinit = deinit,
        .get_c_abi_handle = handle,
        .get_allocator = allocator,
    };
};

test "parameters named as Zig keywords and primitives" {
    std.testing.refAllDecls(R);
    var impl: Impl = .{};
    const b: R.Builder = .{ .ptr = &impl, .vtable = &Impl.vtable };
    var counter: i32 = 5;
    var one = [_]i32{7};
    const seq: R.LongSeq = .{ ._maximum = 1, ._length = 1, ._buffer = &one };
    try testing.expectEqual(@as(i32, 1 + 2 + 3 + 4 + 1), b.set(.{ .x = 1 }, 2, "abc", 4, &counter, &seq));
    try testing.expectEqual(@as(i32, 6), counter);
    b.set_usize(9);
    try testing.expectEqual(@as(i32, 9), b.get_usize());
}
