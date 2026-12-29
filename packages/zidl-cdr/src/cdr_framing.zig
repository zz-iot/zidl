//! Shared framing mechanics. Reader windows and patch errors are explicit;
//! discovery validation policy remains in the language-facing reader.
const std = @import("std");
const primitives = @import("cdr_primitives.zig");
const cursor = @import("cdr_cursor.zig");

pub const Version = enum { xcdr1, xcdr2 };
pub const Extensibility = enum { final, appendable, mutable };
pub const Encapsulation = struct {
    version: Version,
    order: primitives.ByteOrder,
    is_pl_cdr: bool,
};

/// XCDR1 serializes a mutable top-level type as PL_CDR (XTypes 1.3 Table 35).
pub fn encapsulationId(version: Version, order: primitives.ByteOrder, kind: Extensibility, pl: bool) u16 {
    const base: u16 = if (pl or (version == .xcdr1 and kind == .mutable)) 2 else if (version == .xcdr1) 0 else switch (kind) {
        .final => 6,
        .appendable => 8,
        .mutable => 10,
    };
    return base + @intFromBool(order == .little);
}

pub fn parseEncapsulation(data: []const u8) error{InvalidEncapsulation}!Encapsulation {
    if (data.len < 4) return error.InvalidEncapsulation;
    const id = (@as(u16, data[0]) << 8) | data[1];
    return switch (id) {
        0, 1, 2, 3, 6, 7, 8, 9, 10, 11 => .{
            .version = if (id < 4) .xcdr1 else .xcdr2,
            .order = if (id % 2 == 0) .big else .little,
            .is_pl_cdr = id == 2 or id == 3,
        },
        else => error.InvalidEncapsulation,
    };
}

/// Where a sample's serialized data ends (XTypes 1.3 §7.6.3.1.2): the low
/// two bits of the options' second byte count the padding after it. Only a
/// 4-aligned payload can carry padding; a writer that sets the bits without
/// padding leaves an unaligned payload, which is taken whole.
pub fn payloadEnd(data: []const u8) usize {
    if (data.len < 4 or data.len % 4 != 0) return data.len;
    const pad: usize = data[3] & 3;
    return if (data.len - 4 >= pad) data.len - pad else data.len;
}

pub fn writeEncapsulation(sink: anytype, id: u16) !void {
    try sink.writeBytes(&.{ @truncate(id >> 8), @truncate(id), 0, 0 });
    sink.resetPayload();
}

pub fn reserveDheader(sink: anytype, out_offset: *usize) !void {
    const pad = (4 - sink.payloadPosition() % 4) % 4;
    const zeros: [4]u8 = @splat(0);
    if (pad != 0) try sink.writeBytes(zeros[0..pad]);
    out_offset.* = sink.byteLen();
    try sink.writeU32(0);
}

pub fn writeEmheader(sink: anytype, member_id: u32, mu: bool, lc: u8) !void {
    if (member_id > 0x0fffffff or lc > 3) return error.InvalidEmheader;
    try sink.writeU32((@as(u32, @intFromBool(mu)) << 31) | (@as(u32, lc) << 28) | member_id);
}

pub fn reserveEmheader(sink: anytype, member_id: u32, mu: bool, out_offset: *usize) !void {
    if (member_id > 0x0fffffff) return error.InvalidEmheader;
    try sink.writeU32((@as(u32, @intFromBool(mu)) << 31) | 0x40000000 | member_id);
    out_offset.* = sink.byteLen();
    try sink.writeU32(0);
}

fn wordEnd(len: usize, offset: usize) error{InvalidPatch}!usize {
    if (offset > len or 4 > len - offset) return error.InvalidPatch;
    return offset + 4;
}

fn payloadSize(len: usize, start: usize) error{ InvalidPatch, Overflow }!u32 {
    if (start > len) return error.InvalidPatch;
    const size = len - start;
    if (size > std.math.maxInt(u32)) return error.Overflow;
    return @intCast(size);
}

fn storeWord(storage: ?[]u8, len: usize, offset: usize, value: u32, order: primitives.ByteOrder) error{InvalidPatch}!void {
    _ = try wordEnd(len, offset);
    if (storage) |bytes| {
        if (len > bytes.len) return error.InvalidPatch;
        const encoded = primitives.encodeUnsigned(u32, value, order);
        @memcpy(bytes[offset..][0..4], &encoded);
    }
}

pub fn patchDheader(storage: ?[]u8, len: usize, offset: usize, order: primitives.ByteOrder) error{ InvalidPatch, Overflow }!void {
    const start = try wordEnd(len, offset);
    const size = try payloadSize(len, start);
    try storeWord(storage, len, offset, size, order);
}

pub fn patchEmheader(storage: ?[]u8, len: usize, offset: usize, start: usize, order: primitives.ByteOrder) error{ InvalidPatch, Overflow }!void {
    if (start != try wordEnd(len, offset)) return error.InvalidPatch;
    const size = try payloadSize(len, start);
    try storeWord(storage, len, offset, size, order);
}

/// XCDR1 optional values have exact lengths and their own alignment origin.
/// Always emit the legal extended form, including for small member IDs.
pub const OptionalWrite = extern struct {
    length_offset: usize,
    value_start: usize,
    parent_pos: usize,
};

pub fn beginOptional(sink: anytype, member_id: u32, mu: bool) !OptionalWrite {
    if (member_id > 0x0fffffff) return error.InvalidOptionalHeader;
    const pad = (4 - sink.payloadPosition() % 4) % 4;
    const zeros: [4]u8 = @splat(0);
    if (pad != 0) try sink.writeBytes(zeros[0..pad]);
    try sink.writeU16(0x7f01);
    try sink.writeU16(8);
    try sink.writeU32(member_id | (@as(u32, @intFromBool(mu)) << 30));
    const offset = sink.byteLen();
    try sink.writeU32(0);
    const token = OptionalWrite{ .length_offset = offset, .value_start = sink.byteLen(), .parent_pos = sink.payloadPosition() };
    sink.resetPayload();
    return token;
}

pub fn optionalParentPosition(len: usize, token: OptionalWrite) error{InvalidPatch}!usize {
    if (token.value_start > len or token.parent_pos > token.value_start or
        token.length_offset > token.value_start or token.value_start - token.length_offset != 4)
        return error.InvalidPatch;
    return token.parent_pos + (len - token.value_start);
}

pub fn finishOptional(storage: ?[]u8, len: usize, token: OptionalWrite, order: primitives.ByteOrder) error{ InvalidPatch, Overflow }!void {
    _ = try optionalParentPosition(len, token);
    try storeWord(storage, len, token.length_offset, try payloadSize(len, token.value_start), order);
}

pub const OptionalValue = struct { start: usize, end: usize, must_understand: bool };

pub fn readOptional(data: []const u8, pos: *usize, member_id: u32, order: primitives.ByteOrder) error{ EndOfStream, InvalidOptionalHeader }!OptionalValue {
    if (member_id > 0x0fffffff) return error.InvalidOptionalHeader;
    try cursor.alignPosition(pos, data.len, 4, 4);
    const pid = try primitives.readUnsigned(u16, data, pos, 4, 8, order);
    var size: u32 = try primitives.readUnsigned(u16, data, pos, 4, 8, order);
    if (pid & 0x8000 != 0) return error.InvalidOptionalHeader;
    var id: u32 = pid & 0x3fff;
    var mu = pid & 0x4000 != 0;
    if (id == 0x3f01) {
        if (size != 8) return error.InvalidOptionalHeader;
        const extended = try primitives.readUnsigned(u32, data, pos, 4, 8, order);
        if (extended & 0x80000000 != 0) return error.InvalidOptionalHeader;
        id = extended & 0x0fffffff;
        mu = extended & 0x40000000 != 0;
        size = try primitives.readUnsigned(u32, data, pos, 4, 8, order);
    } else if (id > 0x3f00) return error.InvalidOptionalHeader;
    if (id != member_id) return error.InvalidOptionalHeader;
    return .{ .start = pos.*, .end = try bodyEnd(pos.*, size, data.len), .must_understand = mu };
}

// ── XCDR1 parameter lists (PL_CDR, XTypes 1.3 §7.4.1.2) ──────────────────
//
// A mutable struct or union in XCDR1 is a list of parameters, one per member,
// ended by PID_LIST_END. Writers use the extended header for every member, as
// for optional members: its length is patched once the value is written, so
// no size pass is needed, and §7.4.1.2.2 makes it equivalent to the short one.

pub const pid_extended: u16 = 0x3f01;
pub const pid_list_end: u16 = 0x3f02;
pub const pid_ignore: u16 = 0x3f03;
pub const pid_flag_impl_extension: u16 = 0x8000;
pub const pid_flag_must_understand: u16 = 0x4000;

/// PID_LIST_END at a 4-byte boundary, with FLAG_MUST_UNDERSTAND set as
/// Table 34 gives it.
pub fn writeListEnd(sink: anytype) !void {
    const pad = (4 - sink.payloadPosition() % 4) % 4;
    const zeros: [4]u8 = @splat(0);
    if (pad != 0) try sink.writeBytes(zeros[0..pad]);
    try sink.writeU16(pid_flag_must_understand | pid_list_end);
    try sink.writeU16(0);
}

/// One member of an XCDR1 parameter list: its value is `data[start..end]`,
/// with its own alignment origin at `start` (§7.4.3.5.3 rules 24 and 25).
pub const Parameter = struct { member_id: u28, must_understand: bool, start: usize, end: usize };

/// The next member of the parameter list at `pos` (alignment origin 4, as in
/// the reader), or null after its PID_LIST_END. Reads short and extended
/// headers, exact and padded lengths, and PID_LIST_END with or without
/// FLAG_MUST_UNDERSTAND. Skips PID_IGNORE, other reserved IDs without
/// FLAG_MUST_UNDERSTAND, and implementation-specific parameters, which user
/// types never use (§7.4.1.2.2). A list that ends without PID_LIST_END is
/// truncated.
pub fn readParameter(data: []const u8, pos: *usize, order: primitives.ByteOrder) error{ EndOfStream, InvalidParameter }!?Parameter {
    while (true) {
        try cursor.alignPosition(pos, data.len, 4, 4);
        const pid = try primitives.readUnsigned(u16, data, pos, 4, 8, order);
        const short_len = try primitives.readUnsigned(u16, data, pos, 4, 8, order);
        const short_id = pid & 0x3fff;
        if (short_id == pid_list_end) return null;
        var impl = pid & pid_flag_impl_extension != 0;
        var mu = pid & pid_flag_must_understand != 0;
        var id: u32 = short_id;
        var size: u32 = short_len;
        if (short_id == pid_extended) {
            if (short_len != 8) return error.InvalidParameter;
            const header = try primitives.readUnsigned(u32, data, pos, 4, 8, order);
            size = try primitives.readUnsigned(u32, data, pos, 4, 8, order);
            impl = header & 0x80000000 != 0;
            mu = header & 0x40000000 != 0;
            id = header & 0x0fffffff;
        } else if (short_id > 0x3f00) {
            if (short_id != pid_ignore and mu and !impl) return error.InvalidParameter;
            impl = true;
        }
        const start = pos.*;
        const end = try bodyEnd(start, size, data.len);
        if (impl) {
            pos.* = end;
            continue;
        }
        return .{ .member_id = @intCast(id), .must_understand = mu, .start = start, .end = end };
    }
}

pub fn bodyEnd(pos: usize, size: usize, limit: usize) error{EndOfStream}!usize {
    if (pos > limit or size > limit - pos) return error.EndOfStream;
    return pos + size;
}

pub fn validateLimit(pos: usize, len: usize, end: usize) error{EndOfStream}!void {
    if (end > len or pos > end) return error.EndOfStream;
}

pub fn readDheaderEnd(data: []const u8, pos: *usize, cap: usize, order: primitives.ByteOrder) error{EndOfStream}!usize {
    const size = try primitives.readUnsigned(u32, data, pos, 4, cap, order);
    return bodyEnd(pos.*, size, data.len);
}

pub const EmHeader = struct {
    member_id: u28,
    must_understand: bool,
    lc: u3,
    payload_bytes: u32,
};

/// Header-only decoding retains the legacy API, including LC5–7 NEXTINT peek.
/// Validate the value span with memberEnd before constructing a bounded reader.
pub fn readEmheader(data: []const u8, pos: *usize, cap: usize, order: primitives.ByteOrder) error{ EndOfStream, InvalidEmheader }!EmHeader {
    const word = try primitives.readUnsigned(u32, data, pos, 4, cap, order);
    const lc: u3 = @truncate(word >> 28);
    const bytes: u32 = switch (lc) {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => 8,
        4 => try primitives.readUnsigned(u32, data, pos, 4, cap, order),
        5, 6, 7 => blk: {
            const start = pos.*;
            const n = try primitives.readUnsigned(u32, data, pos, 4, cap, order);
            pos.* = start;
            const shift: u6 = if (lc == 5) 0 else if (lc == 6) 2 else 3;
            const size = (@as(u64, n) << shift) + 4;
            if (size > std.math.maxInt(u32)) return error.InvalidEmheader;
            break :blk @intCast(size);
        },
    };
    return .{ .member_id = @truncate(word), .must_understand = word & 0x80000000 != 0, .lc = lc, .payload_bytes = bytes };
}

pub fn skipMember(pos: *usize, limit: usize, cap: usize, lc: u8, bytes: u32) error{ EndOfStream, InvalidEmheader }!void {
    if (lc > 7) return error.InvalidEmheader;
    if (lc < 4) {
        if (bytes != @as(u32, 1) << @intCast(lc)) return error.InvalidEmheader;
        try cursor.alignPosition(pos, limit, 4, @min(cap, bytes));
    }
    _ = try cursor.advance(pos, limit, bytes);
}

pub fn memberEnd(pos: usize, limit: usize, cap: usize, lc: u8, bytes: u32) error{ EndOfStream, InvalidEmheader }!usize {
    var end = pos;
    try skipMember(&end, limit, cap, lc, bytes);
    return end;
}

pub fn parameterEnd(pos: usize, byte_len: u16, limit: usize) error{EndOfStream}!usize {
    const padded = (@as(usize, byte_len) + 3) & ~@as(usize, 3);
    return bodyEnd(pos, padded, limit);
}

pub fn parameterSize(raw_bytes: usize) error{Overflow}!u16 {
    // The largest representable padded length is 65532, not 65535.
    if (raw_bytes > 65532) return error.Overflow;
    return @intCast((raw_bytes + 3) & ~@as(usize, 3));
}

pub fn validateParameter(len: usize, offset: usize, start: usize) error{InvalidPatch}!void {
    if (offset > len or 2 > len - offset or start != offset + 2) return error.InvalidPatch;
}

pub fn reserveParameter(sink: anytype, pid: u16, offset: *usize, start: *usize) !void {
    try sink.writeU16(pid);
    offset.* = sink.byteLen();
    try sink.writeU16(0);
    start.* = sink.byteLen();
}

/// Call after emitting padding. `order` is the stream's, which
/// `reserveParameter` wrote the header in.
pub fn patchParameter(storage: ?[]u8, len: usize, offset: usize, start: usize, order: primitives.ByteOrder) error{ InvalidPatch, Overflow }!void {
    try validateParameter(len, offset, start);
    const raw = len - start;
    const size = try parameterSize(raw);
    if (size != raw) return error.InvalidPatch;
    if (storage) |bytes| {
        if (len > bytes.len) return error.InvalidPatch;
        const encoded = primitives.encodeUnsigned(u16, size, order);
        @memcpy(bytes[offset..][0..2], &encoded);
    }
}

/// PID_SENTINEL (1) and a zero length, in the stream's byte order.
pub fn writeSentinel(sink: anytype, order: primitives.ByteOrder) !void {
    const pid = primitives.encodeUnsigned(u16, 1, order);
    try sink.writeBytes(&(pid ++ [_]u8{ 0, 0 }));
}

test "framing sizes and patch offsets cannot wrap" {
    const max = std.math.maxInt(usize);
    try std.testing.expectError(error.EndOfStream, bodyEnd(max - 1, 2, max));
    try std.testing.expectError(error.InvalidPatch, patchDheader(null, max, max, .little));
    if (@bitSizeOf(usize) > 32) {
        try std.testing.expectError(error.Overflow, patchDheader(null, @as(usize, std.math.maxInt(u32)) + 5, 0, .little));
    }
    try std.testing.expectEqual(@as(u16, 65532), try parameterSize(65532));
    try std.testing.expectError(error.Overflow, parameterSize(65533));
}

test "XCDR1 parameter headers: an extended header's length is 8, and reserved must-understand IDs are refused" {
    // The 4 bytes the reader's alignment origin follows, then the header.
    const bad_extended = [_]u8{ 0, 0, 0, 0, 0x01, 0x7f, 0x04, 0x00, 0, 0, 0, 0 };
    var pos: usize = 4;
    try std.testing.expectError(error.InvalidParameter, readParameter(&bad_extended, &pos, .little));
    const reserved = [_]u8{ 0, 0, 0, 0, 0x04, 0x7f, 0x00, 0x00 };
    pos = 4;
    try std.testing.expectError(error.InvalidParameter, readParameter(&reserved, &pos, .little));
    // Without FLAG_MUST_UNDERSTAND it is skipped, up to the list's end.
    const skipped = [_]u8{ 0, 0, 0, 0, 0x04, 0x3f, 0x00, 0x00, 0x02, 0x3f, 0x00, 0x00 };
    pos = 4;
    try std.testing.expectEqual(@as(?Parameter, null), try readParameter(&skipped, &pos, .little));
    try std.testing.expectEqual(skipped.len, pos);
}

test "XCDR1 parameter headers: extended and short member headers, impl-extension parameters skipped" {
    // Origin padding, an impl-extension short parameter (skipped), an
    // impl-extension extended parameter (skipped), an extended must-understand
    // member 0x123456, a short member 5, then PID_LIST_END.
    const bytes = [_]u8{
        0,    0,    0,    0,
        0x05, 0x80, 0x04, 0x00,
        0xaa, 0xbb, 0xcc, 0xdd,
        0x01, 0x7f, 0x08, 0x00,
        0x07, 0x00, 0x00, 0x80,
        0x02, 0x00, 0x00, 0x00,
        0xee, 0xff, 0,    0,
        0x01, 0x7f, 0x08, 0x00,
        0x56, 0x34, 0x12, 0x40,
        0x01, 0x00, 0x00, 0x00,
        0x99, 0,    0,    0,
        0x05, 0x00, 0x02, 0x00,
        0x11, 0x22, 0,    0,
        0x02, 0x7f, 0x00, 0x00,
    };
    var pos: usize = 4;
    const first = (try readParameter(&bytes, &pos, .little)).?;
    try std.testing.expectEqual(@as(u28, 0x123456), first.member_id);
    try std.testing.expect(first.must_understand);
    try std.testing.expectEqual(@as(usize, 40), first.start);
    try std.testing.expectEqual(@as(usize, 41), first.end);
    pos = first.end;
    const second = (try readParameter(&bytes, &pos, .little)).?;
    try std.testing.expectEqual(@as(u28, 5), second.member_id);
    try std.testing.expect(!second.must_understand);
    try std.testing.expectEqual(@as(usize, 2), second.end - second.start);
    pos = second.end;
    try std.testing.expectEqual(@as(?Parameter, null), try readParameter(&bytes, &pos, .little));
    try std.testing.expectEqual(bytes.len, pos);
    // A big-endian extended header.
    const be = [_]u8{ 0, 0, 0, 0, 0x7f, 0x01, 0x00, 0x08, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00 };
    pos = 4;
    const third = (try readParameter(&be, &pos, .big)).?;
    try std.testing.expectEqual(@as(u28, 9), third.member_id);
    try std.testing.expectEqual(third.start, third.end);
}

test "payloadEnd: padding counted by the options ends the data" {
    try std.testing.expectEqual(@as(usize, 9), payloadEnd(&.{ 0, 1, 0, 3, 7, 0, 0, 0, 1, 0, 0, 0 }));
    try std.testing.expectEqual(@as(usize, 12), payloadEnd(&.{ 0, 1, 0, 0, 7, 0, 0, 0, 1, 0, 0, 0 }));
    // Bits set on an unpadded payload, and padding longer than the payload.
    try std.testing.expectEqual(@as(usize, 9), payloadEnd(&.{ 0, 1, 0, 3, 7, 0, 0, 0, 1 }));
    try std.testing.expectEqual(@as(usize, 4), payloadEnd(&.{ 0, 1, 0, 3 }));
    // Other option bits are not padding.
    try std.testing.expectEqual(@as(usize, 8), payloadEnd(&.{ 0, 1, 0x80, 0x04, 1, 2, 3, 4 }));
}
