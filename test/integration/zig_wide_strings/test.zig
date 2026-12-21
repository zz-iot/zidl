//! Wide strings in generated Zig structs, under `std.testing.allocator`: a
//! decoded wstring member, a sequence of them and an optional one are owned,
//! cloned and freed; a wstring @default is a static UTF-16 literal that a
//! default-constructed struct's deinit leaves alone.
const std = @import("std");
const t = std.testing;
const cdr = @import("zidl_cdr");
const fixture = @import("fixture").wide;
const Wide = fixture.Wide;

fn units(comptime s: []const u8) []const u16 {
    return comptime blk: {
        var out: [s.len]u16 = undefined;
        for (s, 0..) |c, i| out[i] = c;
        const final = out;
        break :blk &final;
    };
}

test "a default-constructed struct frees nothing it does not own" {
    var d: Wide = .{};
    try t.expectEqualSlices(u16, units("dflt"), d.fallback);
    try t.expectEqualSlices(u16, units("bnd"), d.bounded_wide.slice());
    try t.expectEqualStrings("abc", d.bounded_text.slice());
    var copy = try d.clone(t.allocator);
    try t.expectEqualSlices(u16, units("dflt"), copy.fallback);
    copy.deinit(t.allocator);
    d.deinit(t.allocator);
}

test "a view frees a wide string member only once it no longer holds its static default" {
    // Default-constructed: the static default is left alone.
    var empty: Wide.View = .{};
    try t.expectEqualSlices(u16, units("dflt"), empty.fallback);
    empty.deinit(t.allocator);

    var buf_fixed: [1 << 16]u8 = undefined;
    var w = cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try w.writeEncapHeaderDelimited();
    try Wide.serialize(&w, .{ .text = units("hi"), .fallback = units("decoded") });

    // Decoded: the view owns it, and deinit frees it.
    var r = try cdr.CdrReader.init(w.bytes());
    var view: Wide.View = .{};
    try Wide.deserializeView(&view, &r, t.allocator);
    try t.expectEqualSlices(u16, units("decoded"), view.fallback);
    view.deinit(t.allocator);

    // A decode that fails before reaching it leaves the default alone too.
    r = try cdr.CdrReader.init(w.bytes()[0..6]);
    var failed: Wide.View = .{};
    if (Wide.deserializeView(&failed, &r, t.allocator)) |_| return error.DecodedTruncatedSample else |_| {}
}

test "a key hash that fails to decode leaves a static default alone" {
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try w.writeEncapHeader();
    try fixture.Keyed.serialize(&w, .{ .id = units("abc"), .value = 1 });
    var alloc: std.mem.Allocator = t.allocator;
    // Whole, it hashes; cut inside the key, it does not, and frees nothing static.
    _ = fixture.Keyed.computeKeyHashFromCdr(@ptrCast(&alloc), w.bytes());
    _ = fixture.Keyed.computeKeyHashFromCdr(@ptrCast(&alloc), w.bytes()[0..6]);
}

test "a sequence element with a zero unit inside is refused, not truncated" {
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr1, .little);
    try w.writeEncapHeader();
    try fixture.OneLine.serialize(&w, .{ .count = 1, .item = &.{ 'a', 0, 'b' } });
    var r = try cdr.CdrReader.init(w.bytes());
    var out: fixture.Lines = .{};
    try t.expectError(error.InvalidString, fixture.Lines.deserializeInto(&out, &r, t.allocator));
    out.deinit(t.allocator);
}

test "wide strings round-trip, clone and free, in both XCDR versions" {
    inline for (.{ cdr.XcdrVersion.xcdr1, cdr.XcdrVersion.xcdr2 }) |version| {
        var first = [_:0]u16{ 'a', 'b' };
        // A supplementary character: a surrogate pair.
        var second = [_:0]u16{ 0xD83D, 0xDE00 };
        var lines = [_][*:0]const u16{ &first, &second };
        const value: Wide = .{ .text = units("hello"), .lines = .{ ._length = 2, ._maximum = 2, ._buffer = &lines }, .note = units("note") };

        var buf_fixed: [1 << 16]u8 = undefined;
        var w = cdr.RuntimeWriter.initFixed(&buf_fixed, version, .little);
        try w.writeEncapHeaderDelimited();
        try Wide.serialize(&w, value);

        var r = try cdr.CdrReader.init(w.bytes());
        var out: Wide = .{};
        try Wide.deserializeInto(&out, &r, t.allocator);
        defer out.deinit(t.allocator);
        try t.expectEqualSlices(u16, units("hello"), out.text);
        try t.expectEqual(@as(u32, 2), out.lines._length);
        try t.expectEqualSlices(u16, &first, std.mem.span(out.lines._buffer.?[0]));
        try t.expectEqualSlices(u16, &second, std.mem.span(out.lines._buffer.?[1]));
        try t.expectEqualSlices(u16, units("dflt"), out.fallback);
        try t.expectEqualSlices(u16, units("note"), out.note.?);
        try t.expectEqualSlices(u16, units("bnd"), out.bounded_wide.slice());
        try t.expectEqualStrings("abc", out.bounded_text.slice());

        var copy = try out.clone(t.allocator);
        defer copy.deinit(t.allocator);
        try t.expect(copy.text.ptr != out.text.ptr);
        try t.expectEqualSlices(u16, &second, std.mem.span(copy.lines._buffer.?[1]));

        // A failed decode leaves nothing allocated.
        r = try cdr.CdrReader.init(w.bytes()[0 .. w.bytes().len - 1]);
        var failed: Wide = .{};
        if (Wide.deserializeInto(&failed, &r, t.allocator)) |_| return error.DecodedTruncatedSample else |_| {}
    }
}

test "named wide strings use UTF-16 and defaults remain borrowed until cloned" {
    const literals = @import("fixture").literals;
    const expected = [_]u16{ 'H', 'i', 0xd83d, 0xde00 };
    try t.expectEqualSlices(u16, &expected, literals.Greeting);
    try t.expectEqual(0, literals.Empty.len);
    var value: literals.Holder = .{};
    defer value.deinit(t.allocator);
    try t.expectEqualSlices(u16, &expected, value.text);
    try t.expectEqualSlices(u16, &expected, value.bounded.slice());
    try t.expectEqual(0, value.blank.len);
    var copy = try value.clone(t.allocator);
    defer copy.deinit(t.allocator);
    try t.expectEqualSlices(u16, &expected, copy.text);
    try t.expect(copy.text.ptr != value.text.ptr);
    var scoped: @import("fixture").other.Scoped = .{};
    defer scoped.deinit(t.allocator);
    try t.expectEqualSlices(u16, &expected, scoped.text);
}
