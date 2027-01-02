//! Echoes the values test.c passes through ifaces.idl's exported C API: the
//! result and the `out` parameter are copies of the `in` one, and an `inout`
//! one comes back changed, so test.c sees every direction cross. A NULL
//! handle reaches the provider as its nil Node, and its nil goes back as NULL.
const std = @import("std");
const bindings = @import("zidl_bindings");
const Ci = @import("ifaces").Ci;

comptime {
    Ci.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        if (I == Ci.Node) return .{ .ptr = bindings.NIL_PTR, .vtable = &nil_node_vtable };
        if (I == Ci.Registry) return .{ .ptr = bindings.NIL_PTR, .vtable = &registry_vtable };
        @compileError("unexpected interface");
    }
};

// ── Nodes ────────────────────────────────────────────────────────────────────

const NodeImpl = struct {
    id: i32 = 0,
    box: bindings.EntityBox = undefined,
};

var nodes: [8]NodeImpl = @splat(.{});
var node_count: usize = 0;

const node_vtable: Ci.Node.Vtable = .{
    .id = nodeId,
    .deinit = noDeinit,
    .get_c_abi_handle = nodeHandle,
    .get_allocator = getAllocator,
};

const nil_node_vtable: Ci.Node.Vtable = .{
    .id = nilId,
    .deinit = noDeinit,
    .get_c_abi_handle = nilHandle,
    .get_allocator = getAllocator,
};

fn impl(ptr: *anyopaque) *NodeImpl {
    return @ptrCast(@alignCast(ptr));
}

fn nodeId(ptr: *anyopaque) i32 {
    return impl(ptr).id;
}

fn nodeHandle(ptr: *anyopaque) *anyopaque {
    return &impl(ptr).box;
}

fn nilId(_: *anyopaque) i32 {
    return -1;
}

fn nilHandle(_: *anyopaque) *anyopaque {
    @panic("the nil Node has no handle");
}

fn node(v: Ci.Node) ?*NodeImpl {
    if (v.ptr == bindings.NIL_PTR) return null;
    return impl(v.ptr);
}

fn noDeinit(_: *anyopaque) void {}

// ── Registry ─────────────────────────────────────────────────────────────────

const registry_vtable: Ci.Registry.Vtable = .{
    .make = make,
    .echo_desc = echoDesc,
    .echo_nodes = echoNodes,
    .echo_pick = echoPick,
    .deinit = noDeinit,
    .get_c_abi_handle = registryHandle,
    .get_allocator = getAllocator,
};

var registry: u8 = 0;
var registry_box: bindings.EntityBox = .{ .ptr = &registry, .vtable = &registry_vtable };

/// How many nil Nodes the provider has been given inside a value.
var nils_seen: u32 = 0;

fn make(_: *anyopaque, id: i32) Ci.Node {
    if (node_count == nodes.len) @panic("too many nodes");
    const n = &nodes[node_count];
    node_count += 1;
    n.* = .{ .id = id };
    n.box = .{ .ptr = n, .vtable = &node_vtable };
    return .{ .ptr = n, .vtable = &node_vtable };
}

var native_allocator: std.heap.DebugAllocator(.{}) = .init;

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

fn copy(v: anytype, a: std.mem.Allocator) @TypeOf(v.*) {
    return bindings.cloneOwned(v.*, a) catch @panic("out of memory");
}

/// Appends `n` to sequence `seq`, through the C ABI allocator.
fn append(seq: anytype, n: Ci.Node) void {
    const a = cAbiAlloc();
    const len = seq._length;
    const buf = a.alloc(Ci.Node, len + 1) catch @panic("out of memory");
    if (seq._buffer) |old| {
        @memcpy(buf[0..len], old[0..len]);
        if (seq._release) a.free(old[0..seq._maximum]);
    }
    buf[len] = n;
    seq.* = .{ ._maximum = len + 1, ._length = len + 1, ._buffer = buf.ptr, ._release = true };
}

fn put(m: *Ci.Nodes, key: []const u8, n: Ci.Node) void {
    const k = cAbiAlloc().dupe(u8, key) catch @panic("out of memory");
    m.put(cAbiAlloc(), k, n) catch @panic("out of memory");
}

fn countNils(d: *const Ci.Desc) void {
    if (node(d.base) == null) nils_seen += 1;
    for (d.pair) |n| {
        if (node(n) == null) nils_seen += 1;
    }
    for (d.named.values()) |n| {
        if (node(n) == null) nils_seen += 1;
    }
}

fn echoDesc(_: *anyopaque, d: *const Ci.Desc, io: *Ci.Desc, o: *Ci.Desc) Ci.Desc {
    countNils(d);
    o.* = d.clone(cAbiAlloc()) catch @panic("out of memory");
    io.tag += 1;
    append(&io.kids, io.base);
    put(&io.named, "base", io.base);
    io.pair[1] = io.pair[0];
    return d.clone(alloc()) catch @panic("out of memory");
}

fn echoNodes(_: *anyopaque, n: *const Ci.Nodes, io: *Ci.Nodes, o: *Ci.Nodes) Ci.Nodes {
    for (n.values()) |v| {
        if (node(v) == null) nils_seen += 1;
    }
    o.* = copy(n, cAbiAlloc());
    put(io, "made", make(undefined, 42));
    return copy(n, alloc());
}

fn echoPick(_: *anyopaque, pk: *const Ci.Pick, io: *Ci.Pick, o: *Ci.Pick) Ci.Pick {
    o.* = pk.clone(cAbiAlloc()) catch @panic("out of memory");
    switch (io._d) {
        1 => io._u.one = make(undefined, node(io._u.one).?.id + 100),
        2 => append(&io._u.many, make(undefined, 7)),
        else => io._u.none += 1,
    }
    return pk.clone(alloc()) catch @panic("out of memory");
}

fn registryHandle(_: *anyopaque) *anyopaque {
    return &registry_box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return alloc();
}

export fn test_ifaces_registry() callconv(.c) *anyopaque {
    return &registry_box;
}

export fn test_ifaces_nils_seen() callconv(.c) u32 {
    return nils_seen;
}

/// Whether every result the provider allocated was freed.
export fn test_ifaces_native_is_clean() callconv(.c) bool {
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
export fn test_ifaces_count_c_allocations() callconv(.c) void {
    zidl_cdr_set_allocator(&counting);
    c_counting = true;
}

/// Whether every result the provider allocated was freed, and, once
/// counting, every block the C ABI allocated through zidl_cdr.
export fn test_ifaces_allocator_is_clean() callconv(.c) bool {
    const native = test_ifaces_native_is_clean();
    if (c_counting and (c_live_blocks != 0 or c_live_bytes != 0)) {
        std.debug.print("C ABI blocks still live: {d} ({d} bytes)\n", .{ c_live_blocks, c_live_bytes });
        return false;
    }
    return native;
}
