const std = @import("std");
const zidl_cdr = @import("zidl_cdr");
const M = @import("fixture").MutableWire;
const testing = std.testing;

var sample_items = [_]M.Leaf{ .{ .tag = 1, .value = 1.5 }, .{ .tag = 2, .value = -2.25 } };

fn sample(maybe: bool) M.Sample {
    return .{
        .id = 7,
        .small = 0xa5,
        .big = 0x0102030405060708,
        .text = "hello",
        .items = .{ ._maximum = 2, ._length = 2, ._buffer = &sample_items },
        .numbers = .{ .values = .{ 42, 43 } },
        .maybe = if (maybe) 3.5 else null,
        .far = -3,
        .last = .{ .tag = 9, .value = 0.125 },
    };
}

fn choice(case: i16) M.Choice {
    return switch (case) {
        1 => .{ ._d = 1, ._u = .{ .number = -5 } },
        2 => .{ ._d = 2, ._u = .{ .text = "two" } },
        3 => .{ ._d = 3, ._u = .{ .node = .{ .tag = 4, .value = 8.0 } } },
        else => .{ ._d = 4, ._u = .{ .grid = .{ 0x0102030405060708, 9 } } },
    };
}

fn wrapper(variant: u8) M.Wrapper {
    return .{ .pick = choice(@intCast(variant / 2 + 1)), .other = if (variant % 2 == 1) choice(2) else null };
}

const holder: M.Holder = .{ .lead = 0x11, .inner = .{ .tag = 3, .value = 2.5 }, .tail = 0x1122334455667788 };

fn release(comptime T: type, v: *T, allocator: std.mem.Allocator) void {
    if (@hasDecl(T, "deinit")) v.deinit(allocator);
}

fn encode(comptime T: type, key: bool, w: anytype, v: T) !void {
    if (key) try T.serializeKeyValue(w, v) else try T.serialize(w, v);
}

fn decodeInto(comptime T: type, key: bool, out: *T, r: anytype, allocator: std.mem.Allocator) !void {
    if (key) try T.deserializeKeyValueInto(out, r, allocator) else try T.deserializeInto(out, r, allocator);
}

/// Decodes `input` and writes it again: the result must be `exact`.
fn roundTrip(comptime T: type, key: bool, input: []const u8, exact: []const u8, allocator: std.mem.Allocator) !void {
    var r = try zidl_cdr.CdrReader.init(input);
    var out: T = .{};
    defer release(T, &out, allocator);
    try decodeInto(T, key, &out, &r, allocator);
    try testing.expectEqual(input.len, r.pos);
    var buf: [1024]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&buf, r.xcdr_version, r.byte_order);
    try w.writeBytes(exact[0..4]);
    w.resetPayload();
    try encode(T, key, &w, out);
    try testing.expectEqualSlices(u8, exact, buf[0..w.len]);
}

fn check(comptime T: type, comptime key: bool, v: T, exact: []const u8, loose: []const u8) !void {
    const version: zidl_cdr.XcdrVersion = if (exact[1] < 4) .xcdr1 else .xcdr2;
    const order: zidl_cdr.ByteOrder = if (exact[1] % 2 == 1) .little else .big;
    var buf: [1024]u8 = undefined;

    // The encapsulation identifier follows the top-level type (Table 35).
    var head = zidl_cdr.RuntimeWriter.initFixed(&buf, version, order);
    if (T == M.Holder) try head.writeEncapHeader() else try head.writeEncapHeaderMutable();
    try testing.expectEqualSlices(u8, exact[0..4], buf[0..4]);

    for (0..2) |mode| {
        var w = if (mode == 0) zidl_cdr.RuntimeWriter.initFixed(&buf, version, order) else zidl_cdr.RuntimeWriter.initCounting(version, order);
        try w.writeBytes(exact[0..4]);
        w.resetPayload();
        try encode(T, key, &w, v);
        try testing.expectEqual(exact.len, w.len);
        if (mode == 0) try testing.expectEqualSlices(u8, exact, buf[0..w.len]);
    }
    for (4..exact.len) |cap| {
        var w = zidl_cdr.RuntimeWriter.initFixed(buf[0..cap], version, order);
        try w.writeBytes(exact[0..4]);
        w.resetPayload();
        try testing.expectError(error.Overflow, encode(T, key, &w, v));
        try testing.expect(w.len <= cap);
    }

    for ([_][]const u8{ exact, loose }) |input| {
        try roundTrip(T, key, input, exact, testing.allocator);
        const Runner = struct {
            fn run(allocator: std.mem.Allocator, in: []const u8, out: []const u8) anyerror!void {
                try roundTrip(T, key, in, out, allocator);
            }
        };
        try testing.checkAllAllocationFailures(testing.allocator, Runner.run, .{ input, exact });

        var strict = try zidl_cdr.CdrReader.init(input);
        var validated: T = .{};
        defer release(T, &validated, testing.allocator);
        if (key) {
            strict.strict_validation = true;
            try T.deserializeKeyValueInto(&validated, &strict, testing.allocator);
        } else try T.deserializeValidated(&validated, &strict, testing.allocator);
        try testing.expectEqual(input.len, strict.pos);

        if (!key) {
            var r = try zidl_cdr.CdrReader.init(input);
            try T.skip(&r);
            try testing.expectEqual(input.len, r.pos);
        }

        for (4..input.len) |n| {
            var r = try zidl_cdr.CdrReader.init(input[0..n]);
            var partial: T = .{};
            defer release(T, &partial, testing.allocator);
            if (decodeInto(T, key, &partial, &r, testing.allocator)) |_| return error.AcceptedTruncation else |_| {}
            try testing.expectEqual(input.ptr, r.data.ptr);
            try testing.expectEqual(n, r.data.len);
        }
    }
}

test "generated mutable codecs match independent PL_CDR and PL_CDR2 vectors" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next().?;
        const variant = try std.fmt.parseInt(u8, fields.next().?, 10);
        _ = fields.next(); // version: the encapsulation identifier says it
        _ = fields.next(); // byte order: likewise
        var a: [1024]u8 = undefined;
        var b: [1024]u8 = undefined;
        const exact = try std.fmt.hexToBytes(&a, fields.next().?);
        const loose = try std.fmt.hexToBytes(&b, fields.next().?);
        if (std.mem.eql(u8, name, "Sample")) {
            try check(M.Sample, false, sample(variant == 1), exact, loose);
        } else if (std.mem.eql(u8, name, "SampleKey")) {
            try check(M.Sample, true, sample(false), exact, loose);
        } else if (std.mem.eql(u8, name, "Holder")) {
            try check(M.Holder, false, holder, exact, loose);
        } else try check(M.Wrapper, false, wrapper(variant), exact, loose);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 48), count);
}

/// The index of the space after a row's first `n` fields.
fn fieldsEnd(line: []const u8, n: usize) usize {
    var seen: usize = 0;
    for (line, 0..) |c, i| {
        if (c != ' ') continue;
        seen += 1;
        if (seen == n) return i;
    }
    return line.len;
}

// Encodings of the same values by an independent XTypes implementation
// (`reference.txt`), with other choices peers make: XCDR1 lengths padded to 4
// as XTypes 1.1 had them, no FLAG_MUST_UNDERSTAND on a key member, and XCDR2
// lengths in NEXTINTs where ours fit in the EMHEADER.
test "independent reference encodings decode to the same values" {
    var exact_rows = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    var count: usize = 0;
    var refs = std.mem.tokenizeScalar(u8, @embedFile("reference.txt"), '\n');
    while (refs.next()) |line| {
        const key_end = fieldsEnd(line, 4);
        exact_rows.reset();
        const exact_line = while (exact_rows.next()) |row| {
            if (std.mem.startsWith(u8, row, line[0 .. key_end + 1])) break row;
        } else return error.MissingVector;
        var a: [1024]u8 = undefined;
        var b: [1024]u8 = undefined;
        var exact_fields = std.mem.tokenizeScalar(u8, exact_line[key_end + 1 ..], ' ');
        const exact = try std.fmt.hexToBytes(&a, exact_fields.next().?);
        const reference = try std.fmt.hexToBytes(&b, line[key_end + 1 ..]);
        if (std.mem.startsWith(u8, line, "Sample ")) {
            try roundTrip(M.Sample, false, reference, exact, testing.allocator);
        } else if (std.mem.startsWith(u8, line, "Holder ")) {
            try roundTrip(M.Holder, false, reference, exact, testing.allocator);
        } else try roundTrip(M.Wrapper, false, reference, exact, testing.allocator);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 36), count);
}

test "a decoded XCDR1 sample has its values" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Sample 1 1 0 ")) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        for (0..5) |_| _ = fields.next();
        var b: [1024]u8 = undefined;
        const loose = try std.fmt.hexToBytes(&b, fields.next().?);
        var r = try zidl_cdr.CdrReader.init(loose);
        var out: M.Sample = .{};
        defer out.deinit(testing.allocator);
        try M.Sample.deserializeInto(&out, &r, testing.allocator);
        try testing.expectEqual(@as(i32, 7), out.id);
        try testing.expectEqualSlices(u8, "hello", out.text);
        try testing.expectEqual(@as(u32, 2), out.items._length);
        try testing.expectEqual(@as(f64, -2.25), out.items._buffer.?[1].value);
        try testing.expectEqual(@as(?f64, 3.5), out.maybe);
        try testing.expectEqual(@as(i16, -3), out.far);
        try testing.expectEqual(@as(f64, 0.125), out.last.value);
        return;
    }
    return error.MissingVector;
}

test "an unknown must-understand member makes an XCDR1 sample unreadable" {
    // Leaf { tag = 1 } followed by member 0x1234 with FLAG_MUST_UNDERSTAND.
    const bytes = [_]u8{
        0x00, 0x03, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00,
        0x01, 0x00, 0x00, 0x00,
        0x34, 0x52, 0x04, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x02, 0x7f, 0x00, 0x00,
    };
    var r = try zidl_cdr.CdrReader.init(&bytes);
    var out: M.Leaf = .{};
    try testing.expectError(error.UnknownMustUnderstand, M.Leaf.deserializeInto(&out, &r, testing.allocator));
}

test "an XCDR1 list without its end is truncated" {
    const bytes = [_]u8{ 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00 };
    var r = try zidl_cdr.CdrReader.init(&bytes);
    var out: M.Leaf = .{};
    try testing.expectError(error.EndOfStream, M.Leaf.deserializeInto(&out, &r, testing.allocator));
}

test "PID_IGNORE is skipped even with FLAG_MUST_UNDERSTAND" {
    // Leaf { tag = 1, value = 2.0 } after a must-understand PID_IGNORE.
    const bytes = [_]u8{
        0x00, 0x03, 0x00, 0x00,
        0x03, 0x7f, 0x04, 0x00,
        0xde, 0xad, 0xbe, 0xef,
        0x00, 0x00, 0x01, 0x00,
        0x01, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x08, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x40,
        0x02, 0x3f, 0x00, 0x00,
    };
    var r = try zidl_cdr.CdrReader.init(&bytes);
    var out: M.Leaf = .{};
    try M.Leaf.deserializeInto(&out, &r, testing.allocator);
    try testing.expectEqual(@as(u8, 1), out.tag);
    try testing.expectEqual(@as(f64, 2.0), out.value);
    try testing.expectEqual(bytes.len, r.pos);
}
