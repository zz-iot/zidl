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
    .echo_texts = echoTexts,
    .echo_names = echoNames,
    .echo_ext = echoExt,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};

var native_allocator: std.heap.DebugAllocator(.{}) = .init;
var receiver: u8 = 0;
var box: bindings.EntityBox = .{ .ptr = &receiver, .vtable = &vtable };

/// The listener the echoes report their `in` values to, as C's layout.
var watcher: ?Mir.Watcher = null;

export fn test_mirrors_watch(w: ?*const Mir.Watcher) callconv(.c) void {
    watcher = if (w) |p| p.* else null;
}

fn watch(comptime name: []const u8, comptime field: []const u8, v: anytype) void {
    const w = watcher orelse return;
    var m = std.mem.zeroes(@field(Mir, name ++ "CAbi"));
    @field(Mir, name ++ "ToCAbi")(v, &m);
    defer @field(Mir, name ++ "CAbiFree")(&m);
    @field(w, field).?(&m, w.listener_data);
}

/// Called first by each echo: what it allocates must not fail.
fn enter() void {
    c_fail_at = 0;
}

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
    enter();
    o.* = h.clone(cAbiAlloc()) catch unreachable;
    io.the_plain.a += 1;
    io._base.id = if (io._base.id) |id| id + 1 else 1;
    return h.clone(alloc()) catch unreachable;
}

fn echoMixed(_: *anyopaque, m: *const Mir.Mixed, io: *Mir.Mixed, o: *Mir.Mixed) Mir.Mixed {
    enter();
    o.* = m.clone(cAbiAlloc()) catch unreachable;
    if (io._d == 1) io._u.a += 1;
    return m.clone(alloc()) catch unreachable;
}

fn echoByKind(_: *anyopaque, b: *const Mir.ByKind) Mir.ByKind {
    enter();
    return b.clone(alloc()) catch unreachable;
}

fn echoFlag(_: *anyopaque, f: *const Mir.Flag) Mir.Flag {
    enter();
    watch("Flag", "on_flag", f);
    return f.clone(alloc()) catch unreachable;
}

fn echoScalar(_: *anyopaque, s: *const Mir.Scalar) Mir.Scalar {
    enter();
    return s.*;
}

fn echoNode(_: *anyopaque, n: *const Mir.Node) Mir.Node {
    enter();
    watch("Node", "on_node", n);
    return n.clone(alloc()) catch unreachable;
}

fn echoBag(_: *anyopaque, b: *const Mir.Bag) Mir.Bag {
    enter();
    return b.clone(alloc()) catch unreachable;
}

fn echoWide(_: *anyopaque, w: *const Mir.WideChild, io: *Mir.WideChild, o: *Mir.WideChild) Mir.WideChild {
    enter();
    o.* = w.clone(cAbiAlloc()) catch unreachable;
    io._base.v = io._base.v * 2;
    return w.clone(alloc()) catch unreachable;
}

fn echoBounded(_: *anyopaque, b: *const Mir.Bounded, io: *Mir.Bounded, o: *Mir.Bounded) Mir.Bounded {
    enter();
    watch("Bounded", "on_bounded", b);
    o.* = b.clone(cAbiAlloc()) catch unreachable;
    if (io.few.len > 0) io.few.buf[0] += 1;
    return b.clone(alloc()) catch unreachable;
}

fn echoNames(_: *anyopaque, nm: *const Mir.Names) Mir.Names {
    enter();
    return nm.clone(alloc()) catch unreachable;
}

fn echoTexts(_: *anyopaque, t: *const Mir.Texts, io: *Mir.Texts, o: *Mir.Texts) Mir.Texts {
    enter();
    watch("Texts", "on_texts", t);
    o.* = t.clone(cAbiAlloc()) catch unreachable;
    if (io.wcode.len > 0) io.wcode.buf[0] = std.ascii.toUpper(@intCast(io.wcode.buf[0]));
    return t.clone(alloc()) catch unreachable;
}

fn echoExt(_: *anyopaque, e: *const Mir.Ext, io: *Mir.Ext, o: *Mir.Ext) Mir.Ext {
    enter();
    watch("Lone", "on_lone", &e.solo);
    o.* = e.clone(cAbiAlloc()) catch unreachable;
    if (io.held) |p| p.n += 1;
    return e.clone(alloc()) catch unreachable;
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

/// Counts what the C ABI allocates through zidl_cdr, as test.c does, for a
/// binding's test that can't register its own allocator: libc's, with every
/// live block and byte counted.
var c_live_blocks: usize = 0;
var c_live_bytes: usize = 0;
var c_counting = false;

/// The allocation, counted from test_mirrors_fail_c_allocation, that
/// fails; 0 for none. Entering the provider disarms it: the provider's own
/// copies assume they succeed.
var c_fail_at: usize = 0;
var c_allocs_since_armed: usize = 0;

fn countAlloc(_: ?*anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8 {
    if (c_fail_at != 0) {
        c_allocs_since_armed += 1;
        if (c_allocs_since_armed == c_fail_at) return null;
    }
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
export fn test_mirrors_count_c_allocations() callconv(.c) void {
    zidl_cdr_set_allocator(&counting);
    c_counting = true;
}

/// Fails the `n`th C ABI allocation from now (1 for the next); 0 disarms.
export fn test_mirrors_fail_c_allocation(n: usize) callconv(.c) void {
    c_fail_at = n;
    c_allocs_since_armed = 0;
}

/// Blocks the C ABI has allocated through zidl_cdr and not freed.
export fn test_mirrors_c_blocks_live() callconv(.c) usize {
    return c_live_blocks;
}

/// Whether every value the provider allocated was freed, and, once
/// counting, every block the C ABI allocated through zidl_cdr.
export fn test_mirrors_allocator_is_clean() callconv(.c) bool {
    const native = native_allocator.deinit() == .ok;
    if (c_counting and (c_live_blocks != 0 or c_live_bytes != 0)) {
        std.debug.print("C ABI blocks still live: {d} ({d} bytes)\n", .{ c_live_blocks, c_live_bytes });
        return false;
    }
    return native;
}
