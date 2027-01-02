//! Implements anon.idl over its exported C API: `swap` echoes `m` as its
//! result and `out` parameter and adds an entry to `io`, as provider.zig's
//! `echo_dict` does; `watch` keeps no listener. Its exports are what test.c
//! and test.rs call.
const std = @import("std");
const bindings = @import("zidl_bindings");
const An = @import("anon").An;

comptime {
    An.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        return switch (I) {
            An.Bag => .{ .ptr = bindings.NIL_PTR, .vtable = &bag_vtable },
            An.Hub => .{ .ptr = bindings.NIL_PTR, .vtable = &hub_vtable },
            else => @compileError("unexpected interface"),
        };
    }
};

const Map = std.StringArrayHashMapUnmanaged(i32);

const bag_vtable: An.Bag.Vtable = .{
    .swap = swap,
    .deinit = noDeinit,
    .get_c_abi_handle = bagHandle,
    .get_allocator = getAllocator,
};

const hub_vtable: An.Hub.Vtable = .{
    .watch = watch,
    .deinit = noDeinit,
    .get_c_abi_handle = hubHandle,
    .get_allocator = getAllocator,
};

var native_allocator: std.heap.DebugAllocator(.{}) = .init;
var bag: u8 = 0;
var bag_box: bindings.EntityBox = .{ .ptr = &bag, .vtable = &bag_vtable };
var hub: u8 = 0;
var hub_box: bindings.EntityBox = .{ .ptr = &hub, .vtable = &hub_vtable };

/// What results are allocated with: the export frees them through
/// `get_allocator`.
fn alloc() std.mem.Allocator {
    return native_allocator.allocator();
}

extern fn zidl_cdr_get_allocator() callconv(.c) ?*const bindings.ZidlAllocator;

/// What the exported C API frees `out` and `inout` values with.
fn cAbiAlloc() std.mem.Allocator {
    if (zidl_cdr_get_allocator()) |za| return bindings.toAllocator(za);
    return std.heap.c_allocator;
}

fn swap(_: *anyopaque, m: *const Map, io: *Map, o: *Map) Map {
    o.* = bindings.cloneOwned(m.*, cAbiAlloc()) catch @panic("out of memory");
    const k = cAbiAlloc().dupe(u8, "added") catch @panic("out of memory");
    io.put(cAbiAlloc(), k, 1) catch @panic("out of memory");
    return bindings.cloneOwned(m.*, alloc()) catch @panic("out of memory");
}

fn watch(_: *anyopaque, _: ?*const An.Seen) void {}

fn noDeinit(_: *anyopaque) void {}

fn bagHandle(_: *anyopaque) *anyopaque {
    return &bag_box;
}

fn hubHandle(_: *anyopaque) *anyopaque {
    return &hub_box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return alloc();
}

export fn test_anon_bag() callconv(.c) *anyopaque {
    return &bag_box;
}

/// Whether every result the provider allocated was freed.
export fn test_anon_native_is_clean() callconv(.c) bool {
    return native_allocator.deinit() == .ok;
}
