//! Echoes each value test.c passes through mirrors.idl's exported C API:
//! the result and an `out` parameter are copies of the `in` one, and an
//! `inout` one comes back changed, so test.c sees every direction cross.
const std = @import("std");
const bindings = @import("zidl_bindings");
const Mir = @import("mirrors").Mir;

comptime {
    Mir.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        if (I != Mir.Echo) @compileError("unexpected interface");
        return .{ .ptr = bindings.NIL_PTR, .vtable = &vtable };
    }
};

const vtable: Mir.Echo.Vtable = .{
    .echo_holder = echoHolder,
    .echo_mixed = echoMixed,
    .echo_by_kind = echoByKind,
    .echo_flag = echoFlag,
    .echo_scalar = echoScalar,
    .echo_node = echoNode,
    .echo_bag = echoBag,
    .echo_wide = echoWide,
    .echo_bounded = echoBounded,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};

var native_allocator: std.heap.DebugAllocator(.{}) = .init;
var receiver: u8 = 0;
var box: bindings.EntityBox = .{ .ptr = &receiver, .vtable = &vtable };

fn alloc() std.mem.Allocator {
    return native_allocator.allocator();
}

extern fn zidl_cdr_get_allocator() callconv(.c) ?*const bindings.ZidlAllocator;

/// What the exported C API frees an `out` value with: the allocator the
/// caller registered (test.c's counts every block), else libc's.
fn cAbiAlloc() std.mem.Allocator {
    if (zidl_cdr_get_allocator()) |za| return bindings.toAllocator(za);
    return std.heap.c_allocator;
}

fn echoHolder(_: *anyopaque, h: *const Mir.Holder, io: *Mir.Holder, o: *Mir.Holder) Mir.Holder {
    o.* = h.clone(cAbiAlloc()) catch unreachable;
    io.the_plain.a += 1;
    io._base.id = if (io._base.id) |id| id + 1 else 1;
    return h.clone(alloc()) catch unreachable;
}

fn echoMixed(_: *anyopaque, m: *const Mir.Mixed, io: *Mir.Mixed, o: *Mir.Mixed) Mir.Mixed {
    o.* = m.clone(cAbiAlloc()) catch unreachable;
    if (io._d == 1) io._u.a += 1;
    return m.clone(alloc()) catch unreachable;
}

fn echoByKind(_: *anyopaque, b: *const Mir.ByKind) Mir.ByKind {
    return b.clone(alloc()) catch unreachable;
}

fn echoFlag(_: *anyopaque, f: *const Mir.Flag) Mir.Flag {
    return f.clone(alloc()) catch unreachable;
}

fn echoScalar(_: *anyopaque, s: *const Mir.Scalar) Mir.Scalar {
    return s.*;
}

fn echoNode(_: *anyopaque, n: *const Mir.Node) Mir.Node {
    return n.clone(alloc()) catch unreachable;
}

fn echoBag(_: *anyopaque, b: *const Mir.Bag) Mir.Bag {
    return b.clone(alloc()) catch unreachable;
}

fn echoWide(_: *anyopaque, w: *const Mir.WideChild, io: *Mir.WideChild, o: *Mir.WideChild) Mir.WideChild {
    o.* = w.clone(cAbiAlloc()) catch unreachable;
    io._base.v = io._base.v * 2;
    return w.clone(alloc()) catch unreachable;
}

fn echoBounded(_: *anyopaque, b: *const Mir.Bounded, io: *Mir.Bounded, o: *Mir.Bounded) Mir.Bounded {
    o.* = b.clone(cAbiAlloc()) catch unreachable;
    if (io.few.len > 0) io.few.buf[0] += 1;
    return b.clone(alloc()) catch unreachable;
}

fn deinit(_: *anyopaque) void {}

fn getHandle(_: *anyopaque) *anyopaque {
    return &box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return alloc();
}

export fn test_mirrors_echo() callconv(.c) *anyopaque {
    return &box;
}

/// Whether every value the provider allocated was freed.
export fn test_mirrors_allocator_is_clean() callconv(.c) bool {
    return native_allocator.deinit() == .ok;
}
