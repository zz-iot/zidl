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
