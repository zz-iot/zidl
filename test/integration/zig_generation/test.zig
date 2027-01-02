const std = @import("std");
const t = std.testing;
const cdr = @import("zidl_cdr");
const sample = @import("schema").sample;

test "split root exposes types and allows names of omitted helpers" {
    const S = sample.Reading;
    const value: S = .{ .id = 7, .View = 8, .Builder = 9, .decodeToml = 10 };
    var buffer: [128]u8 = undefined;
    var w = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, .little);
    try w.writeEncapHeader();
    try S.serialize(&w, value);
    var r = try cdr.CdrReader.init(w.bytes());
    var result: S = .{};
    try S.deserializeSelected(&r, S.KEY_FIELD_MASK | (@as(u64, 1) << S.fieldIndex("View").?), &result, t.allocator);
    try t.expectEqual(7, result.id);
    try t.expectEqual(8, result.View);
    try t.expectEqual(0, result.Builder);
    try t.expectEqualSlices(u8, &value.computeKeyHash(), &result.computeKeyHash());
    try t.expect(@hasField(sample.MutableNames, "KEY_FIELD_MASK"));
    try t.expect(@hasField(sample.NestedNames, "deserializeSelected"));
}

test "direct and aliased bitset members forward the allocator in all readers" {
    inline for (.{ sample.Direct, sample.Indirect }) |S| {
        var buffer: [32]u8 = undefined;
        var w = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, .little);
        try w.writeEncapHeader();
        try S.serialize(&w, .{ .flags = .{ .a = 3, .b = 10 } });
        try t.expectEqualSlices(u8, &.{0xa3}, w.bytes()[4..]);
        inline for (.{ S.deserializeInto, S.deserializeKeyValueInto }) |read| {
            var r = try cdr.CdrReader.init(w.bytes());
            var value: S = .{};
            try read(&value, &r, t.allocator);
            try t.expectEqual(3, value.flags.a);
            try t.expectEqual(10, value.flags.b);
        }
        var r = try cdr.CdrReader.init(w.bytes());
        var value: S = .{};
        try S.deserializeSelected(&r, 1, &value, t.allocator);
        try t.expectEqual(10, value.flags.b);
    }
}

test "bitset reserved fields keep wire positions in both byte orders" {
    const P = sample.Padded;
    try t.expectEqual(12, @bitSizeOf(P));
    try t.expectEqual(8, @bitOffsetOf(P, "c"));
    inline for (.{ .little, .big }) |order| {
        var buffer: [16]u8 = undefined;
        var w = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, order);
        try w.writeEncapHeader();
        try P.serialize(&w, .{ .a = 3, .c = 10 });
        const expected = if (order == .little) [_]u8{ 3, 10 } else [_]u8{ 10, 3 };
        try t.expectEqualSlices(u8, &expected, w.bytes()[4..]);
        // Reserved bits received from a peer survive a read and rewrite.
        buffer[if (order == .little) 4 else 5] |= 0x50;
        var r = try cdr.CdrReader.init(w.bytes());
        var decoded: P = .{};
        try P.deserializeInto(&decoded, &r, t.allocator);
        try t.expectEqual(3, decoded.a);
        try t.expectEqual(10, decoded.c);
        var copy: [16]u8 = undefined;
        var out = cdr.RuntimeWriter.initFixed(&copy, .xcdr2, order);
        try out.writeEncapHeader();
        try P.serialize(&out, decoded);
        try t.expectEqualSlices(u8, w.bytes(), out.bytes());
    }
}

test "a bitset holds each name of a bitfield, and its base's fields first" {
    const P = sample.Packed;
    try t.expectEqual(48, @bitSizeOf(P));
    try t.expectEqual(3, @bitOffsetOf(P, "y"));
    try t.expectEqual(8, @bitOffsetOf(P, "z"));
    inline for (.{ .little, .big }) |order| {
        var buffer: [16]u8 = undefined;
        var w = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, order);
        try w.writeEncapHeader();
        try P.serialize(&w, .{ .x = 5, .y = 3, .z = 0x8000000001 });
        var expected: [8]u8 = undefined;
        std.mem.writeInt(u64, &expected, 0x80000000011D, order);
        try t.expectEqualSlices(u8, &expected, w.bytes()[4..]);
        var r = try cdr.CdrReader.init(w.bytes());
        var decoded: P = .{};
        try P.deserializeInto(&decoded, &r, t.allocator);
        try t.expectEqual(P{ .x = 5, .y = 3, .z = 0x8000000001 }, decoded);
    }
}
