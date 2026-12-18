const std = @import("std");
const testing = std.testing;
const zidl_cdr = @import("zidl_cdr");
const fixture = @import("fixture");

test "deserializeSelected: extracts a non-leading @key, skips large non-key members" {
    var buf_fixed: [1 << 16]u8 = undefined;
    var writer = zidl_cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try writer.writeEncapHeaderDelimited();
    const big: [4096]u8 = @splat(0xAB);
    try fixture.KeyedBlob.serialize(&writer, .{
        .prefix = "a-prefix-that-should-be-skipped",
        .id = 0x0BADF00D,
        .blob = .{ ._buffer = @constCast(&big), ._length = big.len, ._maximum = big.len, ._release = false },
    });

    var reader = try zidl_cdr.CdrReader.init(writer.bytes());
    var out: fixture.KeyedBlob = undefined;
    try fixture.KeyedBlob.deserializeSelected(&reader, fixture.KeyedBlob.KEY_FIELD_MASK, &out, testing.allocator);
    defer fixture.KeyedBlob.deinitSelected(&out, fixture.KeyedBlob.KEY_FIELD_MASK, testing.allocator);

    try testing.expectEqual(@as(i32, 0x0BADF00D), out.id); // the @key, decoded
    try testing.expectEqual(@as(usize, 0), out.prefix.len); // preceding non-key: skipped, stayed zeroed
    try testing.expectEqual(@as(u32, 0), out.blob._length); // trailing non-key: skipped
    // KEY_FIELD_MASK is exactly bit 1 (id is the 2nd member).
    try testing.expectEqual(@as(fixture.KeyedBlob.FieldMask, 1 << 1), fixture.KeyedBlob.KEY_FIELD_MASK);
}

test "computeKeyHashFromCdr: full ALIVE payload with a non-leading @key hashes correctly" {
    // Regression for the bug computeKeyHashFromCdr/computeKeyHashFromCdrKeyOnly
    // were split to fix: the key-only decoder (deserializeKeyInto) assumes the
    // wire bytes are *just* the key fields, back to back. Fed a full sample
    // instead, it can't skip `prefix` first, so it would misread `id`'s bytes
    // out of `prefix`'s length prefix/content. computeKeyHashFromCdr uses
    // deserializeSelected(KEY_FIELD_MASK) instead, which skips non-key members
    // properly regardless of where `@key` sits.
    var buf_fixed: [1 << 16]u8 = undefined;
    var writer = zidl_cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try writer.writeEncapHeaderDelimited();
    const value = fixture.KeyedBlob{
        .prefix = "a-prefix-that-should-be-skipped",
        .id = 0x0BADF00D,
        .blob = .{},
    };
    try fixture.KeyedBlob.serialize(&writer, value);

    const alloc: std.mem.Allocator = testing.allocator;
    const got = fixture.KeyedBlob.computeKeyHashFromCdr(@ptrCast(@constCast(&alloc)), writer.bytes());
    const want = fixture.KeyedBlob.computeKeyHash(&value);
    try testing.expectEqualSlices(u8, &want, &got);
}

test "computeKeyHashFromCdrKeyOnly: genuine key-only payload with a non-leading @key hashes correctly" {
    // The key-only decoder's own contract (wire bytes are *just* the @key
    // members) is unambiguous regardless of position -- serializeKey never
    // emits non-key bytes to skip over. This is what the removed
    // @compileError used to block outright for a non-leading @key on a
    // @final struct; KeyedBlob is @appendable, but the underlying decode
    // logic is the same "no skip needed" reasoning either way.
    var buf_fixed: [1 << 16]u8 = undefined;
    var writer = zidl_cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try writer.writeEncapHeaderDelimited();
    const value = fixture.KeyedBlob{
        .prefix = "irrelevant-to-a-key-only-payload",
        .id = 0x0BADF00D,
        .blob = .{},
    };
    try fixture.KeyedBlob.serializeKey(&writer, value);

    const alloc: std.mem.Allocator = testing.allocator;
    const got = fixture.KeyedBlob.computeKeyHashFromCdrKeyOnly(@ptrCast(@constCast(&alloc)), writer.bytes());
    const want = fixture.KeyedBlob.computeKeyHash(&value);
    try testing.expectEqualSlices(u8, &want, &got);
}

test "selected readers preserve enclosing limits and skip future appendable fields" {
    var bytes = [_]u8{ 0, 9, 0, 0, 8, 0, 0, 0, 42, 0, 0, 0, 99, 0, 0, 0, 7, 0, 0, 0 };
    var reader = try zidl_cdr.CdrReader.init(&bytes);
    var out: fixture.IntOnly = .{};
    try fixture.IntOnly.deserializeSelected(&reader, 1, &out, testing.allocator);
    try testing.expectEqual(@as(i32, 42), out.seq_num);
    try testing.expectEqual(@as(usize, 16), reader.pos);
    try testing.expectEqual(bytes.len, reader.data.len);
    bytes[4] = 2;
    reader = try zidl_cdr.CdrReader.init(&bytes);
    try testing.expectError(error.EndOfStream, fixture.IntOnly.deserializeSelected(&reader, 1, &out, testing.allocator));
    try testing.expect(reader.pos <= 10);
    try testing.expectEqual(bytes.len, reader.data.len);
}

test "selected nested keys read full samples while key-only reads retain projection" {
    const value: fixture.KeyOuter = .{ .inner = .{ .ignored = 99, .id = 42 }, .tail = 7 };
    const allocator = testing.allocator;
    const expected = try fixture.KeyOuter.computeKeyHashChecked(&value);
    inline for (.{ .xcdr1, .xcdr2 }) |version| {
        var bytes_fixed: [1 << 16]u8 = undefined;
        var writer = zidl_cdr.RuntimeWriter.initFixed(&bytes_fixed, version, .little);
        try writer.writeEncapHeader();
        try fixture.KeyOuter.serialize(&writer, value);
        var reader = try zidl_cdr.CdrReader.init(writer.bytes());
        var selected: fixture.KeyOuter = .{};
        try fixture.KeyOuter.deserializeSelected(&reader, fixture.KeyOuter.KEY_FIELD_MASK, &selected, allocator);
        try testing.expectEqual(@as(i32, 42), selected.inner.id);
        try testing.expectEqual(@as(i32, 7), selected.tail);
        try testing.expectEqual(writer.bytes().len, reader.pos);
        try testing.expectEqual(expected, fixture.KeyOuter.computeKeyHashFromCdr(@ptrCast(@constCast(&allocator)), writer.bytes()));

        writer = zidl_cdr.RuntimeWriter.initFixed(&bytes_fixed, version, .little);
        try writer.writeEncapHeader();
        try fixture.KeyOuter.serializeKey(&writer, value);
        reader = try zidl_cdr.CdrReader.init(writer.bytes());
        var key: fixture.KeyOuter = .{};
        try fixture.KeyOuter.deserializeKeyInto(&key, &reader, allocator);
        try testing.expectEqual(@as(i32, 0), key.inner.ignored);
        try testing.expectEqual(@as(i32, 42), key.inner.id);
        try testing.expectEqual(@as(i32, 7), key.tail);
        try testing.expectEqual(writer.bytes().len, reader.pos);
    }
}

test "a keyless struct can project nested key values" {
    var bytes: [16]u8 = undefined;
    var writer = zidl_cdr.RuntimeWriter.initFixed(&bytes, .xcdr2, .little);
    const value: fixture.KeylessBridge = .{ .inner = .{ .ignored = 99, .id = 42 } };
    try fixture.KeylessBridge.serializeKeyValue(&writer, value);
    try testing.expectEqualSlices(u8, &.{ 42, 0, 0, 0 }, bytes[0..writer.len]);
}

test "empty topic has no selectable fields" {
    const T = fixture.Empty;
    try testing.expect(T.fieldIndex("id") == null);
    var r = try zidl_cdr.CdrReader.init(&.{ 0, 1, 0, 0 });
    var out: T = .{};
    try T.deserializeSelected(&r, 0, &out, testing.allocator);
    defer out.deinitSelected(0, testing.allocator);
    try testing.expectEqual(@as(usize, 4), r.pos);
}
