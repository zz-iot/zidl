// Compiles and runs --zig-pl-cdr output for real: retention (@pl_retain_unknown
// → unknown_params + replay), strict-mode structural / must-understand /
// duplicate rejection, boundary enforcement, and the generated deinit/clone
// for the retained slice. The codegen tests in src/backend/zig.zig only
// substring-match; this exercises behaviour.

const std = @import("std");
const testing = std.testing;
const zidl_cdr = @import("zidl_cdr");
const fixture = @import("fixture");

const RetainRec = fixture.RetainRec;
const PlainRec = fixture.PlainRec;
const WideRec = fixture.WideRec;
const OptSeqRec = fixture.OptSeqRec;
const OptSeqRecApp = fixture.OptSeqRecApp;
const VendorAliasRec = fixture.VendorAliasRec;
const DomainRec = fixture.DomainRec;

const UNKNOWN_IGNORABLE: u16 = 0x8055; // vendor bit set, must-understand clear
const UNKNOWN_MUST_UNDERSTAND: u16 = 0x4099; // must-understand bit set

/// encap + a(16)=42 + unknown ignorable(8B) + label(48)="hi" + b(32)=7
/// + unknown must-understand(4B) + sentinel
fn buildWire(alloc: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8)) !void {
    var storage: [256]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(16);
        try w.writeI32(42);
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(UNKNOWN_IGNORABLE);
        try w.writeBytes(&[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(48);
        try w.writeString("hi");
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(32);
        try w.writeI32(7);
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(UNKNOWN_MUST_UNDERSTAND);
        try w.writeI32(99);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();
    try buf.appendSlice(alloc, w.bytes());
}

test "pl_cdr fixture: @pl_retain_unknown adds the field; a plain @mutable struct does not" {
    try testing.expect(@hasField(RetainRec, "unknown_params"));
    try testing.expect(!@hasField(PlainRec, "unknown_params"));
}

test "pl_cdr fixture: lenient decode keeps modelled fields and retains unknowns in order" {
    const alloc = testing.allocator;
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    try buildWire(alloc, &buf);

    var reader = try zidl_cdr.CdrReader.init(buf.items);
    var rec: RetainRec = .{};
    try RetainRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc);

    try testing.expectEqual(@as(i32, 42), rec.a);
    try testing.expectEqual(@as(?i32, 7), rec.b);
    try testing.expectEqualStrings("hi", rec.label);
    try testing.expectEqual(@as(usize, 2), rec.unknown_params.len);
    try testing.expectEqual(UNKNOWN_IGNORABLE, rec.unknown_params[0].pid);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }, rec.unknown_params[0].bytes);
    try testing.expectEqual(UNKNOWN_MUST_UNDERSTAND, rec.unknown_params[1].pid);
}

test "pl_cdr fixture: serializePlCdr replays retained unknowns; second decode matches" {
    const alloc = testing.allocator;
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    try buildWire(alloc, &buf);

    var reader = try zidl_cdr.CdrReader.init(buf.items);
    var rec: RetainRec = .{};
    try RetainRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc);

    var out_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&out_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    try RetainRec.serializePlCdr(&w, rec);

    var reader2 = try zidl_cdr.CdrReader.init(w.bytes());
    var rec2: RetainRec = .{};
    try RetainRec.deserializeFromPlCdr(&rec2, &reader2, alloc, .lenient);
    defer rec2.deinit(alloc);

    try testing.expectEqual(rec.a, rec2.a);
    try testing.expectEqual(rec.b, rec2.b);
    try testing.expectEqualStrings(rec.label, rec2.label);
    try testing.expectEqual(@as(usize, 2), rec2.unknown_params.len);
    try testing.expectEqualSlices(u8, rec.unknown_params[0].bytes, rec2.unknown_params[0].bytes);
    try testing.expectEqualSlices(u8, rec.unknown_params[1].bytes, rec2.unknown_params[1].bytes);
}

test "pl_cdr fixture: strict decode rejects an unknown must-understand parameter; out self-cleans" {
    const alloc = testing.allocator;
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    try buildWire(alloc, &buf);

    var reader = try zidl_cdr.CdrReader.init(buf.items);
    var rec: RetainRec = .{};
    // `deserializeFromPlCdr` now carries its own `errdefer out.deinit(allocator)`,
    // so a mid-decode error (here `label` was already allocated before the
    // failing parameter) leaves `out` fully cleaned — not merely safe-to-clean —
    // without relying on the caller's own `defer rec.deinit(alloc)` idiom.
    // Keeping that `defer` here proves it, too, is now a safe idempotent no-op.
    defer rec.deinit(alloc);
    try testing.expectError(
        error.UnknownMustUnderstand,
        RetainRec.deserializeFromPlCdr(&rec, &reader, alloc, .strict),
    );
    try testing.expectEqualStrings("", rec.label); // freed + reset by the internal errdefer
    try testing.expectEqual(@as(usize, 0), rec.unknown_params.len); // never published
}

test "pl_cdr fixture: strict decode rejects a repeated non-@pl_repeated PID" {
    const alloc = testing.allocator;
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    inline for (.{ 42, 43 }) |v| {
        const h = try w.reservePlParam(16); // pid 16 == RetainRec.a, twice
        try w.writeI32(v);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var r_strict = try zidl_cdr.CdrReader.init(w.bytes());
    var rec: RetainRec = .{};
    defer rec.deinit(alloc);
    try testing.expectError(
        error.DuplicateParameter,
        RetainRec.deserializeFromPlCdr(&rec, &r_strict, alloc, .strict),
    );

    // lenient: last-wins, no error
    var r_lenient = try zidl_cdr.CdrReader.init(w.bytes());
    var rec2: RetainRec = .{};
    try RetainRec.deserializeFromPlCdr(&rec2, &r_lenient, alloc, .lenient);
    defer rec2.deinit(alloc);
    try testing.expectEqual(@as(i32, 43), rec2.a);
}

test "pl_cdr fixture: strict decode rejects a known member that reads past its declared length" {
    const alloc = testing.allocator;
    // pid 16 (WideRec.w, an i64) declared with an aligned but too-short 4-byte
    // length, then a second param — decoding the i64 reads 4 bytes into the
    // next parameter's header.
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(16);
        try w.writeI32(0x01020304); // 4 bytes, aligned; w needs 8
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(32);
        try w.writeI32(7);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var r = try zidl_cdr.CdrReader.init(w.bytes());
    var rec: WideRec = .{};
    try testing.expectError(
        error.TruncatedParameter,
        WideRec.deserializeFromPlCdr(&rec, &r, alloc, .strict),
    );
}

test "pl_cdr fixture: decoding into a populated retaining out is rejected; deinit then reuse works" {
    const alloc = testing.allocator;
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(16);
        try w.writeI32(1);
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(UNKNOWN_IGNORABLE);
        try w.writeBytes(&[_]u8{ 9, 9, 9, 9 });
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var rec: RetainRec = .{};
    defer rec.deinit(alloc);
    var r1 = try zidl_cdr.CdrReader.init(w.bytes());
    try RetainRec.deserializeFromPlCdr(&rec, &r1, alloc, .lenient);
    try testing.expectEqual(@as(usize, 1), rec.unknown_params.len);

    // Bare reuse: rejected rather than leaking the retained slice or freeing it
    // through this call's (possibly different) allocator.
    var r2 = try zidl_cdr.CdrReader.init(w.bytes());
    try testing.expectError(
        error.RetainedOutputNotEmpty,
        RetainRec.deserializeFromPlCdr(&rec, &r2, alloc, .lenient),
    );
    try testing.expectEqual(@as(usize, 1), rec.unknown_params.len); // untouched

    // deinit first, then the same `rec` is a valid target again.
    rec.deinit(alloc);
    var r3 = try zidl_cdr.CdrReader.init(w.bytes());
    try RetainRec.deserializeFromPlCdr(&rec, &r3, alloc, .lenient);
    try testing.expectEqual(@as(usize, 1), rec.unknown_params.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 9, 9, 9, 9 }, rec.unknown_params[0].bytes);
}

test "pl_cdr fixture: clone deep-copies unknown_params" {
    const alloc = testing.allocator;
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    try buildWire(alloc, &buf);

    var reader = try zidl_cdr.CdrReader.init(buf.items);
    var rec: RetainRec = .{};
    try RetainRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc);

    var cl = try rec.clone(alloc);
    defer cl.deinit(alloc);

    try testing.expectEqual(rec.a, cl.a);
    try testing.expectEqualStrings(rec.label, cl.label);
    try testing.expectEqual(rec.unknown_params.len, cl.unknown_params.len);
    try testing.expectEqualSlices(u8, rec.unknown_params[0].bytes, cl.unknown_params[0].bytes);
    // independent allocations: the two deinits (deferred) must not double-free
    try testing.expect(rec.unknown_params[0].bytes.ptr != cl.unknown_params[0].bytes.ptr);
}

test "pl_cdr fixture: @optional sequence / array members round-trip (decode, serialize, deinit, clone)" {
    const alloc = testing.allocator;

    // Field types: the array dimension survives the optional, and the sequence
    // fields are the same nominal type the decode temp uses.
    try testing.expectEqual(?[16]u8, @FieldType(OptSeqRec, "guid"));

    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    { // data: sequence<octet> = {0xAA, 0xBB, 0xCC}
        const h = try w.reservePlParam(10);
        try w.writeU32(3);
        try w.writeBytes(&[_]u8{ 0xAA, 0xBB, 0xCC });
        try w.patchPlParam(h);
    }
    { // names: sequence<string> = {"alpha", "beta"}
        const h = try w.reservePlParam(20);
        try w.writeU32(2);
        try w.writeString("alpha");
        try w.writeString("beta");
        try w.patchPlParam(h);
    }
    { // guid: octet[16]
        const h = try w.reservePlParam(30);
        try w.writeBytes(&[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
        try w.patchPlParam(h);
    }
    { // tail
        const h = try w.reservePlParam(40);
        try w.writeI32(-77);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var reader = try zidl_cdr.CdrReader.init(w.bytes());
    var rec: OptSeqRec = .{};
    try OptSeqRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc);

    try testing.expect(rec.data != null);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC }, rec.data.?._buffer.?[0..rec.data.?._length]);
    try testing.expect(rec.names != null);
    try testing.expectEqual(@as(u32, 2), rec.names.?._length);
    try testing.expectEqualStrings("alpha", std.mem.span(rec.names.?._buffer.?[0]));
    try testing.expectEqualStrings("beta", std.mem.span(rec.names.?._buffer.?[1]));
    try testing.expect(rec.guid != null);
    try testing.expectEqual(@as(u8, 16), rec.guid.?[15]);
    try testing.expectEqual(@as(i32, -77), rec.tail);

    // clone must deep-copy the optional sequences (independent buffers).
    var cl = try rec.clone(alloc);
    defer cl.deinit(alloc);
    try testing.expect(rec.data.?._buffer.? != cl.data.?._buffer.?);
    try testing.expect(rec.names.?._buffer.?[0] != cl.names.?._buffer.?[0]);
    try testing.expectEqualStrings("alpha", std.mem.span(cl.names.?._buffer.?[0]));
    try testing.expectEqual(@as(u8, 16), cl.guid.?[15]);

    // serialize → decode again: values survive a round-trip.
    var buf2_fixed: [1 << 16]u8 = undefined;
    var w2 = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf2_fixed, .xcdr1, .little);
    try w2.writePlEncapHeader();
    try OptSeqRec.serializePlCdr(&w2, rec);

    var r2 = try zidl_cdr.CdrReader.init(w2.bytes());
    var rec2: OptSeqRec = .{};
    try OptSeqRec.deserializeFromPlCdr(&rec2, &r2, alloc, .lenient);
    defer rec2.deinit(alloc);
    try testing.expectEqualStrings("beta", std.mem.span(rec2.names.?._buffer.?[1]));
    try testing.expectEqual(@as(i32, -77), rec2.tail);
}

test "pl_cdr fixture: @optional sequence / array members absent → null after decode" {
    const alloc = testing.allocator;
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(40);
        try w.writeI32(1);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var reader = try zidl_cdr.CdrReader.init(w.bytes());
    var rec: OptSeqRec = .{};
    try OptSeqRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc); // must be a no-op for the null optionals
    try testing.expect(rec.data == null);
    try testing.expect(rec.names == null);
    try testing.expect(rec.guid == null);

    var cl = try rec.clone(alloc);
    defer cl.deinit(alloc);
    try testing.expect(cl.names == null);
}

test "@optional sequence / array members round-trip on the @mutable (EMHEADER) path" {
    const alloc = testing.allocator;
    var names = [_][*:0]const u8{ "x", "yy" };
    const src = OptSeqRec{
        .data = .{ ._maximum = 2, ._length = 2, ._buffer = @constCast(&[_]u8{ 9, 8 }), ._release = false },
        .names = .{ ._maximum = 2, ._length = 2, ._buffer = &names, ._release = false },
        .guid = @splat(5),
        .tail = 3,
    };

    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try w.writeEncapHeader();
    try OptSeqRec.serialize(&w, src);

    var r = try zidl_cdr.CdrReader.init(w.bytes());
    var out: OptSeqRec = .{};
    try OptSeqRec.deserializeInto(&out, &r, alloc);
    defer out.deinit(alloc);

    try testing.expectEqualSlices(u8, &[_]u8{ 9, 8 }, out.data.?._buffer.?[0..out.data.?._length]);
    try testing.expectEqualStrings("yy", std.mem.span(out.names.?._buffer.?[1]));
    try testing.expectEqual(@as(u8, 5), out.guid.?[0]);

    var cl = try out.clone(alloc);
    defer cl.deinit(alloc);
    try testing.expect(out.data.?._buffer.? != cl.data.?._buffer.?);
    try testing.expectEqualStrings("x", std.mem.span(cl.names.?._buffer.?[0]));
}

test "@optional sequence / array members round-trip on the @appendable (XCDR2) path" {
    const alloc = testing.allocator;
    var names = [_][*:0]const u8{"solo"};
    const src = OptSeqRecApp{
        .data = .{ ._maximum = 3, ._length = 3, ._buffer = @constCast(&[_]u8{ 1, 2, 3 }), ._release = false },
        .names = .{ ._maximum = 1, ._length = 1, ._buffer = &names, ._release = false },
        .guid = null,
        .tail = -1,
    };

    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&buf_fixed, .xcdr2, .little);
    try w.writeEncapHeaderDelimited();
    try OptSeqRecApp.serialize(&w, src);

    var r = try zidl_cdr.CdrReader.init(w.bytes());
    var out: OptSeqRecApp = .{};
    try OptSeqRecApp.deserializeInto(&out, &r, alloc);
    defer out.deinit(alloc);

    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, out.data.?._buffer.?[0..out.data.?._length]);
    try testing.expectEqualStrings("solo", std.mem.span(out.names.?._buffer.?[0]));
    try testing.expect(out.guid == null);
    try testing.expectEqual(@as(i32, -1), out.tail);

    var cl = try out.clone(alloc);
    defer cl.deinit(alloc);
    try testing.expect(out.names.?._buffer.? != cl.names.?._buffer.?);
    try testing.expect(cl.guid == null);
}

test "pl_cdr fixture: plain @mutable struct still honours strict must-understand" {
    const alloc = testing.allocator;
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(16);
        try w.writeI32(5);
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(UNKNOWN_MUST_UNDERSTAND);
        try w.writeI32(0);
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var r_lenient = try zidl_cdr.CdrReader.init(w.bytes());
    var p_lenient: PlainRec = .{};
    try PlainRec.deserializeFromPlCdr(&p_lenient, &r_lenient, alloc, .lenient);
    try testing.expectEqual(@as(i32, 5), p_lenient.a);

    var r_strict = try zidl_cdr.CdrReader.init(w.bytes());
    var p_strict: PlainRec = .{};
    try testing.expectError(
        error.UnknownMustUnderstand,
        PlainRec.deserializeFromPlCdr(&p_strict, &r_strict, alloc, .strict),
    );
}

test "pl_cdr fixture: a vendor-specific PID aliasing a standard @id is retained, not misdecoded" {
    // RTI Connext-style vendor PID 0x8021: `0x8021 & 0x3FFF == 0x21 == guarded`'s
    // @id. Before the switch fix this dispatched into `guarded` and corrupted it
    // (or, for a struct member instead of a scalar, could misparse entirely).
    const VENDOR_ALIASING: u16 = 0x8021;
    const alloc = testing.allocator;
    var buf_fixed: [1 << 16]u8 = undefined;
    var w = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(VENDOR_ALIASING);
        try w.writeBytes(&[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04 });
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(5);
        try w.writeString("n");
        try w.patchPlParam(h);
    }
    try w.writePlSentinel();

    var reader = try zidl_cdr.CdrReader.init(w.bytes());
    var rec: VendorAliasRec = .{};
    try VendorAliasRec.deserializeFromPlCdr(&rec, &reader, alloc, .lenient);
    defer rec.deinit(alloc);

    try testing.expectEqual(@as(i32, 0), rec.guarded); // untouched, not corrupted
    try testing.expectEqualStrings("n", rec.name);
    try testing.expectEqual(@as(usize, 1), rec.unknown_params.len);
    try testing.expectEqual(VENDOR_ALIASING, rec.unknown_params[0].pid);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04 }, rec.unknown_params[0].bytes);
}

test "pl_cdr fixture: nested final optional members preserve parent alignment" {
    const alloc = testing.allocator;
    for ([_]bool{ false, true }) |present| {
        const value: fixture.NestedOptionalRec = .{
            .item = .{ .prefix = 0xa5, .number = if (present) 0x0102030405060708 else null, .tail = 0x1122334455667788 },
            .tail = -77,
        };
        var buf_fixed: [1 << 16]u8 = undefined;
        var writer = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed }).initFixed(&buf_fixed, .xcdr1, .little);
        try writer.writePlEncapHeader();
        try fixture.NestedOptionalRec.serializePlCdr(&writer, value);
        var reader = try zidl_cdr.CdrReader.init(writer.bytes());
        var decoded: fixture.NestedOptionalRec = .{};
        try fixture.NestedOptionalRec.deserializeFromPlCdr(&decoded, &reader, alloc, .strict);
        try testing.expectEqual(value.item.prefix, decoded.item.prefix);
        try testing.expectEqual(value.item.number, decoded.item.number);
        try testing.expectEqual(value.item.tail, decoded.item.tail);
        try testing.expectEqual(value.tail, decoded.tail);
        try testing.expectEqual(writer.bytes().len, reader.pos);
    }
}

const PlWriter = zidl_cdr.Writer(.{ .version = .xcdr1, .order = .little, .output = .fixed });

fn writeU32Param(w: *PlWriter, pid: u16, v: u32) !void {
    const h = try w.reservePlParam(pid);
    try w.writeU32(v);
    try w.patchPlParam(h);
}

fn writeStringParam(w: *PlWriter, pid: u16, v: []const u8) !void {
    const h = try w.reservePlParam(pid);
    try w.writeString(v);
    try w.patchPlParam(h);
}

test "pl_cdr fixture: a must-understand @id (0x4014) round-trips under its whole PID" {
    const alloc = testing.allocator;
    var rec: DomainRec = .{ .domainId = 3 };
    rec.domainTag = try zidl_cdr.BoundedArray(u8, 256).fromSlice("production");
    var storage: [256]u8 = undefined;
    var w = PlWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    try DomainRec.serializePlCdr(&w, rec);
    const bytes = w.bytes();
    // The tag's parameter header carries 0x4014 itself, not 0x0014.
    try testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{ 0x14, 0x40 }) != null);

    var r = try zidl_cdr.CdrReader.init(bytes);
    var out: DomainRec = .{};
    defer out.deinit(alloc);
    try DomainRec.deserializeFromPlCdr(&out, &r, alloc, .strict);
    try testing.expectEqual(@as(?u32, 3), out.domainId);
    try testing.expectEqualStrings("production", out.domainTag.?.slice());
    try testing.expectEqual(@as(usize, 0), out.unknown_params.len);
}

test "pl_cdr fixture: the must-understand bit does not alias a PID onto another member" {
    const alloc = testing.allocator;
    var storage: [256]u8 = undefined;
    var w = PlWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    try writeStringParam(&w, 0x0014, "not-a-tag"); // 0x4014 without its bit
    try writeU32Param(&w, 0x400f, 9); // 0x000f with the bit
    try w.writePlSentinel();

    var r = try zidl_cdr.CdrReader.init(w.bytes());
    var out: DomainRec = .{};
    defer out.deinit(alloc);
    try DomainRec.deserializeFromPlCdr(&out, &r, alloc, .lenient);
    try testing.expectEqual(@as(?u32, null), out.domainId);
    try testing.expect(out.domainTag == null);
    try testing.expectEqual(@as(usize, 2), out.unknown_params.len);
    try testing.expectEqual(@as(u16, 0x0014), out.unknown_params[0].pid);
    try testing.expectEqual(@as(u16, 0x400f), out.unknown_params[1].pid);

    // Strict: 0x400f is an unknown must-understand parameter.
    var rs = try zidl_cdr.CdrReader.init(w.bytes());
    var outs: DomainRec = .{};
    defer outs.deinit(alloc);
    try testing.expectError(error.UnknownMustUnderstand, DomainRec.deserializeFromPlCdr(&outs, &rs, alloc, .strict));
}

test "pl_cdr fixture: a must-understand string member enforces its bound" {
    const alloc = testing.allocator;
    var storage: [512]u8 = undefined;
    var w = PlWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    const too_long: [257]u8 = @splat('t');
    try writeStringParam(&w, 0x4014, &too_long);
    try w.writePlSentinel();

    var r = try zidl_cdr.CdrReader.init(w.bytes());
    var out: DomainRec = .{};
    defer out.deinit(alloc);
    try testing.expectError(error.StringTooLong, DomainRec.deserializeFromPlCdr(&out, &r, alloc, .lenient));
}
