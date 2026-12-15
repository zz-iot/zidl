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
    .echo = echo,
    .update = update,
    .echo_payload = echoPayload,
    .echo_wrapped = echoWrapped,
    .echo_collections = echoCollections,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};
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

fn echoCollections(_: *anyopaque, value: *const Collections) Collections {
    return .{
        .tag = value.tag,
        .fixed_values = value.fixed_values,
        .grid = value.grid,
        .bounded_values = value.bounded_values,
        .unbounded_values = value.unbounded_values.clone(std.heap.c_allocator) catch unreachable,
        .maybe_fixed = value.maybe_fixed,
        .maybe_grid = value.maybe_grid,
        .maybe_bounded = value.maybe_bounded,
        .maybe_unbounded = if (value.maybe_unbounded) |seq| seq.clone(std.heap.c_allocator) catch unreachable else null,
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
    return std.heap.c_allocator;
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
