//! Canonical native CDR codec and portable value types.
const std = @import("std");
pub const cdr = @import("cdr.zig");
pub const Float128 = @import("float128.zig").Float128;
pub const Float128Sequence = @import("float128.zig").Float128Sequence;
pub const XcdrVersion = cdr.XcdrVersion;
pub const ByteOrder = cdr.ByteOrder;
pub const cdr_primitives = @import("cdr_primitives.zig");
pub const cdr_cursor = @import("cdr_cursor.zig");
pub const cdr_strings = @import("cdr_strings.zig");
pub const cdr_framing = @import("cdr_framing.zig");
pub const CdrReader = cdr.CdrReader;
pub const BoundedArray = cdr.BoundedArray;
pub const KeyHashWriter = cdr.KeyHashWriter;
pub const PlMode = cdr.CdrReader.PlMode;
pub const PlParam = cdr.CdrReader.PlParam;
pub const RawParam = cdr.CdrReader.RawParam;
pub const ENCAP_CDR1_LE = cdr.ENCAP_CDR1_LE;
pub const ENCAP_CDR1_BE = cdr.ENCAP_CDR1_BE;
pub const ENCAP_CDR2_LE = cdr.ENCAP_CDR2_LE;
pub const ENCAP_CDR2_BE = cdr.ENCAP_CDR2_BE;
pub const ENCAP_PL_CDR_LE = cdr.ENCAP_PL_CDR_LE;
pub const ENCAP_PL_CDR_BE = cdr.ENCAP_PL_CDR_BE;
pub const cdr_keys = @import("cdr_keys.zig");
pub const cdr_fixed = @import("cdr_fixed.zig");
pub const writer = @import("writer.zig");
pub const Writer = writer.Writer;
pub const WriterConfig = writer.WriterConfig;
pub const RuntimeWriter = writer.RuntimeWriter;
pub const WriterFor = writer.WriterFor;
pub const FastSet = writer.FastSet;
pub const Output = writer.Output;
pub const serializeAlloc = writer.serializeAlloc;
pub const reader = @import("reader.zig");
pub const Reader = reader.Reader;
pub const ReaderConfig = reader.ReaderConfig;
pub const ReaderFor = reader.ReaderFor;
pub const readSample = reader.readSample;

/// The enumerator of `E` a received value names. A reader can't construct a
/// value its enum doesn't name (XTypes 1.3 Table 18), so the sample is rejected.
pub fn knownEnumerator(comptime E: type, raw: anytype) error{UnknownEnumerator}!E {
    inline for (@typeInfo(E).@"enum".field_values) |value| {
        if (raw == value) return @fromBackingInt(value);
    }
    return error.UnknownEnumerator;
}

test "knownEnumerator: only named values construct" {
    const E = enum(u32) { a = 0, b = 5, _ };
    try std.testing.expectEqual(E.b, try knownEnumerator(E, @as(u32, 5)));
    try std.testing.expectError(error.UnknownEnumerator, knownEnumerator(E, @as(u32, 1)));
}

/// Transcode native-endian UTF-16 code units into UTF-8 bytes inside `dst`.
/// Returns the written slice on success, or `null` if `dst` is too small or
/// `src` contains an unpaired surrogate.
pub fn utf16ToUtf8(src: []const u16, dst: []u8) ?[]const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        var cp: u21 = src[i];
        i += 1;
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            if (i >= src.len) return null;
            const low: u21 = src[i];
            i += 1;
            if (low < 0xDC00 or low > 0xDFFF) return null;
            cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
        } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
            return null;
        }
        const len = std.unicode.utf8CodepointSequenceLength(cp) catch return null;
        if (pos + len > dst.len) return null;
        _ = std.unicode.utf8Encode(cp, dst[pos..][0..len]) catch return null;
        pos += len;
    }
    return dst[0..pos];
}

test "utf16ToUtf8 transcodes BMP and surrogate pairs and rejects overflow/unpaired surrogates" {
    const testing = std.testing;
    var buf: [32]u8 = undefined;
    // "AéΩ😀" = U+0041, U+00E9, U+03A9, U+1F600 (D83D DE00)
    const src = [_]u16{ 'A', 0x00E9, 0x03A9, 0xD83D, 0xDE00 };
    const got = utf16ToUtf8(&src, &buf).?;
    try testing.expectEqualStrings("A\xC3\xA9\xCE\xA9\xF0\x9F\x98\x80", got);
    // Exact-size buffer succeeds; 1 byte shorter returns null without panic.
    var exact: [9]u8 = undefined;
    try testing.expectEqualStrings("A\xC3\xA9\xCE\xA9\xF0\x9F\x98\x80", utf16ToUtf8(&src, &exact).?);
    var small: [8]u8 = undefined;
    try testing.expect(utf16ToUtf8(&src, &small) == null);
    // Unpaired surrogates return null.
    try testing.expect(utf16ToUtf8(&[_]u16{0xD83D}, &buf) == null);
    try testing.expect(utf16ToUtf8(&[_]u16{ 0xD83D, 'a' }, &buf) == null);
    try testing.expect(utf16ToUtf8(&[_]u16{0xDE00}, &buf) == null);
}

test {
    _ = @import("cdr_optional_test.zig");
    _ = @import("cdr_fixed_test.zig");
    std.testing.refAllDecls(@This());
}
