//! Keeps the strings test.c and test.cpp pass through strings.idl's
//! exported C API, and fills and edits their `out` and `inout` ones, each
//! through the allocator C frees them with.
const std = @import("std");
const bindings = @import("zidl_bindings");
const Str = @import("strings").Str;
const Note = @import("notes").Note;

comptime {
    Str.exportCAbi(Provider);
}

const Provider = struct {
    pub fn nil(comptime I: type) I {
        if (I != Str.Texts) @compileError("unexpected interface");
        return .{ .ptr = bindings.NIL_PTR, .vtable = &vtable };
    }
};

const vtable: Str.Texts.Vtable = .{
    .get_name = getName,
    .rename = rename,
    .short_name = shortName,
    .fill = fill,
    .edit = edit,
    .get_label = getLabel,
    .set_label = setLabel,
    .deinit = deinit,
    .get_c_abi_handle = getHandle,
    .get_allocator = getAllocator,
};

var receiver: u8 = 0;
var box: bindings.EntityBox = .{ .ptr = &receiver, .vtable = &vtable };

extern fn zidl_cdr_get_allocator() callconv(.c) ?*const bindings.ZidlAllocator;

/// What the exported C API frees an `out` string with: the allocator the
/// caller registered, else libc's.
fn cAbiAlloc() std.mem.Allocator {
    if (zidl_cdr_get_allocator()) |za| return bindings.toAllocator(za);
    return std.heap.c_allocator;
}

/// A `Name` the provider keeps: results are borrowed from it.
const Kept = struct {
    buf: [9:0]u8 = @splat(0),

    fn set(self: *Kept, s: [*:0]const u8) void {
        const v = std.mem.span(s);
        std.debug.assert(v.len <= 8);
        @memcpy(self.buf[0..v.len], v);
        self.buf[v.len] = 0;
    }
};

var name: Kept = .{};
var label: Kept = .{};

fn getName(_: *anyopaque) [*:0]const u8 {
    return &name.buf;
}

fn rename(_: *anyopaque, n: [*:0]const u8) void {
    name.set(n);
}

fn getLabel(_: *anyopaque) [*:0]const u8 {
    return &label.buf;
}

fn setLabel(_: *anyopaque, v: [*:0]const u8) void {
    label.set(v);
}

fn shortName(_: *anyopaque) [*:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral("sh");
}

fn dupe(comptime T: type, s: []const T) [:0]const T {
    return cAbiAlloc().dupeSentinel(T, s, 0) catch @panic("out of memory");
}

/// Replaces the string in `slot`, freeing the one it held: an empty one is
/// never the callee's.
fn replace(comptime T: type, slot: *[:0]const T, v: [:0]const T) void {
    if (slot.len != 0) cAbiAlloc().free(slot.*);
    slot.* = v;
}

/// Each `out` slot starts empty; `n` is left so.
fn fill(_: *anyopaque, t: *[:0]const u8, w: *[:0]const u16, n: *[:0]const u8) void {
    std.debug.assert(t.len == 0 and w.len == 0 and n.len == 0);
    t.* = dupe(u8, "filled");
    w.* = dupe(u16, std.unicode.utf8ToUtf16LeStringLiteral("wide"));
}

/// `t` gains a "!" unless it is "keep"; `w` becomes "W"; `n` becomes empty;
/// `s` is left as it came.
fn edit(_: *anyopaque, t: *[:0]const u8, w: *[:0]const u16, n: *[:0]const u8, _: *[:0]const u16) void {
    if (!std.mem.eql(u8, t.*, "keep")) {
        const grown = std.mem.concatWithSentinel(cAbiAlloc(), u8, &.{ t.*, "!" }, 0) catch @panic("out of memory");
        replace(u8, t, grown);
    }
    replace(u16, w, dupe(u16, std.unicode.utf8ToUtf16LeStringLiteral("W")));
    replace(u8, n, "");
}

fn deinit(_: *anyopaque) void {}

fn getHandle(_: *anyopaque) *anyopaque {
    return &box;
}

fn getAllocator(_: *anyopaque) std.mem.Allocator {
    return std.heap.c_allocator;
}

export fn test_strings_texts() callconv(.c) *anyopaque {
    return &box;
}

/// Counts the calls of the Zig handler it is the context of.
const NotesCtx = struct { calls: u32 = 0 };
var notes_ctx: NotesCtx = .{};

/// `t` becomes `h`; `w` becomes "N" unless it came in as "keep".
fn onFill(ctx: *NotesCtx, t: *[:0]const u8, w: *[:0]const u16, h: []const u8) void {
    ctx.calls += 1;
    std.debug.assert(t.len == 0);
    // An empty slot is never freed: leave it for an empty string.
    if (h.len != 0) t.* = dupe(u8, h);
    if (!std.mem.eql(u16, w.*, std.unicode.utf8ToUtf16LeStringLiteral("keep")))
        replace(u16, w, dupe(u16, std.unicode.utf8ToUtf16LeStringLiteral("N")));
}

/// C's callback struct over a Zig handler, for test.c to call.
export fn test_strings_notes() callconv(.c) Note.Notes {
    return Note.notes(&notes_ctx, .{ .on_fill = onFill });
}

export fn test_strings_notes_calls() callconv(.c) u32 {
    return notes_ctx.calls;
}
