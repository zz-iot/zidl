//! Minimal TypeObject helpers for the Zig backend and the typesupport library.
//!
//! Thin wrappers over `src/xtypes`, which computes TypeObjects for every
//! backend. These return the XCDR2 LE TypeObject *with* its 4-byte
//! encapsulation header, the form of the generated `type_object` constant:
//!
//!   pub const type_object: []const u8 = &[_]u8{0x00, 0x07, …};
//!   pub const equivalence_hash: [14]u8 = [14]u8{…};   // on-wire EquivalenceHash
//!   pub const type_identifier: [32]u8 = [32]u8{…};    // SHA-256, zidl convention
//!
//! ## References
//!   docs/xtypes_typeobject.md — TypeObject IDL and encoding rules

const std = @import("std");
const ir = @import("../ir/root.zig");
const xtypes = @import("../xtypes/root.zig");

pub const EquivalenceHash = [14]u8;

/// Length of the XCDR2 encapsulation header the `encodeMinimal*` functions
/// prepend to the TypeObject bytes.
pub const encap_header_len = 4;
const encap = [encap_header_len]u8{ 0x00, 0x07, 0x00, 0x00 };

pub const nameHash = xtypes.nameHash;
const typeRefIsFullyDescriptive = xtypes.fullyDescriptive;

/// EquivalenceHash of a TypeObject given *without* its encapsulation header
/// (pass `encoded[encap_header_len..]`). DDS-XTypes 1.3 §7.3.4.5.
pub fn computeEquivalenceHash(type_object_bytes: []const u8) EquivalenceHash {
    return xtypes.equivalenceHash(type_object_bytes);
}

/// SHA-256 of the serialized TypeObject — zidl project convention, not on the wire.
pub fn computeTypeIdentifier(type_object_bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(type_object_bytes, &out, .{});
    return out;
}

/// The minimal TypeObject of `td` from `reg`, with encapsulation header.
/// Caller owns the slice.
pub fn minimalObject(alloc: std.mem.Allocator, reg: *xtypes.Registry, td: ir.TypeDecl) xtypes.Error![]u8 {
    const entry = try reg.get(.minimal, td);
    const out = try alloc.alloc(u8, encap_header_len + entry.object.len);
    out[0..encap_header_len].* = encap;
    @memcpy(out[encap_header_len..], entry.object);
    return out;
}

/// The minimal TypeObject of any named type, with encapsulation header.
pub fn encodeMinimalTypeDecl(alloc: std.mem.Allocator, td: ir.TypeDecl) xtypes.Error![]u8 {
    var reg = xtypes.Registry.init(alloc);
    defer reg.deinit();
    return minimalObject(alloc, &reg, td);
}

pub fn encodeMinimalStruct(alloc: std.mem.Allocator, s: *const ir.Struct) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .struct_ = @constCast(s) });
}

pub fn encodeMinimalEnum(alloc: std.mem.Allocator, e: *const ir.Enum) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .enum_ = @constCast(e) });
}

pub fn encodeMinimalUnion(alloc: std.mem.Allocator, u: *const ir.Union) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .union_ = @constCast(u) });
}

pub fn encodeMinimalBitmask(alloc: std.mem.Allocator, b: *const ir.Bitmask) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .bitmask = @constCast(b) });
}

pub fn encodeMinimalBitset(alloc: std.mem.Allocator, b: *const ir.Bitset) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .bitset = @constCast(b) });
}

pub fn encodeMinimalAlias(alloc: std.mem.Allocator, t: *const ir.Typedef) xtypes.Error![]u8 {
    return encodeMinimalTypeDecl(alloc, .{ .typedef = @constCast(t) });
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const x = @import("zidl_xtypes");
const EK_MINIMAL = x.EK_MINIMAL;
const TK_INT32 = x.TK_INT32;
const TI_STRING8_SMALL = x.TI_STRING8_SMALL;
const TI_PLAIN_SEQUENCE_SMALL = x.TI_PLAIN_SEQUENCE_SMALL;
const TI_PLAIN_ARRAY_SMALL = x.TI_PLAIN_ARRAY_SMALL;
const TK_STRUCTURE = x.TK_STRUCTURE;
const TK_ENUM = x.TK_ENUM;
const TK_UNION = x.TK_UNION;
const TK_BITMASK = x.TK_BITMASK;
const TK_BITSET = x.TK_BITSET;

test "nameHash: 'color' example from spec" {
    // DDS-XTypes §7.3.1.2.1.1 example: MD5("color") = 70DDA5DF...
    // First 4 bytes: {0x70, 0xDD, 0xA5, 0xDF}
    const nh = nameHash("color");
    try testing.expectEqual(@as(u8, 0x70), nh[0]);
    try testing.expectEqual(@as(u8, 0xDD), nh[1]);
    try testing.expectEqual(@as(u8, 0xA5), nh[2]);
    try testing.expectEqual(@as(u8, 0xDF), nh[3]);
}

test "nameHash: 'shapesize' example from spec" {
    // DDS-XTypes §7.3.1.2.1.1 example: MD5("shapesize") starts with DA 90 77 14
    const nh = nameHash("shapesize");
    try testing.expectEqual(@as(u8, 0xDA), nh[0]);
    try testing.expectEqual(@as(u8, 0x90), nh[1]);
    try testing.expectEqual(@as(u8, 0x77), nh[2]);
    try testing.expectEqual(@as(u8, 0x14), nh[3]);
}

test "encodeMinimalStruct: encap header is XCDR2 LE" {
    const alloc = testing.allocator;
    const s = ir.Struct{
        .name = "P",
        .qualified_name = "P",
        .span = undefined,
        .members = &.{},
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    try testing.expect(bytes.len >= 4);
    try testing.expectEqual(@as(u8, 0x00), bytes[0]);
    try testing.expectEqual(@as(u8, 0x07), bytes[1]); // CDR2_LE = 0x0007
    try testing.expectEqual(@as(u8, 0x00), bytes[2]);
    try testing.expectEqual(@as(u8, 0x00), bytes[3]);
}

test "encodeMinimalStruct: EK_MINIMAL and TK_STRUCTURE present" {
    const alloc = testing.allocator;
    const s = ir.Struct{
        .name = "P",
        .qualified_name = "P",
        .span = undefined,
        .members = &.{},
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    // EK_MINIMAL and TK_STRUCTURE must appear somewhere after the encap+DHEADER
    var found_ek = false;
    var found_tk = false;
    for (bytes) |b| {
        if (b == EK_MINIMAL) found_ek = true;
        if (b == TK_STRUCTURE) found_tk = true;
    }
    try testing.expect(found_ek);
    try testing.expect(found_tk);
}

test "encodeMinimalStruct: @final struct_flags" {
    const alloc = testing.allocator;
    const s = ir.Struct{
        .name = "F",
        .qualified_name = "F",
        .span = undefined,
        .members = &.{},
        .annotations = .{ .extensibility = .final },
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);
    // IS_FINAL = 0x0001 encoded LE: bytes 01 00
    var found = false;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] == 0x01 and bytes[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalStruct: @appendable struct_flags" {
    const alloc = testing.allocator;
    const s = ir.Struct{
        .name = "A",
        .qualified_name = "A",
        .span = undefined,
        .members = &.{},
        .annotations = .{ .extensibility = .appendable },
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);
    // IS_APPENDABLE = 0x0002 encoded LE: bytes 02 00
    var found = false;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] == 0x02 and bytes[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalStruct: member count in output" {
    const alloc = testing.allocator;
    const x_member = ir.StructMember{
        .name = "x",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const y_member = ir.StructMember{
        .name = "y",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{ x_member, y_member };
    const s = ir.Struct{
        .name = "Point",
        .qualified_name = "Point",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);
    // Sequence count = 2 must appear as LE u32: 02 00 00 00
    const needle = [_]u8{ 0x02, 0x00, 0x00, 0x00 };
    var found = false;
    if (bytes.len >= needle.len) {
        var i: usize = 0;
        while (i + needle.len <= bytes.len) : (i += 1) {
            if (std.mem.eql(u8, bytes[i .. i + needle.len], &needle)) {
                found = true;
                break;
            }
        }
    }
    try testing.expect(found);
}

test "encodeMinimalStruct: name_hash of 'x' member present" {
    const alloc = testing.allocator;
    const x_member = ir.StructMember{
        .name = "x",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{x_member};
    const s = ir.Struct{
        .name = "P",
        .qualified_name = "P",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    // name_hash("x") = MD5("x")[0..4]
    const nh = nameHash("x");
    var found = false;
    if (bytes.len >= 4) {
        var i: usize = 0;
        while (i + 4 <= bytes.len) : (i += 1) {
            if (std.mem.eql(u8, bytes[i .. i + 4], &nh)) {
                found = true;
                break;
            }
        }
    }
    try testing.expect(found);
}

test "encodeMinimalStruct: TK_INT32 member type identifier present" {
    const alloc = testing.allocator;
    const x_member = ir.StructMember{
        .name = "x",
        .span = undefined,
        .type_ref = .{ .base = .long }, // IDL long → TK_INT32
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{x_member};
    const s = ir.Struct{
        .name = "P",
        .qualified_name = "P",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    var found = false;
    for (bytes) |b| if (b == TK_INT32) {
        found = true;
        break;
    };
    try testing.expect(found);
}

test "computeEquivalenceHash: 14 bytes, non-zero for non-empty input" {
    const dummy = [_]u8{ 0x00, 0x07, 0x00, 0x00, 0xF1 };
    const h = computeEquivalenceHash(&dummy);
    try testing.expectEqual(@as(usize, 14), h.len);
    var all_zero = true;
    for (h) |b| if (b != 0) {
        all_zero = false;
        break;
    };
    try testing.expect(!all_zero);
}

test "computeTypeIdentifier: 32 bytes, matches runtime re-computation" {
    const dummy = [_]u8{ 0x00, 0x07, 0x00, 0x00, 0xF1, 0x51 };
    const ti = computeTypeIdentifier(&dummy);
    try testing.expectEqual(@as(usize, 32), ti.len);

    // Verify against a fresh runtime hash
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(&dummy);
    var expected: [32]u8 = undefined;
    sha.final(&expected);
    try testing.expectEqualSlices(u8, &expected, &ti);
}

test "encodeMinimalEnum: encap header and EK_MINIMAL + TK_ENUM present" {
    const alloc = testing.allocator;
    const enumerators = [_]ir.Enumerator{
        .{ .name = "RED", .span = undefined, .value = 0, .has_explicit_value = false, .raw = &.{} },
        .{ .name = "GREEN", .span = undefined, .value = 1, .has_explicit_value = false, .raw = &.{} },
    };
    const e = ir.Enum{
        .name = "Color",
        .qualified_name = "Color",
        .span = undefined,
        .enumerators = &enumerators,
        .annotations = .{},
    };
    const bytes = try encodeMinimalEnum(alloc, &e);
    defer alloc.free(bytes);

    try testing.expect(bytes.len >= 4);
    try testing.expectEqual(@as(u8, 0x00), bytes[0]);
    try testing.expectEqual(@as(u8, 0x07), bytes[1]);

    var found_ek = false;
    var found_tk = false;
    for (bytes) |b| {
        if (b == EK_MINIMAL) found_ek = true;
        if (b == TK_ENUM) found_tk = true;
    }
    try testing.expect(found_ek);
    try testing.expect(found_tk);
}

test "encodeMinimalEnum: literal name_hashes present in output" {
    const alloc = testing.allocator;
    const enumerators = [_]ir.Enumerator{
        .{ .name = "RED", .span = undefined, .value = 0, .has_explicit_value = false, .raw = &.{} },
        .{ .name = "GREEN", .span = undefined, .value = 1, .has_explicit_value = false, .raw = &.{} },
    };
    const e = ir.Enum{
        .name = "Color",
        .qualified_name = "Color",
        .span = undefined,
        .enumerators = &enumerators,
        .annotations = .{},
    };
    const bytes = try encodeMinimalEnum(alloc, &e);
    defer alloc.free(bytes);

    // Each enumerator's name_hash must appear somewhere in the output.
    for ([_][]const u8{ "RED", "GREEN" }) |name| {
        const nh = nameHash(name);
        var found = false;
        var i: usize = 0;
        while (i + 4 <= bytes.len) : (i += 1) {
            if (std.mem.eql(u8, bytes[i .. i + 4], &nh)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "encodeMinimalEnum: out-of-order literals are sorted by value" {
    // Literals declared with explicit values out of order:
    // Z=2, A=0, M=1 — output must contain them sorted by value (A, M, Z).
    const alloc = testing.allocator;
    const enumerators = [_]ir.Enumerator{
        .{ .name = "Z", .span = undefined, .value = 2, .has_explicit_value = true, .raw = &.{} },
        .{ .name = "A", .span = undefined, .value = 0, .has_explicit_value = true, .raw = &.{} },
        .{ .name = "M", .span = undefined, .value = 1, .has_explicit_value = true, .raw = &.{} },
    };
    const e = ir.Enum{
        .name = "E",
        .qualified_name = "E",
        .span = undefined,
        .enumerators = &enumerators,
        .annotations = .{},
    };
    const bytes = try encodeMinimalEnum(alloc, &e);
    defer alloc.free(bytes);

    // Find positions of each name_hash; A (value 0) must appear before M (1),
    // M before Z (2).
    const nhA = nameHash("A");
    const nhM = nameHash("M");
    const nhZ = nameHash("Z");
    var posA: usize = bytes.len;
    var posM: usize = bytes.len;
    var posZ: usize = bytes.len;
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 1) {
        const sl = bytes[i .. i + 4];
        if (posA == bytes.len and std.mem.eql(u8, sl, &nhA)) posA = i;
        if (posM == bytes.len and std.mem.eql(u8, sl, &nhM)) posM = i;
        if (posZ == bytes.len and std.mem.eql(u8, sl, &nhZ)) posZ = i;
    }
    try testing.expect(posA < posM);
    try testing.expect(posM < posZ);
}

test "encodeMinimalStruct: string member uses TI_STRING8_SMALL" {
    const alloc = testing.allocator;
    const mem = ir.StructMember{
        .name = "label",
        .span = undefined,
        .type_ref = .{ .string = null }, // unbounded string
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{mem};
    const s = ir.Struct{
        .name = "S",
        .qualified_name = "S",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    var found = false;
    for (bytes) |b| if (b == TI_STRING8_SMALL) {
        found = true;
        break;
    };
    try testing.expect(found);
}

test "encodeMinimalStruct: sequence member uses TI_PLAIN_SEQUENCE_SMALL" {
    // sequence<long> — unbounded, small element bound
    const alloc = testing.allocator;
    const elem_tr = ir.TypeRef{ .base = .long };
    const seq_tr = ir.TypeRef{ .sequence = .{ .element = &elem_tr, .bound = null } };
    const mem = ir.StructMember{
        .name = "items",
        .span = undefined,
        .type_ref = seq_tr,
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{mem};
    const s = ir.Struct{
        .name = "S",
        .qualified_name = "S",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    var found = false;
    for (bytes) |b| if (b == TI_PLAIN_SEQUENCE_SMALL) {
        found = true;
        break;
    };
    try testing.expect(found);
}

test "encodeMinimalStruct: array member uses TI_PLAIN_ARRAY_SMALL" {
    const alloc = testing.allocator;
    const elem_tr = ir.TypeRef{ .base = .long };
    const dims = [_]u64{3};
    const mem = ir.StructMember{
        .name = "arr",
        .span = undefined,
        .type_ref = elem_tr,
        .dimensions = &dims,
        .annotations = .{},
    };
    const members = [_]ir.StructMember{mem};
    const s = ir.Struct{
        .name = "S",
        .qualified_name = "S",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    var found = false;
    for (bytes) |b| if (b == TI_PLAIN_ARRAY_SMALL) {
        found = true;
        break;
    };
    try testing.expect(found);
}

test "encodeMinimalStruct: named member type uses EK_MINIMAL + hash" {
    // A struct member with an enum type: its TypeIdentifier must be
    // EK_MINIMAL (0xF1) followed by a 14-byte equivalence hash.
    const alloc = testing.allocator;

    const enumerators = [_]ir.Enumerator{
        .{ .name = "RED", .span = undefined, .value = 0, .has_explicit_value = false, .raw = &.{} },
    };
    var color_enum = ir.Enum{
        .name = "Color",
        .qualified_name = "Color",
        .span = undefined,
        .enumerators = &enumerators,
        .annotations = .{},
    };
    const mem = ir.StructMember{
        .name = "c",
        .span = undefined,
        .type_ref = .{ .named = .{ .enum_ = &color_enum } },
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{mem};
    const s = ir.Struct{
        .name = "S",
        .qualified_name = "S",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes);

    // EK_MINIMAL (0xF1) must appear as a TypeIdentifier discriminant (not just
    // as the outer EK_MINIMAL byte which we already test elsewhere).
    // Count occurrences of 0xF1 — there should be at least two:
    // one for the outer TypeObject and one for the member TypeIdentifier.
    var count: usize = 0;
    for (bytes) |b| if (b == EK_MINIMAL) {
        count += 1;
    };
    try testing.expect(count >= 2);
}

// ── Union tests ───────────────────────────────────────────────────────────────

test "encodeMinimalUnion: encap header and EK_MINIMAL + TK_UNION present" {
    const alloc = testing.allocator;
    const u = ir.Union{
        .name = "U",
        .qualified_name = "U",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &.{},
        .annotations = .{},
    };
    const bytes = try encodeMinimalUnion(alloc, &u);
    defer alloc.free(bytes);

    try testing.expect(bytes.len >= 4);
    try testing.expectEqual(@as(u8, 0x00), bytes[0]);
    try testing.expectEqual(@as(u8, 0x07), bytes[1]);

    var found_ek = false;
    var found_tk = false;
    for (bytes) |byt| {
        if (byt == EK_MINIMAL) found_ek = true;
        if (byt == TK_UNION) found_tk = true;
    }
    try testing.expect(found_ek);
    try testing.expect(found_tk);
}

test "encodeMinimalUnion: IS_FINAL union_flags present" {
    const alloc = testing.allocator;
    const u = ir.Union{
        .name = "U",
        .qualified_name = "U",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &.{},
        .annotations = .{ .extensibility = .final },
    };
    const bytes = try encodeMinimalUnion(alloc, &u);
    defer alloc.free(bytes);
    // IS_FINAL = 0x0001 LE: 01 00
    var found = false;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] == 0x01 and bytes[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalUnion: member count in output" {
    const alloc = testing.allocator;
    const case_a = ir.UnionCase{
        .labels = &[_]ir.UnionLabel{.{ .integer = 1 }},
        .name = "a",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const case_b = ir.UnionCase{
        .labels = &[_]ir.UnionLabel{.{ .integer = 2 }},
        .name = "b",
        .span = undefined,
        .type_ref = .{ .base = .float },
        .dimensions = &.{},
        .annotations = .{},
    };
    const cases = [_]ir.UnionCase{ case_a, case_b };
    const u = ir.Union{
        .name = "U",
        .qualified_name = "U",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &cases,
        .annotations = .{},
    };
    const bytes = try encodeMinimalUnion(alloc, &u);
    defer alloc.free(bytes);
    // Sequence count = 2: 02 00 00 00
    const needle = [_]u8{ 0x02, 0x00, 0x00, 0x00 };
    var found = false;
    var i: usize = 0;
    while (i + needle.len <= bytes.len) : (i += 1) {
        if (std.mem.eql(u8, bytes[i .. i + needle.len], &needle)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalUnion: default case has IS_DEFAULT flag set" {
    const alloc = testing.allocator;
    // Default case: empty labels slice
    const default_case = ir.UnionCase{
        .labels = &.{},
        .name = "other",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const cases = [_]ir.UnionCase{default_case};
    const u = ir.Union{
        .name = "U",
        .qualified_name = "U",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &cases,
        .annotations = .{},
    };
    const bytes = try encodeMinimalUnion(alloc, &u);
    defer alloc.free(bytes);
    // FLAG_IS_DEFAULT | TRY_CONSTRUCT_DISCARD = 0x41 LE: 41 00
    var found = false;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] == 0x41 and bytes[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalUnion: case name_hash present in output" {
    const alloc = testing.allocator;
    const case_x = ir.UnionCase{
        .labels = &[_]ir.UnionLabel{.{ .integer = 0 }},
        .name = "x",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const cases = [_]ir.UnionCase{case_x};
    const u = ir.Union{
        .name = "U",
        .qualified_name = "U",
        .span = undefined,
        .discriminant = .{ .base = .long },
        .cases = &cases,
        .annotations = .{},
    };
    const bytes = try encodeMinimalUnion(alloc, &u);
    defer alloc.free(bytes);

    const nh = nameHash("x");
    var found = false;
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 1) {
        if (std.mem.eql(u8, bytes[i .. i + 4], &nh)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

// ── Bitmask tests ─────────────────────────────────────────────────────────────

test "encodeMinimalBitmask: EK_MINIMAL + TK_BITMASK present" {
    const alloc = testing.allocator;
    const bits = [_]ir.BitmaskBit{
        .{ .name = "A", .span = undefined, .position = 0 },
        .{ .name = "B", .span = undefined, .position = 1 },
    };
    const b = ir.Bitmask{
        .name = "Flags",
        .qualified_name = "Flags",
        .span = undefined,
        .bits = &bits,
        .annotations = .{},
    };
    const bytes = try encodeMinimalBitmask(alloc, &b);
    defer alloc.free(bytes);

    try testing.expectEqual(@as(u8, 0x00), bytes[0]);
    try testing.expectEqual(@as(u8, 0x07), bytes[1]);

    var found_ek = false;
    var found_tk = false;
    for (bytes) |byt| {
        if (byt == EK_MINIMAL) found_ek = true;
        if (byt == TK_BITMASK) found_tk = true;
    }
    try testing.expect(found_ek);
    try testing.expect(found_tk);
}

test "encodeMinimalBitmask: bit name_hashes present in output" {
    const alloc = testing.allocator;
    const bits = [_]ir.BitmaskBit{
        .{ .name = "ENABLE", .span = undefined, .position = 0 },
        .{ .name = "VERBOSE", .span = undefined, .position = 1 },
    };
    const b = ir.Bitmask{
        .name = "Flags",
        .qualified_name = "Flags",
        .span = undefined,
        .bits = &bits,
        .annotations = .{},
    };
    const bytes = try encodeMinimalBitmask(alloc, &b);
    defer alloc.free(bytes);

    for ([_][]const u8{ "ENABLE", "VERBOSE" }) |name| {
        const nh = nameHash(name);
        var found = false;
        var i: usize = 0;
        while (i + 4 <= bytes.len) : (i += 1) {
            if (std.mem.eql(u8, bytes[i .. i + 4], &nh)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "encodeMinimalBitmask: @bit_bound annotation in header" {
    const alloc = testing.allocator;
    const b = ir.Bitmask{
        .name = "M",
        .qualified_name = "M",
        .span = undefined,
        .bits = &.{},
        .annotations = .{ .bit_bound = 8 },
    };
    const bytes = try encodeMinimalBitmask(alloc, &b);
    defer alloc.free(bytes);
    // bit_bound = 8 = 0x0008 LE: 08 00
    var found = false;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 1) {
        if (bytes[i] == 0x08 and bytes[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

// ── Bitset tests ──────────────────────────────────────────────────────────────

test "encodeMinimalBitset: EK_MINIMAL + TK_BITSET present" {
    const alloc = testing.allocator;
    const elem_tr = ir.TypeRef{ .base = .short };
    const field_names = [_][]const u8{"count"};
    const fields = [_]ir.BitsetField{
        .{ .names = &field_names, .bits = 4, .type_ref = elem_tr, .span = undefined },
    };
    const b = ir.Bitset{
        .name = "BS",
        .qualified_name = "BS",
        .span = undefined,
        .base = null,
        .fields = &fields,
        .raw = &.{},
    };
    const bytes = try encodeMinimalBitset(alloc, &b);
    defer alloc.free(bytes);

    try testing.expectEqual(@as(u8, 0x00), bytes[0]);
    try testing.expectEqual(@as(u8, 0x07), bytes[1]);

    var found_ek = false;
    var found_tk = false;
    for (bytes) |byt| {
        if (byt == EK_MINIMAL) found_ek = true;
        if (byt == TK_BITSET) found_tk = true;
    }
    try testing.expect(found_ek);
    try testing.expect(found_tk);
}

test "encodeMinimalBitset: bitfield name_hash present in output" {
    const alloc = testing.allocator;
    const elem_tr = ir.TypeRef{ .base = .octet };
    const field_names = [_][]const u8{"level"};
    const fields = [_]ir.BitsetField{
        .{ .names = &field_names, .bits = 3, .type_ref = elem_tr, .span = undefined },
    };
    const b = ir.Bitset{
        .name = "BS",
        .qualified_name = "BS",
        .span = undefined,
        .base = null,
        .fields = &fields,
        .raw = &.{},
    };
    const bytes = try encodeMinimalBitset(alloc, &b);
    defer alloc.free(bytes);

    const nh = nameHash("level");
    var found = false;
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 1) {
        if (std.mem.eql(u8, bytes[i .. i + 4], &nh)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encodeMinimalStruct: deterministic output for same input" {
    const alloc = testing.allocator;
    const x_member = ir.StructMember{
        .name = "x",
        .span = undefined,
        .type_ref = .{ .base = .long },
        .dimensions = &.{},
        .annotations = .{},
    };
    const members = [_]ir.StructMember{x_member};
    const s = ir.Struct{
        .name = "P",
        .qualified_name = "P",
        .span = undefined,
        .members = &members,
        .annotations = .{},
    };
    const bytes1 = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes1);
    const bytes2 = try encodeMinimalStruct(alloc, &s);
    defer alloc.free(bytes2);
    try testing.expectEqualSlices(u8, bytes1, bytes2);
}

test "typeobject: a plain sequence of a fully descriptive element is itself fully descriptive" {
    const seq_long: ir.TypeRef = .{ .base = .long };
    var inner = ir.TypeRef{ .sequence = .{ .element = @constCast(&seq_long), .bound = null } };
    const outer = ir.TypeRef{ .sequence = .{ .element = &inner, .bound = null } };
    try std.testing.expect(typeRefIsFullyDescriptive(outer));
}

test "MinimalStruct members use resolved IDs in declaration order" {
    const members = [_]ir.StructMember{
        .{ .name = "a", .span = undefined, .type_ref = .{ .base = .long }, .dimensions = &.{}, .annotations = .{ .id = 9, .resolved_id = 9 } },
        .{ .name = "b", .span = undefined, .type_ref = .{ .base = .octet }, .dimensions = &.{}, .annotations = .{ .resolved_id = 2 } },
    };
    const s = ir.Struct{ .name = "S", .qualified_name = "S", .span = undefined, .base = null, .members = &members, .annotations = .{ .extensibility = .mutable } };
    const bytes = try encodeMinimalStruct(testing.allocator, &s);
    defer testing.allocator.free(bytes);
    // Independently packed XCDR2: members keep declaration order (member_index,
    // XTypes 1.3 7.3.4.5), so a (ID 9) precedes b (ID 2).
    var expected: [59]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "0007000033000000f1510400010000000000000023000000020000000b000000090000000100040cc175b9000b0000000200000001000292eb5ffe");
    try testing.expectEqualSlices(u8, &expected, bytes);
}
