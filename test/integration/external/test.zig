// @external members in generated Zig (XTypes 1.3 §7.3.1.2.1.4): a pointer
// the value owns, which changes how a member is held but not how it is
// encoded. Each external type is checked against its inline twin's bytes in
// both encodings and byte orders, and its ownership against the testing
// allocator, which fails a test on any leak or double free.

const std = @import("std");
const testing = std.testing;
const zidl_cdr = @import("zidl_cdr");
const fx = @import("fixture").X;

const Kind = enum { final, appendable, mutable };

const encodings = [_]struct { v: zidl_cdr.XcdrVersion, o: zidl_cdr.ByteOrder }{
    .{ .v = .xcdr1, .o = .little },
    .{ .v = .xcdr1, .o = .big },
    .{ .v = .xcdr2, .o = .little },
    .{ .v = .xcdr2, .o = .big },
};

fn encode(comptime T: type, value: T, kind: Kind, v: zidl_cdr.XcdrVersion, o: zidl_cdr.ByteOrder, buf: []u8) ![]const u8 {
    var w = zidl_cdr.RuntimeWriter.initFixed(buf, v, o);
    switch (kind) {
        .final => try w.writeEncapHeader(),
        .appendable => try w.writeEncapHeaderDelimited(),
        .mutable => try w.writeEncapHeaderMutable(),
    }
    try T.serialize(&w, value);
    return w.bytes();
}

fn decode(comptime T: type, bytes: []const u8, alloc: std.mem.Allocator) !T {
    var reader = try zidl_cdr.CdrReader.init(bytes);
    var out: T = .{};
    try T.deserializeValidated(&out, &reader, alloc);
    return out;
}

/// Encodes `ext` and `inline_value` (the same content), expects the same
/// bytes, then decodes the external form and expects it to encode the same
/// again.
fn expectSameWire(comptime Ext: type, comptime Inline: type, ext: Ext, inline_value: Inline, kind: Kind) !void {
    for (encodings) |e| {
        var ext_buf: [4096]u8 = undefined;
        var inline_buf: [4096]u8 = undefined;
        const ext_bytes = try encode(Ext, ext, kind, e.v, e.o, &ext_buf);
        const inline_bytes = try encode(Inline, inline_value, kind, e.v, e.o, &inline_buf);
        try testing.expectEqualSlices(u8, inline_bytes, ext_bytes);
        var decoded = try decode(Ext, ext_bytes, testing.allocator);
        defer decoded.deinit(testing.allocator);
        var again_buf: [4096]u8 = undefined;
        try testing.expectEqualSlices(u8, ext_bytes, try encode(Ext, decoded, kind, e.v, e.o, &again_buf));
    }
}

test "an external member is encoded as the inline member is, in every extensibility" {
    var a: fx.Leaf = .{ .v = 7, .label = "seven" };
    var b: fx.Leaf = .{ .v = -1, .label = "" };
    try expectSameWire(fx.FinalExt, fx.FinalInline, .{ .a = &a, .b = 3 }, .{ .a = a, .b = 3 }, .final);
    try expectSameWire(fx.AppExt, fx.AppInline, .{ .a = &a, .b = &b }, .{ .a = a, .b = b }, .appendable);
    try expectSameWire(fx.AppExt, fx.AppInline, .{ .a = &a }, .{ .a = a }, .appendable);
    var leaves = [_]fx.Leaf{ a, b };
    var c: @typeInfo(@typeInfo(@FieldType(fx.MutExt, "c")).optional.child).pointer.child = .{ ._maximum = 2, ._length = 2, ._buffer = &leaves };
    try expectSameWire(fx.MutExt, fx.MutInline, .{ .a = &a, .b = &b, .c = &c }, .{ .a = a, .b = b, .c = .{ ._maximum = 2, ._length = 2, ._buffer = &leaves } }, .mutable);
    try expectSameWire(fx.KeyedExt, fx.KeyedInline, .{ .k = &a, .data = 9 }, .{ .k = a, .data = 9 }, .final);
    try expectSameWire(fx.CaseExt, fx.CaseInline, .{ ._d = 1, ._u = .{ .big = &a } }, .{ ._d = 1, ._u = .{ .big = a } }, .final);
    try expectSameWire(fx.CaseExt, fx.CaseInline, .{ ._d = 2, ._u = .{ .small = 5 } }, .{ ._d = 2, ._u = .{ .small = 5 } }, .final);
    try expectSameWire(fx.MutCaseExt, fx.MutCaseInline, .{ ._d = 1, ._u = .{ .big = &a } }, .{ ._d = 1, ._u = .{ .big = a } }, .mutable);
}

test "external arrays and bounded strings are encoded as inline ones are" {
    var leaves = [_]fx.Leaf{ .{ .v = 1, .label = "one" }, .{ .v = 2, .label = "two" } };
    var a = [2][3]i32{ .{ 1, 2, 3 }, .{ 4, 5, 6 } };
    var s = try zidl_cdr.BoundedArray(u8, 8).fromSlice("hi");
    try expectSameWire(fx.ArrExt, fx.ArrInline, .{ .a = &a, .s = &s, .l = &leaves }, .{ .a = a, .s = s, .l = leaves }, .appendable);
    try expectSameWire(fx.ArrExt, fx.ArrInline, .{ .a = &a, .s = &s }, .{ .a = a, .s = s }, .appendable);
    try expectSameWire(fx.ArrCaseExt, fx.ArrCaseInline, .{ ._d = 1, ._u = .{ .pair = &leaves } }, .{ ._d = 1, ._u = .{ .pair = leaves } }, .final);
    try expectSameWire(fx.ArrCaseExt, fx.ArrCaseInline, .{ ._d = 2, ._u = .{ .small = 5 } }, .{ ._d = 2, ._u = .{ .small = 5 } }, .final);
    var buf: [4096]u8 = undefined;
    for (encodings) |e| {
        try expectCleanFailures(fx.ArrExt, try encode(fx.ArrExt, .{ .a = &a, .s = &s, .l = &leaves }, .appendable, e.v, e.o, &buf));
        try expectCleanFailures(fx.ArrCaseExt, try encode(fx.ArrCaseExt, .{ ._d = 1, ._u = .{ .pair = &leaves } }, .final, e.v, e.o, &buf));
    }
}

test "an external key gives the key hash an inline key does" {
    var a: fx.Leaf = .{ .v = 7, .label = "seven" };
    const ext: fx.KeyedExt = .{ .k = &a, .data = 9 };
    const inline_value: fx.KeyedInline = .{ .k = a, .data = 1 };
    const want = fx.KeyedInline.computeKeyHash(&inline_value);
    try testing.expectEqual(want, fx.KeyedExt.computeKeyHash(&ext));
    // From a sample's bytes: the key is decoded, hashed and released.
    for (encodings) |e| {
        var buf: [4096]u8 = undefined;
        const bytes = try encode(fx.KeyedExt, ext, .final, e.v, e.o, &buf);
        var alloc = testing.allocator;
        try testing.expectEqual(want, fx.KeyedExt.computeKeyHashFromCdr(@ptrCast(&alloc), bytes));
    }
}

test "a type contains itself through an external member, and owns every level" {
    // Node -> Wrap -> Node -> Wrap -> Node(leaf), and a three-long list.
    var leaf: fx.Node = .{ ._d = 1, ._u = .{ .as_leaf = .{ .v = 3, .label = "deep" } } };
    var inner: fx.Node = .{ ._d = 2, ._u = .{ .as_wrap = .{ .child = &leaf } } };
    const outer: fx.Node = .{ ._d = 2, ._u = .{ .as_wrap = .{ .child = &inner } } };
    var third: fx.List = .{ .v = 3 };
    var second: fx.List = .{ .v = 2, .next = &third };
    const list: fx.List = .{ .v = 1, .next = &second };
    for (encodings) |e| {
        var buf: [4096]u8 = undefined;
        var node = try decode(fx.Node, try encode(fx.Node, outer, .final, e.v, e.o, &buf), testing.allocator);
        defer node.deinit(testing.allocator);
        const deep = node._u.as_wrap.child.?._u.as_wrap.child.?;
        try testing.expectEqual(@as(u8, 1), deep._d);
        try testing.expectEqualStrings("deep", deep._u.as_leaf.label);

        var got = try decode(fx.List, try encode(fx.List, list, .appendable, e.v, e.o, &buf), testing.allocator);
        defer got.deinit(testing.allocator);
        try testing.expectEqual(@as(i32, 3), got.next.?.next.?.v);
        try testing.expect(got.next.?.next.?.next == null);
    }
}

test "a clone owns copies of every external value" {
    var buf: [4096]u8 = undefined;
    var third: fx.List = .{ .v = 3 };
    var second: fx.List = .{ .v = 2, .next = &third };
    var original = try decode(fx.List, try encode(fx.List, .{ .v = 1, .next = &second }, .appendable, .xcdr2, .little, &buf), testing.allocator);
    var copy = try original.clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expect(copy.next.? != original.next.?);
    original.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 3), copy.next.?.next.?.v);

    var leaf: fx.Leaf = .{ .v = 4, .label = "four" };
    var case_value = try decode(fx.CaseExt, try encode(fx.CaseExt, .{ ._d = 1, ._u = .{ .big = &leaf } }, .final, .xcdr2, .little, &buf), testing.allocator);
    defer case_value.deinit(testing.allocator);
    var case_copy = try case_value.clone(testing.allocator);
    defer case_copy.deinit(testing.allocator);
    try testing.expect(case_copy._u.big.? != case_value._u.big.?);
    try testing.expectEqualStrings("four", case_copy._u.big.?.label);
}

test "a non-optional external member must be set to be encoded" {
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.MissingExternalMember, encode(fx.FinalExt, .{ .b = 3 }, .final, .xcdr2, .little, &buf));
    try testing.expectError(error.MissingExternalMember, encode(fx.Wrap, .{}, .final, .xcdr1, .little, &buf));
    try testing.expectError(error.MissingExternalMember, encode(fx.CaseExt, .{ ._d = 1, ._u = .{ .big = null } }, .final, .xcdr2, .little, &buf));
}

test "a non-optional external member the data leaves out takes its default" {
    var buf: [4096]u8 = undefined;
    const bytes = try encode(fx.MutPartial, .{}, .mutable, .xcdr2, .little, &buf);
    var reader = try zidl_cdr.CdrReader.init(bytes);
    var out: fx.MutExt = .{};
    try fx.MutExt.deserializeInto(&out, &reader, testing.allocator);
    defer out.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), out.a.?.v);
    try testing.expect(out.b == null);
    try testing.expect(out.c != null);

    var union_buf: [256]u8 = undefined;
    const union_bytes = try encode(fx.MutCaseNone, .{ ._d = 1 }, .mutable, .xcdr2, .little, &union_buf);
    var union_reader = try zidl_cdr.CdrReader.init(union_bytes);
    var picked: fx.MutCaseExt = .{};
    try fx.MutCaseExt.deserializeInto(&picked, &union_reader, testing.allocator);
    defer picked.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 1), picked._d);
    try testing.expectEqual(@as(i32, 0), picked._u.big.?.v);

    // A parameter list leaves members out the same way, and decodes the
    // ones it carries.
    var pl_buf: [256]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&pl_buf, .xcdr1, .little);
    try w.writePlEncapHeader();
    try fx.PlPartial.serializePlCdr(&w, .{});
    var pl_reader = try zidl_cdr.CdrReader.init(w.bytes());
    var from_pl: fx.PlExt = .{};
    try fx.PlExt.deserializeFromPlCdr(&from_pl, &pl_reader, testing.allocator, .strict);
    defer from_pl.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), from_pl.a.?.v);
    try testing.expect(from_pl.b == null);

    var leaf: fx.Leaf = .{ .v = 7, .label = "seven" };
    var full_buf: [256]u8 = undefined;
    var w2 = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&full_buf, .xcdr1, .little);
    try w2.writePlEncapHeader();
    try fx.PlExt.serializePlCdr(&w2, .{ .a = &leaf, .b = &leaf });
    var full_reader = try zidl_cdr.CdrReader.init(w2.bytes());
    var full: fx.PlExt = .{};
    try fx.PlExt.deserializeFromPlCdr(&full, &full_reader, testing.allocator, .strict);
    defer full.deinit(testing.allocator);
    try testing.expectEqualStrings("seven", full.a.?.label);
    try testing.expectEqual(@as(i32, 7), full.b.?.v);
}

test "a union case decoded and then refused is freed once" {
    var buf: [256]u8 = undefined;
    const value: fx.MutCaseLonger = .{ ._d = 1, ._u = .{ .big = .{ .v = 1, .label = "x", .extra = 5 } } };
    const bytes = try encode(fx.MutCaseLonger, value, .mutable, .xcdr2, .little, &buf);
    var reader = try zidl_cdr.CdrReader.init(bytes);
    var out: fx.MutCaseExt = .{};
    defer out.deinit(testing.allocator);
    try testing.expectError(error.InvalidMemberLength, fx.MutCaseExt.deserializeInto(&out, &reader, testing.allocator));
}

test "an exception is encoded, decoded and freed as its struct twin is" {
    var at: fx.Leaf = .{ .v = 7, .label = "here" };
    const detail: fx.Leaf = .{ .v = 8, .label = "why" };
    var trail = [_]i32{ 1, 2, 3 };
    const seq: @FieldType(fx.Fault, "trail") = .{ ._maximum = 3, ._length = 3, ._buffer = &trail };
    const inline_seq: @FieldType(fx.FaultInline, "trail") = .{ ._maximum = 3, ._length = 3, ._buffer = &trail };
    try testing.expectEqual(@as(i32, 7), (fx.Fault{}).seven);
    try expectSameWire(fx.Fault, fx.FaultInline, .{ .code = 5, .msg = "bad", .detail = detail, .at = &at, .trail = seq }, .{ .code = 5, .msg = "bad", .detail = detail, .at = at, .trail = inline_seq }, .final);
    try expectSameWire(fx.Fault, fx.FaultInline, .{ .at = &at }, .{ .at = at }, .final);
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.MissingExternalMember, encode(fx.Fault, .{}, .final, .xcdr2, .little, &buf));

    for (encodings) |e| {
        try expectCleanFailures(fx.Fault, try encode(fx.Fault, .{ .msg = "bad", .detail = detail, .at = &at, .trail = seq }, .final, e.v, e.o, &buf));
    }
    const heap_at = try testing.allocator.create(fx.Leaf);
    heap_at.* = .{ .v = 1, .label = "" };
    var owned: fx.Fault = .{ .at = heap_at };
    defer owned.deinit(testing.allocator);
    var copy = try owned.clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expect(copy.at.? != owned.at.?);
    try testing.expectEqual(@as(i32, 1), copy.at.?.v);
}

fn decodeAndRelease(comptime T: type) fn (std.mem.Allocator, []const u8) anyerror!void {
    return struct {
        fn run(alloc: std.mem.Allocator, bytes: []const u8) anyerror!void {
            var value = try decode(T, bytes, alloc);
            value.deinit(alloc);
        }
    }.run;
}

/// Decoding `bytes` fails cleanly at each allocation and at each length
/// short of the whole. But in XCDR1 a top-level appendable sample has no
/// frame: one ending where a member does is a writer's type with fewer
/// members (XTypes 1.3 §7.2.4.4.8), their external values allocated, and
/// its value encodes over it.
fn expectCleanFailures(comptime T: type, bytes: []const u8) !void {
    try testing.checkAllAllocationFailures(testing.allocator, decodeAndRelease(T), .{bytes});
    const appendable = T == fx.AppExt or T == fx.ArrExt or T == fx.List;
    for (4..bytes.len) |len| {
        var value = decode(T, bytes[0..len], testing.allocator) catch continue;
        defer value.deinit(testing.allocator);
        if (!appendable or bytes[1] >= 4) return error.TestUnexpectedSuccess;
        var buf: [4096]u8 = undefined;
        const again = try encode(T, value, .appendable, .xcdr1, if (bytes[1] == 1) .little else .big, &buf);
        try testing.expectEqualSlices(u8, bytes[0..len], again[0..len]);
    }
}

test "a decode that fails anywhere leaks nothing" {
    var buf: [4096]u8 = undefined;
    var leaf: fx.Node = .{ ._d = 1, ._u = .{ .as_leaf = .{ .v = 3, .label = "deep" } } };
    var inner: fx.Node = .{ ._d = 2, ._u = .{ .as_wrap = .{ .child = &leaf } } };
    try expectCleanFailures(fx.Node, try encode(fx.Node, .{ ._d = 2, ._u = .{ .as_wrap = .{ .child = &inner } } }, .final, .xcdr2, .little, &buf));

    var third: fx.List = .{ .v = 3 };
    var second: fx.List = .{ .v = 2, .next = &third };
    try expectCleanFailures(fx.List, try encode(fx.List, .{ .v = 1, .next = &second }, .appendable, .xcdr2, .little, &buf));

    var a: fx.Leaf = .{ .v = 7, .label = "seven" };
    var b: fx.Leaf = .{ .v = 8, .label = "eight" };
    var leaves = [_]fx.Leaf{ a, b };
    var c: @typeInfo(@typeInfo(@FieldType(fx.MutExt, "c")).optional.child).pointer.child = .{ ._maximum = 2, ._length = 2, ._buffer = &leaves };
    for (encodings) |e| {
        try expectCleanFailures(fx.CaseExt, try encode(fx.CaseExt, .{ ._d = 1, ._u = .{ .big = &a } }, .final, e.v, e.o, &buf));
        try expectCleanFailures(fx.MutCaseExt, try encode(fx.MutCaseExt, .{ ._d = 1, ._u = .{ .big = &a } }, .mutable, e.v, e.o, &buf));
        try expectCleanFailures(fx.MutExt, try encode(fx.MutExt, .{ .a = &a, .b = &b, .c = &c }, .mutable, e.v, e.o, &buf));
        try expectCleanFailures(fx.AppExt, try encode(fx.AppExt, .{ .a = &a, .b = &b }, .appendable, e.v, e.o, &buf));
        try expectCleanFailures(fx.KeyedExt, try encode(fx.KeyedExt, .{ .k = &a, .data = 1 }, .final, e.v, e.o, &buf));
    }
}
