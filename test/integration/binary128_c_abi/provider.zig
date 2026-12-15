const std = @import("std");
const bindings = @import("zidl_bindings");
const Wide = @import("wide_abi").WideAbi;
const prefix = if (@hasDecl(Wide, "Test_Calc")) "Test_" else "";
const Calc = @field(Wide, prefix ++ "Calc");
const Values = @field(Wide, prefix ++ "Values");
const ValuesAlias = @field(Wide, prefix ++ "ValuesAlias");
const BoundedValues = @field(Wide, prefix ++ "BoundedValues");
const Payload = @field(Wide, prefix ++ "Payload");
const PayloadCAbi = @field(Wide, prefix ++ "PayloadCAbi");
const Wrapped = @field(Wide, prefix ++ "Wrapped");
const Collections = @field(Wide, prefix ++ "Collections");
const CollectionsCAbi = @field(Wide, prefix ++ "CollectionsCAbi");
const WrappedCAbi = @field(Wide, prefix ++ "WrappedCAbi");

comptime {
    Wide.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        if (I != Calc) @compileError("unexpected interface");
        return .{ .ptr = bindings.NIL_PTR, .vtable = &vtable };
    }

    pub fn constructors(comptime I: type) type {
        if (I != Calc) @compileError("unexpected interface");
        return struct {
            pub fn create(_: std.mem.Allocator, input: ?*const BoundedValues) !Calc {
                const seq = input orelse return error.InvalidInput;
                if (seq.slice().len != 2) return error.InvalidInput;
                return .{ .ptr = &receiver, .vtable = &vtable };
            }
        };
    }

    pub fn statics(comptime I: type) type {
        if (I != Calc) @compileError("unexpected interface");
        return struct {
            pub fn count_values(input: *const ValuesAlias) u32 {
                return input._length;
            }
        };
    }
};

const vtable: Calc.Vtable = .{
    .destroy = deinit,
    .bounded_at = boundedAt,
    .value_at = valueAt,
    .get_bounded = getBounded,
    .get_values = getValues,
    .copy_values = copyValues,
    .fill_sequences = fillSequences,
    .edit_sequences = editSequences,
    .echo = echo,
    .update = update,
    .echo_payload = echoPayload,
    .echo_wrapped = echoWrapped,
    .echo_collections = echoCollections,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};
var native_allocator: std.heap.DebugAllocator(.{}) = .init;
var empty_buffer: [0]u8 = .{};
var failing_allocator = std.heap.FixedBufferAllocator.init(&empty_buffer);
var fail_allocations = false;
var receiver: u8 = 0;
var box: bindings.EntityBox = .{ .ptr = &receiver, .vtable = &vtable };

fn boundedAt(_: *anyopaque, input: ?*const BoundedValues, index: u32) f128 {
    const seq = input orelse return 0;
    if (index >= seq.slice().len) return 0;
    return seq.slice()[index];
}

fn valueAt(_: *anyopaque, input: ?*const Values, index: u32) f128 {
    const seq = input orelse return 0;
    if (index >= seq._length) return 0;
    return seq._buffer.?[index];
}

const return_bits: u128 = 0x7fff49db3955a7248f9901c0a0eeba17;
var borrowed_return = [_]f128{@bitCast(return_bits)};

fn getBounded(_: *anyopaque, fill: bool) BoundedValues {
    var result: BoundedValues = .{};
    if (fill) result.appendAssumeCapacity(@bitCast(return_bits));
    return result;
}

fn getValues(ptr: *anyopaque, kind: u32, extra: ?*BoundedValues) ValuesAlias {
    if (extra) |out| out.* = getBounded(ptr, true);
    if (kind == 1) return .{ ._maximum = 1, ._length = 1, ._buffer = &borrowed_return };
    if (kind == 2) return .{};
    var result: Values = .{};
    fillSequence(&result, @bitCast(return_bits), getAllocator(ptr));
    if (kind == 3 and result._buffer != null) result._length = 2;
    return result;
}

fn copyValues(ptr: *anyopaque, input: ?*const Values, output: ?*Values) u32 {
    const src = input orelse return 0;
    if (output) |dst| dst.* = src.clone(getAllocator(ptr)) catch .{};
    return src._length;
}

fn fillSequences(ptr: *anyopaque, first: ?*Values, second: ?*Values, bounded: ?*BoundedValues) u32 {
    const alloc = getAllocator(ptr);
    const one: f128 = @bitCast(@as(u128, 0x3fff0000000000000000000000000001));
    if (first) |seq| fillSequence(seq, one, alloc);
    if (second) |seq| fillSequence(seq, -one, alloc);
    if (bounded) |seq| seq.appendAssumeCapacity(one);
    return 0x10203040;
}

fn fillSequence(seq: *Values, value: f128, alloc: std.mem.Allocator) void {
    const buffer = alloc.alloc(f128, 1) catch return;
    buffer[0] = value;
    seq.* = .{ ._maximum = 1, ._length = 1, ._buffer = buffer.ptr, ._release = true };
}

fn editSequences(ptr: *anyopaque, previous: ?*Values, current: *ValuesAlias, bounded: ?*BoundedValues) u32 {
    if (previous) |seq| seq.* = current.clone(getAllocator(ptr)) catch .{};
    if (current._buffer) |buffer| {
        if (current._length != 0) buffer[0] = flipSign(buffer[0]);
    }
    if (bounded) |seq| {
        if (seq.sliceMut().len != 0) seq.sliceMut()[0] = flipSign(seq.slice()[0]);
    }
    return current._length;
}

fn flipSign(value: f128) f128 {
    return @bitCast(@as(u128, @bitCast(value)) ^ (@as(u128, 1) << 127));
}

export fn test_wide_fail_allocations(fail: bool) callconv(.c) void {
    fail_allocations = fail;
}

export fn test_wide_allocator_is_clean() callconv(.c) bool {
    return native_allocator.deinit() == .ok;
}

fn echo(_: *anyopaque, value: f128) f128 {
    return value;
}

fn update(_: *anyopaque, value: *f128, previous: *f128) u32 {
    previous.* = value.*;
    const bits: u128 = @bitCast(value.*);
    value.* = @bitCast(bits ^ (@as(u128, 1) << 127));
    return 0x10203040;
}

fn echoPayload(_: *anyopaque, value: *const Payload) Payload {
    return .{
        .tag = value.tag ^ 0xff,
        .value = value.value,
        .tail = value.tail + 1,
        .maybe = value.maybe,
        .counter = if (value.counter) |count| count + 1 else null,
    };
}

fn echoWrapped(ptr: *anyopaque, value: *const Wrapped) Wrapped {
    return .{ .tag = value.tag, .body = echoPayload(ptr, &value.body) };
}

fn echoCollections(ptr: *anyopaque, value: *const Collections) Collections {
    const alloc = getAllocator(ptr);
    return .{
        .tag = value.tag,
        .fixed_values = value.fixed_values,
        .grid = value.grid,
        .bounded_values = value.bounded_values,
        .unbounded_values = value.unbounded_values.clone(alloc) catch unreachable,
        .maybe_fixed = value.maybe_fixed,
        .maybe_grid = value.maybe_grid,
        .maybe_bounded = value.maybe_bounded,
        .maybe_unbounded = if (value.maybe_unbounded) |seq| seq.clone(alloc) catch unreachable else null,
    };
}

export fn test_collections_layout(out: *[6]usize) callconv(.c) void {
    out.* = .{
        @sizeOf(CollectionsCAbi),
        @offsetOf(CollectionsCAbi, "fixed_values"),
        @offsetOf(CollectionsCAbi, "grid"),
        @offsetOf(CollectionsCAbi, "bounded_values"),
        @offsetOf(CollectionsCAbi, "unbounded_values"),
        @sizeOf(@FieldType(CollectionsCAbi, "bounded_values")),
    };
}

fn deinit(_: *anyopaque) void {}

fn getHandle(_: *anyopaque) *anyopaque {
    return &box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return if (fail_allocations) failing_allocator.allocator() else native_allocator.allocator();
}

export fn test_wide_calc() callconv(.c) *anyopaque {
    return &box;
}

export fn test_wide_layout(out: *[9]usize) callconv(.c) void {
    out.* = .{
        @sizeOf(PayloadCAbi),
        @alignOf(PayloadCAbi),
        @offsetOf(PayloadCAbi, "tag"),
        @offsetOf(PayloadCAbi, "value"),
        @offsetOf(PayloadCAbi, "tail"),
        @sizeOf(WrappedCAbi),
        @offsetOf(WrappedCAbi, "body"),
        @offsetOf(PayloadCAbi, "_present"),
        @offsetOf(PayloadCAbi, "maybe"),
    };
}

export fn test_wide_default() callconv(.c) @FieldType(PayloadCAbi, "value") {
    const value: PayloadCAbi = .{};
    return value.value;
}
