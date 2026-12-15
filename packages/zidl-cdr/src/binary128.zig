//! Portable C ABI representation of IEEE binary128.
const std = @import("std");

/// Sixteen most-significant-byte-first octets with byte alignment.
pub const Binary128 = extern struct {
    bytes: [16]u8 = @splat(0),

    pub fn toFloat(self: *const Binary128) f128 {
        return @bitCast(std.mem.readInt(u128, &self.bytes, .big));
    }

    pub fn fromFloat(value: f128) Binary128 {
        var result: Binary128 = undefined;
        std.mem.writeInt(u128, &result.bytes, @bitCast(value), .big);
        return result;
    }
};

/// C sequence descriptor for portable binary128 elements.
pub const Binary128Sequence = extern struct {
    _maximum: u32 = 0,
    _length: u32 = 0,
    _buffer: ?[*]Binary128 = null,
    _release: bool = false,

    // Match the C runtime's allocation alignment for owned sequence buffers.
    const allocation_alignment: std.mem.Alignment = .@"8";

    pub fn slice(self: Binary128Sequence) []const Binary128 {
        if (self._length > self._maximum or self._length == 0) return &.{};
        _ = std.math.mul(usize, self._length, @sizeOf(Binary128)) catch return &.{};
        const buffer = self._buffer orelse return &.{};
        return buffer[0..self._length];
    }

    /// Copy into a generated native sequence. Invalid descriptors and failed
    /// allocations give an empty sequence. The caller owns the native copy.
    pub fn toNative(self: Binary128Sequence, comptime Sequence: type, comptime bounded: bool, alloc: std.mem.Allocator) Sequence {
        const values = self.slice();
        if (bounded) {
            var out: Sequence = .{};
            out.ensureTotalCapacity(alloc, values.len) catch return out;
            for (values) |value| out.appendAssumeCapacity(value.toFloat());
            return out;
        }
        if (values.len == 0) return .{};
        const buffer = alloc.alloc(f128, values.len) catch return .{};
        for (buffer, values) |*out, value| out.* = value.toFloat();
        return .{ ._maximum = self._length, ._length = self._length, ._buffer = buffer.ptr, ._release = true };
    }

    /// Copy a native sequence into an independently owned C descriptor.
    pub fn fromNative(native: anytype, comptime bounded: bool, alloc: std.mem.Allocator) !Binary128Sequence {
        if (bounded) return fromFloats(native.slice(), alloc);
        if (native._length > native._maximum or native._length == 0) return .{};
        _ = std.math.mul(usize, native._length, @sizeOf(f128)) catch return .{};
        const buffer = native._buffer orelse return .{};
        return fromFloats(buffer[0..native._length], alloc);
    }

    pub fn fromFloats(values: []const f128, alloc: std.mem.Allocator) !Binary128Sequence {
        if (values.len == 0) return .{};
        const len = std.math.cast(u32, values.len) orelse return error.Overflow;
        const buffer = try alloc.alignedAlloc(Binary128, allocation_alignment, len);
        for (buffer, values) |*out, value| out.* = .fromFloat(value);
        return .{ ._maximum = len, ._length = len, ._buffer = buffer.ptr, ._release = true };
    }

    pub fn deinit(self: *Binary128Sequence, alloc: std.mem.Allocator) void {
        if (self._release) {
            if (self._buffer) |buffer| {
                const owned: [*]align(allocation_alignment.toByteUnits()) Binary128 = @alignCast(buffer);
                alloc.free(owned[0..self._maximum]);
            }
        }
        self.* = .{};
    }
};

test "binary128 sequence owns an aligned copy and clears its descriptor on release" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const bits = [_]u128{ 0x80000000000000000000000000000000, 0x7fff0000000000000000000000000001 };
    const values: [bits.len]f128 = @bitCast(bits);
    var seq = try Binary128Sequence.fromFloats(&values, alloc);
    defer seq.deinit(alloc);
    try testing.expectEqual(@as(usize, bits.len), seq.slice().len);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(seq._buffer.?) % Binary128Sequence.allocation_alignment.toByteUnits());
    for (seq.slice(), bits) |value, expected| {
        try testing.expectEqual(expected, @as(u128, @bitCast(value.toFloat())));
    }
    seq._length += 1;
    try testing.expectEqual(@as(usize, 0), seq.slice().len);
    seq.deinit(alloc);
    try testing.expectEqual(Binary128Sequence{}, seq);
}

test "binary128 sequence converts to bounded and owned native storage" {
    const testing = std.testing;
    const Bounded = @import("cdr.zig").BoundedArray(f128, 1);
    const Native = extern struct {
        _maximum: u32 = 0,
        _length: u32 = 0,
        _buffer: ?[*]f128 = null,
        _release: bool = false,
    };
    const bits: u128 = 0x7fff0000000000000000000000000001;
    var elements = [_]Binary128{ .fromFloat(@bitCast(bits)), .{} };
    var seq: Binary128Sequence = .{ ._maximum = 2, ._length = 2, ._buffer = &elements };
    try testing.expectEqual(@as(usize, 0), seq.toNative(Bounded, true, testing.allocator).slice().len);
    const owned = seq.toNative(Native, false, testing.allocator);
    try testing.expect(owned._release);
    defer testing.allocator.free(owned._buffer.?[0..owned._maximum]);
    try testing.expectEqual(@as(u32, 2), owned._length);
    try testing.expectEqual(bits, @as(u128, @bitCast(owned._buffer.?[0])));
    try testing.expectEqual(Native{}, seq.toNative(Native, false, testing.failing_allocator));

    seq._length = 1;
    const bounded = seq.toNative(Bounded, true, testing.failing_allocator);
    try testing.expectEqual(@as(usize, 1), bounded.slice().len);
    try testing.expectEqual(bits, @as(u128, @bitCast(bounded.slice()[0])));
    var exported = try Binary128Sequence.fromNative(&bounded, true, testing.allocator);
    defer exported.deinit(testing.allocator);
    try testing.expectEqual(bits, @as(u128, @bitCast(exported.slice()[0].toFloat())));
    try testing.expectError(error.OutOfMemory, Binary128Sequence.fromNative(&owned, false, testing.failing_allocator));

    var invalid = owned;
    invalid._length = invalid._maximum + 1;
    try testing.expectEqual(Binary128Sequence{}, try Binary128Sequence.fromNative(&invalid, false, testing.allocator));
    invalid._length = 1;
    invalid._buffer = null;
    try testing.expectEqual(Binary128Sequence{}, try Binary128Sequence.fromNative(&invalid, false, testing.allocator));

    seq._buffer = null;
    try testing.expectEqual(Native{}, seq.toNative(Native, false, testing.allocator));
}
