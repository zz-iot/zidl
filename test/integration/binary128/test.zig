const std = @import("std");
const cdr = @import("zidl_cdr");
const Wide = @import("wide").Data;
const testing = std.testing;

const one_plus_ulp: u128 = 0x3fff_0000_0000_0000_0000_0000_0000_0001;
const negative_zero: u128 = 0x8000_0000_0000_0000_0000_0000_0000_0000;
const payload_nan: u128 = 0x7fff_8000_0123_4567_89ab_cdef_1234_5678;

test "lossless defaults, scalar and collection codecs, counting, and structural skip" {
    const seq = [_]f128{@bitCast(@as(u128, 1))};
    const sample: Wide.Sample = .{
        .marker = 0xab,
        .array = .{ @bitCast(negative_zero), @bitCast(payload_nan) },
        .sequenceValues = try @FieldType(Wide.Sample, "sequenceValues").fromSlice(&seq),
    };
    try testing.expectEqual(one_plus_ulp, @as(u128, @bitCast(sample.value)));

    var vectors = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    for ([_]cdr.XcdrVersion{ .xcdr1, .xcdr2 }) |version| {
        for ([_]cdr.ByteOrder{ .big, .little }) |order| {
            var expected: [84]u8 = undefined;
            const hex = vectors.next() orelse return error.MissingVector;
            const wire = try std.fmt.hexToBytes(expected[0 .. hex.len / 2], hex);

            var buffer: [84]u8 = undefined;
            var writer = cdr.RuntimeWriter.initFixed(&buffer, version, order);
            try writer.writeEncapHeader();
            try Wide.Sample.serialize(&writer, sample);
            try testing.expectEqualSlices(u8, wire, writer.bytes());

            var count = cdr.RuntimeWriter.initCounting(version, order);
            try count.writeEncapHeader();
            try Wide.Sample.serialize(&count, sample);
            try testing.expectEqual(wire.len, count.len);

            var reader = try cdr.CdrReader.init(wire);
            var decoded: Wide.Sample = .{};
            try Wide.Sample.deserializeInto(&decoded, &reader, testing.allocator);
            try testing.expectEqual(one_plus_ulp, @as(u128, @bitCast(decoded.value)));
            try testing.expectEqual(negative_zero, @as(u128, @bitCast(decoded.array[0])));
            try testing.expectEqual(payload_nan, @as(u128, @bitCast(decoded.array[1])));
            try testing.expectEqual(@as(u128, 1), @as(u128, @bitCast(decoded.sequenceValues.slice()[0])));
            try testing.expectEqual(wire.len, reader.pos);
            reader = try cdr.CdrReader.init(wire);
            try Wide.Sample.skip(&reader);
            try testing.expectEqual(wire.len, reader.pos);
        }
    }
}

test "generated collections still accept scalar-only readers and writers" {
    const ScalarWriter = struct {
        inner: cdr.RuntimeWriter,

        pub fn writeU8(self: *@This(), value: u8) !void {
            try self.inner.writeU8(value);
        }
        pub fn writeU32(self: *@This(), value: u32) !void {
            try self.inner.writeU32(value);
        }
        pub fn writeF128(self: *@This(), value: f128) !void {
            try self.inner.writeF128(value);
        }
    };
    const ScalarReader = struct {
        inner: cdr.CdrReader,

        pub fn readU8(self: *@This()) !u8 {
            return self.inner.readU8();
        }
        pub fn readU32(self: *@This()) !u32 {
            return self.inner.readU32();
        }
        pub fn readF128(self: *@This()) !f128 {
            return self.inner.readF128();
        }
        pub fn skipPrimitives(self: *@This(), count: usize, width: usize) !void {
            if (width > 8) return error.InvalidPrimitiveSize;
            try self.inner.skipPrimitives(count, width);
        }
    };
    var seq = [_]f128{@bitCast(one_plus_ulp)};
    const sample: Wide.Sample = .{
        .marker = 0xab,
        .array = .{ @bitCast(negative_zero), @bitCast(payload_nan) },
        .sequenceValues = try @FieldType(Wide.Sample, "sequenceValues").fromSlice(&seq),
    };
    var bulk_buffer: [84]u8 = undefined;
    var scalar_buffer: [84]u8 = undefined;
    var writer = cdr.RuntimeWriter.initFixed(&bulk_buffer, .xcdr2, .little);
    var scalar = ScalarWriter{ .inner = cdr.RuntimeWriter.initFixed(&scalar_buffer, .xcdr2, .little) };
    try writer.writeEncapHeader();
    try scalar.inner.writeEncapHeader();
    try Wide.Sample.serialize(&writer, sample);
    try Wide.Sample.serialize(&scalar, sample);
    try testing.expectEqualSlices(u8, writer.bytes(), scalar.inner.bytes());

    var reader = ScalarReader{ .inner = try cdr.CdrReader.init(scalar.inner.bytes()) };
    var decoded: Wide.Sample = .{};
    try Wide.Sample.deserializeInto(&decoded, &reader, testing.allocator);
    try testing.expectEqual(scalar.inner.len, reader.inner.pos);
    try testing.expectEqual(@as([2]u128, @bitCast(sample.array)), @as([2]u128, @bitCast(decoded.array)));
    try testing.expectEqual(one_plus_ulp, @as(u128, @bitCast(decoded.sequenceValues.slice()[0])));

    scalar.inner = cdr.RuntimeWriter.initFixed(&scalar_buffer, .xcdr2, .little);
    try scalar.inner.writeEncapHeader();
    try Wide.Unbounded.serialize(&scalar, .{
        .values = .{ ._length = seq.len, ._maximum = seq.len, ._buffer = &seq },
    });
    reader.inner = try cdr.CdrReader.init(scalar.inner.bytes());
    var unbounded: Wide.Unbounded = .{};
    defer unbounded.deinit(testing.allocator);
    try Wide.Unbounded.deserializeInto(&unbounded, &reader, testing.allocator);
    try testing.expectEqual(@as(u32, seq.len), unbounded.values._length);
    try testing.expectEqual(one_plus_ulp, @as(u128, @bitCast(unbounded.values._buffer.?[0])));
}

test "truncated unbounded binary128 sequence fails before allocation" {
    const values = [_]f128{@bitCast(one_plus_ulp)};
    var buffer: [32]u8 = undefined;
    var writer = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, .little);
    try writer.writeEncapHeader();
    try writer.writeU32(values.len);
    try writer.writeF128Array(&values);
    var reader = try cdr.CdrReader.init(writer.bytes()[0 .. writer.len - 1]);
    var decoded: Wide.Unbounded = .{};
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.EndOfStream, Wide.Unbounded.deserializeInto(&decoded, &reader, failing.allocator()));
}

test "mutable binary128 uses NEXTINT and canonical keys are bit exact" {
    const sample: Wide.Mutable = .{ .keyValue = @bitCast(payload_nan), .optionalValue = @bitCast(negative_zero) };
    var buffer: [64]u8 = undefined;
    var writer = cdr.RuntimeWriter.initFixed(&buffer, .xcdr2, .little);
    try writer.writeEncapHeaderMutable();
    try Wide.Mutable.serialize(&writer, sample);
    var vectors = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    for (0..4) |_| _ = vectors.next();
    const hex = vectors.next() orelse return error.MissingVector;
    var expected_wire: [56]u8 = undefined;
    try testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&expected_wire, hex), writer.bytes());
    var reader = try cdr.CdrReader.init(writer.bytes());
    var decoded: Wide.Mutable = .{};
    try Wide.Mutable.deserializeInto(&decoded, &reader, testing.allocator);
    try testing.expectEqual(payload_nan, @as(u128, @bitCast(decoded.keyValue)));
    try testing.expectEqual(negative_zero, @as(u128, @bitCast(decoded.optionalValue.?)));

    var key = cdr.KeyHashWriter.init();
    try Wide.Mutable.serializeKeyHolder(&key, sample);
    var expected: [16]u8 = undefined;
    std.mem.writeInt(u128, &expected, payload_nan, .big);
    try testing.expectEqual(expected, key.finalForType(false));
    try testing.expectEqual(expected, try Wide.Mutable.computeKeyHashChecked(&sample));
}
