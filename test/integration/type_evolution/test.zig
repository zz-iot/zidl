//! Generated Zig codecs against the type-evolution vectors (see README.md).
const std = @import("std");
const zidl_cdr = @import("zidl_cdr");
const E = @import("fixture").TypeEvolution;
const testing = std.testing;

const Mode = enum { full, selected, view };

fn release(comptime T: type, v: *T) void {
    if (@hasDecl(T, "deinit")) v.deinit(testing.allocator);
}

/// Decodes `bytes` as `T` and writes it again with their representation;
/// returns the length written (none for a view).
fn decode(comptime T: type, comptime mode: Mode, bytes: []const u8, out: []u8) !usize {
    var reader = try zidl_cdr.CdrReader.init(bytes);
    if (mode == .view) {
        var view: T.View = .{};
        defer view.deinit(testing.allocator);
        try T.deserializeView(&view, &reader, testing.allocator);
        return 0;
    }
    var v: T = .{};
    defer release(T, &v);
    if (mode == .selected) {
        try T.deserializeSelected(&reader, ~@as(T.FieldMask, 0), &v, testing.allocator);
    } else try T.deserializeInto(&v, &reader, testing.allocator);
    // A decoded value always writes again, so an error is the decoder's.
    var w = zidl_cdr.RuntimeWriter.initFixed(out, reader.xcdr_version, .little);
    w.writeBytes(&.{ bytes[0], bytes[1], 0, 0 }) catch |err| std.debug.panic("write again: {t}", .{err});
    w.resetPayload();
    T.serialize(&w, v) catch |err| std.debug.panic("write again: {t}", .{err});
    return w.len;
}

fn modes(comptime T: type) []const Mode {
    if (@hasDecl(T, "View") and @hasDecl(T, "deserializeSelected") and @hasDecl(T, "FieldMask")) return &.{ .full, .selected, .view };
    if (@hasDecl(T, "View")) return &.{ .full, .view };
    return &.{.full};
}

/// `decode` by type name, for each mode the type has.
fn decodeNamed(name: []const u8, mode: Mode, bytes: []const u8, out: []u8) !?usize {
    inline for (@typeInfo(E).@"struct".decl_names) |decl| {
        const T = @field(E, decl);
        if (@TypeOf(T) == type and @typeInfo(T) == .@"struct" and @hasDecl(T, "deserializeInto")) {
            if (std.mem.eql(u8, decl, name)) {
                inline for (comptime modes(T)) |m| if (m == mode) return try decode(T, m, bytes, out);
                return null;
            }
        }
    }
    std.debug.panic("unknown type {s}", .{name});
}

const Row = struct {
    name: []const u8,
    version: u8,
    writer: []const u8,
    reader: []const u8,
    in: []const u8,
    expected: ?[]const u8,
};

fn parse(line: []const u8, buffer: []u8) !Row {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    const name = fields.next().?;
    const version = try std.fmt.parseInt(u8, fields.next().?, 10);
    const writer = fields.next().?;
    const reader = fields.next().?;
    const in = try std.fmt.hexToBytes(buffer[0 .. buffer.len / 2], fields.next().?);
    const expected_hex = fields.next().?;
    const expected = if (std.mem.eql(u8, expected_hex, "ERR")) null else try std.fmt.hexToBytes(buffer[buffer.len / 2 ..], expected_hex);
    return .{ .name = name, .version = version, .writer = writer, .reader = reader, .in = in, .expected = expected };
}

test "readers decode their writers' values with the defaults of missing members" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        var buffer: [2048]u8 = undefined;
        const row = try parse(line, &buffer);
        var out: [1024]u8 = undefined;
        // The writer's own type reads its value whole: the input up to its
        // padding, which no options bits mark when written again.
        const end = (try zidl_cdr.CdrReader.init(row.in)).data.len;
        const len = (try decodeNamed(row.writer, .full, row.in, &out)).?;
        try testing.expectEqualSlices(u8, row.in[0..2], out[0..2]);
        try testing.expectEqualSlices(u8, &.{ 0, 0 }, out[2..4]);
        try testing.expectEqualSlices(u8, row.in[4..end], out[4..len]);
        for ([_]Mode{ .full, .selected, .view }) |mode| {
            const result = decodeNamed(row.reader, mode, row.in, &out);
            if (row.expected) |expected| {
                const n = (result catch |err| {
                    std.debug.print("{s} v{d}: {s} {t}: {t}\n", .{ row.name, row.version, row.reader, mode, err });
                    return err;
                }) orelse continue;
                if (mode != .view) try testing.expectEqualSlices(u8, expected, out[0..n]);
            } else if (result) |n| {
                if (n != null) {
                    std.debug.print("{s} v{d}: {s} {t} accepted\n", .{ row.name, row.version, row.reader, mode });
                    return error.Accepted;
                }
            } else |_| {}
        }
    }
    try testing.expect(count > 40);
}

fn valueOf(comptime T: type, name: []const u8, version: u8) !T {
    var buffer: [2048]u8 = undefined;
    const row = try rowNamed(name, version, &buffer);
    var reader = try zidl_cdr.CdrReader.init(row.in);
    var v: T = .{};
    try T.deserializeInto(&v, &reader, testing.allocator);
    return v;
}

test "a missing optional is absent though a fresh value has its default" {
    for ([_]u8{ 1, 2 }) |version| {
        try testing.expect((E.AppE{}).x == 7);
        {
            const v = try valueOf(E.AppE, "optional_and_enum_array_missing", version);
            try testing.expect(v.a == 7 and v.x == null);
            for (v.modes) |k| try testing.expect(k == .K1);
            for (v.ks) |k| try testing.expect(k == .K1);
        }
        {
            const v = try valueOf(E.MutE, "mutable_optional_and_enum_array_missing", version);
            try testing.expect(v.a == 7 and v.x == null and v.tail == 99);
            for (v.modes) |k| try testing.expect(k == .K1);
        }
    }
}

test "strict validation accepts padding the options count" {
    for ([_]u8{ 1, 2 }) |version| {
        var buffer: [2048]u8 = undefined;
        const row = try rowNamed("padding_final", version, &buffer);
        var reader = try zidl_cdr.CdrReader.init(row.in);
        var v: E.PadW = .{};
        try E.PadW.deserializeValidated(&v, &reader, testing.allocator);
        try testing.expect(v.a == 7 and v.o == 1);
    }
}

fn rowNamed(name: []const u8, version: u8, buffer: []u8) !Row {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("vectors.txt"), '\n');
    while (lines.next()) |line| {
        const row = try parse(line, buffer);
        if (std.mem.eql(u8, row.name, name) and row.version == version) return row;
    }
    return error.NoRow;
}

/// A view borrows from `buffer`, which holds the row's input.
fn viewOf(comptime T: type, name: []const u8, version: u8, buffer: []u8) !T.View {
    const row = try rowNamed(name, version, buffer);
    var reader = try zidl_cdr.CdrReader.init(row.in);
    var view: T.View = .{};
    try T.deserializeView(&view, &reader, testing.allocator);
    return view;
}

test "views take the same defaults" {
    for ([_]u8{ 1, 2 }) |version| {
        var buffer: [2048]u8 = undefined;
        {
            var v = try viewOf(E.AppE, "optional_and_enum_array_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.x == null);
            for (v.modes) |k| try testing.expect(k == .K1);
            for (v.ks) |k| try testing.expect(k == .K1);
        }
        {
            var v = try viewOf(E.MutE, "mutable_optional_and_enum_array_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.x == null and v.tail == 99);
            for (v.modes) |k| try testing.expect(k == .K1);
        }
        {
            var v = try viewOf(E.App3, "app_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.b == 0 and v.c == null and v.s.len == 0);
        }
        {
            var v = try viewOf(E.AppD, "default_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.b == 5 and std.mem.eql(u8, v.s, "hi") and v.mode == .K1);
        }
        {
            var v = try viewOf(E.AppN, "nested_default_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.d.b == 5 and std.mem.eql(u8, v.d.s, "hi") and v.d.mode == .K1);
            for (v.ds) |d| try testing.expect(d.b == 5 and std.mem.eql(u8, d.s, "hi") and d.mode == .K1);
        }
        {
            var v = try viewOf(E.MutRD, "mutable_default_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.b == 5 and v.o == 7 and std.mem.eql(u8, v.s, "hi") and v.mode == .K1 and v.tail == 99);
        }
        {
            var v = try viewOf(E.MutN, "mutable_nested_default_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.d.b == 5 and std.mem.eql(u8, v.d.s, "hi") and v.d.mode == .K1 and v.tail == 99);
        }
        {
            var v = try viewOf(E.DerA, "derived_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v._base.a == 7 and v._base.d == 4 and v.b == 0 and v.c == 3);
        }
        {
            var v = try viewOf(E.MHold3, "mutable_nested_missing", version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.x.a == 7 and v.x.b == 0 and v.x.s.len == 0 and v.tail == 99);
        }
        for ([_][]const u8{ "padding_missing", "padding_claimed" }) |name| {
            var v = try viewOf(E.PadAR, name, version, &buffer);
            defer v.deinit(testing.allocator);
            try testing.expect(v.a == 7 and v.o == 1 and v.p == 9);
        }
    }
}
