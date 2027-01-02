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

/// Counts what the C ABI allocates through zidl_cdr, as test.c does, for a
/// binding's test that can't register its own allocator: libc's, with every
/// live block and byte counted.
var c_live_blocks: usize = 0;
var c_live_bytes: usize = 0;
var c_counting = false;

fn countAlloc(_: ?*anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8 {
    const p = std.heap.c_allocator.rawAlloc(len, .fromByteUnits(alignment), @returnAddress()) orelse return null;
    c_live_blocks += 1;
    c_live_bytes += len;
    return p;
}

fn countResize(_: ?*anyopaque, ptr: ?[*]u8, old_len: usize, new_len: usize, alignment: usize) callconv(.c) bool {
    const p = ptr orelse return false;
    if (!std.heap.c_allocator.rawResize(p[0..old_len], .fromByteUnits(alignment), new_len, @returnAddress())) return false;
    c_live_bytes = c_live_bytes - old_len + new_len;
    return true;
}

fn countFree(_: ?*anyopaque, ptr: ?[*]u8, len: usize, alignment: usize) callconv(.c) void {
    const p = ptr orelse return;
    // A block freed with a length it wasn't allocated with shows in the bytes.
    c_live_blocks -%= 1;
    c_live_bytes -%= len;
    std.heap.c_allocator.rawFree(p[0..len], .fromByteUnits(alignment), @returnAddress());
}

const counting: bindings.ZidlAllocator = .{ .ctx = null, .alloc = countAlloc, .resize = countResize, .free = countFree };

extern fn zidl_cdr_set_allocator(allocator: ?*const bindings.ZidlAllocator) callconv(.c) void;

/// Registers the counting allocator; call it before the C ABI allocates.
export fn test_maps_count_c_allocations() callconv(.c) void {
    zidl_cdr_set_allocator(&counting);
    c_counting = true;
}

/// Whether every result the provider allocated was freed, and, once
/// counting, every block the C ABI allocated through zidl_cdr.
export fn test_maps_allocator_is_clean() callconv(.c) bool {
    const native = test_maps_native_is_clean();
    if (c_counting and (c_live_blocks != 0 or c_live_bytes != 0)) {
        std.debug.print("C ABI blocks still live: {d} ({d} bytes)\n", .{ c_live_blocks, c_live_bytes });
        return false;
    }
    return native;
}
