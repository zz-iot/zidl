//! Portable C ABI representation of IEEE binary128.
const std = @import("std");

/// Sixteen most-significant-byte-first octets with byte alignment.
pub const Binary128 = extern struct {
    bytes: [16]u8 = @splat(0),

    pub fn toFloat(self: *const Binary128) f128 {
        return @bitCast(std.mem.readInt(u128, &self.bytes, .big));
    }

    pub fn fromFloat(value: f128) Binary128 {
        var result: Binary128 = undefined;
        std.mem.writeInt(u128, &result.bytes, @bitCast(value), .big);
        return result;
    }
};
