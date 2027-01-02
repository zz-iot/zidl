//! Echoes the maps test.c passes through maps.idl's exported C API: the
//! result and the `out` parameter are copies of the `in` one, and an `inout`
//! one comes back with an entry added, so test.c sees every direction cross.
const std = @import("std");
const bindings = @import("zidl_bindings");
const Mp = @import("maps").Mp;

comptime {
    Mp.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        if (I != Mp.Echo) @compileError("unexpected interface");
        return .{ .ptr = bindings.NIL_PTR, .vtable = &vtable };
    }
};

const vtable: Mp.Echo.Vtable = .{
    .echo_dict = echoDict,
    .echo_holder = echoHolder,
    .echo_choice = echoChoice,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};

var native_allocator: std.heap.DebugAllocator(.{}) = .init;
var receiver: u8 = 0;
var box: bindings.EntityBox = .{ .ptr = &receiver, .vtable = &vtable };

/// What results are allocated with: the export frees them through
/// `get_allocator`.
fn alloc() std.mem.Allocator {
    return native_allocator.allocator();
}

extern fn zidl_cdr_get_allocator() callconv(.c) ?*const bindings.ZidlAllocator;

/// What the exported C API frees `out` and `inout` values with: the
/// allocator test.c registers, else libc's.
fn cAbiAlloc() std.mem.Allocator {
    if (zidl_cdr_get_allocator()) |za| return bindings.toAllocator(za);
    return std.heap.c_allocator;
}

fn copy(v: anytype, a: std.mem.Allocator) @TypeOf(v.*) {
    return bindings.cloneOwned(v.*, a) catch @panic("out of memory");
}

/// Adds `key` => `value` to `io`, through the C ABI allocator.
fn addString(io: *Mp.Dict, key: []const u8, value: []const u8) void {
    const a = cAbiAlloc();
    const k = a.dupe(u8, key) catch @panic("out of memory");
    const v = a.dupe(u8, value) catch @panic("out of memory");
    io.put(a, k, v) catch @panic("out of memory");
}

fn echoDict(_: *anyopaque, d: *const Mp.Dict, io: *Mp.Dict, o: *Mp.Dict) Mp.Dict {
    o.* = copy(d, cAbiAlloc());
    addString(io, "added", "yes");
    return copy(d, alloc());
}

fn echoHolder(_: *anyopaque, h: *const Mp.Holder, io: *Mp.Holder, o: *Mp.Holder) Mp.Holder {
    o.* = h.clone(cAbiAlloc()) catch @panic("out of memory");
    addString(&io.d, "added", "yes");
    const name = cAbiAlloc().dupe(u8, "new") catch @panic("out of memory");
    io.p.put(cAbiAlloc(), 99, .{ .name = name, .age = 1 }) catch @panic("out of memory");
    io.counts.put(cAbiAlloc(), 7, 49) catch @panic("out of memory");
    return h.clone(alloc()) catch @panic("out of memory");
}

fn echoChoice(_: *anyopaque, c: *const Mp.Choice, io: *Mp.Choice, o: *Mp.Choice) Mp.Choice {
    o.* = c.clone(cAbiAlloc()) catch @panic("out of memory");
    switch (io._d) {
        1 => addString(&io._u.d, "added", "yes"),
        2 => {
            const k = cAbiAlloc().dupe(u8, "added") catch @panic("out of memory");
            io._u.scores.put(cAbiAlloc(), k, 1) catch @panic("out of memory");
        },
        else => io._u.n += 1,
    }
    return c.clone(alloc()) catch @panic("out of memory");
}

fn deinit(_: *anyopaque) void {}

fn getHandle(_: *anyopaque) *anyopaque {
    return &box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return alloc();
}

export fn test_maps_echo() callconv(.c) *anyopaque {
    return &box;
}

/// Whether every result the provider allocated was freed.
export fn test_maps_native_is_clean() callconv(.c) bool {
    return native_allocator.deinit() == .ok;
}
