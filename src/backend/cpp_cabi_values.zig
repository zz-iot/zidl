//! Conversions between C++ binding values and their C ABI counterparts, for
//! the concrete Impl classes (`--cpp-generate-impl`) that forward C++ calls
//! to the C ABI.
//!
//! Every conversion is an overload of three functions, emitted into an
//! unnamed namespace of `<stem>_impl.cpp`:
//!
//!   zidl_c_to(const Cpp &v, C &c)    a deep copy of `v`, allocated as the
//!                                    C ABI allocates (zidl_cdr_alloc), so a
//!                                    provider can free what it replaces
//!   zidl_c_from(const C &c, Cpp &v)  a deep copy of `c`
//!   zidl_c_free(C &c)                releases what `c` owns, as the C
//!                                    binding's own `_free` does
//!
//! Scalars, enums, strings, arrays, sequences and `@external` values are
//! fixed templates (`preamble_decls`/`preamble_defs`); structs, unions,
//! bitsets and exceptions get one overload each, emitted the first time an
//! operation needs them (`require`). Every overload is declared before any
//! is defined, so recursive types resolve.

const std = @import("std");
const ir = @import("../ir/root.zig");
const cdr_skip = @import("cdr_skip.zig");
const interface = @import("interface.zig");

pub const Error = error{ OutOfMemory, UnsupportedCAbiValue, WriteFailed };

pub const ValueConv = struct {
    alloc: std.mem.Allocator,
    decls: std.ArrayList(u8) = .empty,
    defs: std.ArrayList(u8) = .empty,
    /// C names of the types whose overloads are emitted (or in progress).
    done: std.StringHashMapUnmanaged(void) = .{},
    /// Whether any operation converts a value, so the preamble is needed.
    used: bool = false,
    /// `--cpp-impl-override` entries, naming the class that wraps a handle.
    impl_overrides: []const []const u8 = &.{},
    /// The entity interfaces a value holds: their Impl classes wrap handles
    /// (`_getOrCreate`), so the generator must define that for them.
    ifaces: std.ArrayListUnmanaged(*const ir.Interface) = .empty,

    pub fn deinit(self: *ValueConv) void {
        self.ifaces.deinit(self.alloc);
        self.decls.deinit(self.alloc);
        self.defs.deinit(self.alloc);
        var it = self.done.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.done.deinit(self.alloc);
    }

    /// Forget every overload, keeping the buffers' capacity.
    pub fn reset(self: *ValueConv) void {
        self.decls.clearRetainingCapacity();
        self.defs.clearRetainingCapacity();
        var it = self.done.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.done.clearRetainingCapacity();
        self.ifaces.clearRetainingCapacity();
        self.used = false;
    }

    /// The conversions, ready for the source: nothing when none is used.
    pub fn render(self: *const ValueConv, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        if (!self.used) return;
        try out.appendSlice(alloc,
            \\#include <array>
            \\#include <cstddef>
            \\#include <cstdint>
            \\#include <cstdlib>
            \\#include <cstring>
            \\#include <map>
            \\#include <new>
            \\#include <string>
            \\#include <type_traits>
            \\#include <utility>
            \\#include <vector>
            \\#include "zidl_cdr.h"
            \\#include "zidl_external.hpp"
            \\
        );
        // Each direction of a conversion is used only where an operation
        // needs it, so the others must not warn.
        try out.appendSlice(alloc,
            \\
            \\#ifndef ZIDL_C_UNUSED
            \\#if defined(__GNUC__) || defined(__clang__)
            \\#define ZIDL_C_UNUSED __attribute__((unused))
            \\#else
            \\#define ZIDL_C_UNUSED
            \\#endif
            \\#endif
            \\
        );
        try out.appendSlice(alloc, "\nnamespace {\n\n");
        try out.appendSlice(alloc, preamble_decls);
        try out.appendSlice(alloc, self.decls.items);
        try out.appendSlice(alloc, preamble_defs);
        try out.appendSlice(alloc, self.defs.items);
        try out.appendSlice(alloc, "} // namespace\n");
    }

    /// Make sure every overload a value of type `tr` needs exists.
    pub fn require(self: *ValueConv, tr: ir.TypeRef) Error!void {
        self.used = true;
        switch (tr) {
            .sequence => |seq| try self.require(seq.element.*),
            .map => |m| {
                try self.require(m.key.*);
                try self.require(m.value.*);
            },
            .named => |td| switch (td) {
                .typedef => |t| try self.require(t.type_ref),
                .struct_ => |s| try self.requireStruct(s, s.qualified_name),
                .union_ => |u| try self.requireUnion(u),
                .bitset => |b| try self.requireBitset(b),
                .interface => |iface| try self.requireInterface(iface),
                else => {},
            },
            else => {},
        }
    }

    /// An entity interface crosses as its C handle: the Impl's identity
    /// cache wraps one (`_getOrCreate`, null for NULL), and an object's own
    /// accessor gives it back. Handles are borrowed: freeing one is a no-op.
    fn requireInterface(self: *ValueConv, iface: *const ir.Interface) Error!void {
        const c = try cNameOf(self.alloc, iface.qualified_name);
        defer self.alloc.free(c);
        if (!try self.begin(c)) return;
        try self.ifaces.append(self.alloc, iface);
        const cpp = try std.fmt.allocPrint(self.alloc, "std::shared_ptr<::{s}>", .{iface.qualified_name});
        defer self.alloc.free(cpp);
        try self.declare(cpp, c);
        const impl = try self.implName(iface);
        defer self.alloc.free(impl);
        const w = &self.defs;
        const a = self.alloc;
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_to(const {s} &v, {s} &c) {{ c = v ? v->_zidl_handle_{s}() : nullptr; }}\n\n", .{ cpp, c, c });
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_from(const {s} &c, {s} &v) {{ v = {s}::_getOrCreate(c); }}\n\n", .{ c, cpp, impl });
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_free({s} &) {{}}\n\n", .{c});
    }

    /// The class wrapping `iface`'s handles: its `--cpp-impl-override`, or
    /// `{Interface}Impl`.
    fn implName(self: *ValueConv, iface: *const ir.Interface) ![]u8 {
        for (self.impl_overrides) |entry| {
            const eq = std.mem.indexOf(u8, entry, "=") orelse continue;
            if (std.mem.eql(u8, entry[0..eq], iface.qualified_name)) return self.alloc.dupe(u8, entry[eq + 1 ..]);
        }
        return std.fmt.allocPrint(self.alloc, "::{s}Impl", .{iface.qualified_name});
    }

    /// Start a type's overloads: false when they already exist.
    fn begin(self: *ValueConv, c_name: []const u8) !bool {
        if (self.done.contains(c_name)) return false;
        try self.done.put(self.alloc, try self.alloc.dupe(u8, c_name), {});
        return true;
    }

    fn declare(self: *ValueConv, cpp: []const u8, c: []const u8) !void {
        try self.decls.print(self.alloc,
            \\ZIDL_C_UNUSED inline void zidl_c_to(const {[cpp]s} &v, {[c]s} &c);
            \\ZIDL_C_UNUSED inline void zidl_c_from(const {[c]s} &c, {[cpp]s} &v);
            \\ZIDL_C_UNUSED inline void zidl_c_free({[c]s} &c);
            \\
        , .{ .cpp = cpp, .c = c });
    }

    fn requireStruct(self: *ValueConv, s: *const ir.Struct, qualified_name: []const u8) Error!void {
        const c = try cNameOf(self.alloc, qualified_name);
        defer self.alloc.free(c);
        if (!try self.begin(c)) return;
        const cpp = try std.fmt.allocPrint(self.alloc, "::{s}", .{qualified_name});
        defer self.alloc.free(cpp);
        try self.declare(cpp, c);
        if (s.base) |base| try self.require(.{ .named = base });
        for (s.members) |m| try self.require(m.type_ref);

        const base_cpp: ?[]u8 = if (s.base) |base| try std.fmt.allocPrint(self.alloc, "::{s}", .{ir.typeDeclQualifiedName(base)}) else null;
        defer if (base_cpp) |b| self.alloc.free(b);
        const has_present = for (s.members) |m| {
            if (hasPresentBit(m)) break true;
        } else false;

        const w = &self.defs;
        const a = self.alloc;
        // C++ -> C
        const empty = s.members.len == 0 and base_cpp == null;
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_to(const {s} &v, {s} &c) {{\n", .{ cpp, c });
        if (empty) try w.appendSlice(a, "    (void)v;\n    (void)c;\n");
        if (base_cpp) |b| try w.print(a, "    zidl_c_to(static_cast<const {s} &>(v), c._base);\n", .{b});
        if (has_present) try w.appendSlice(a, "    c._present = 0;\n");
        var bit: u32 = 0;
        for (s.members) |m| {
            if (m.annotations.is_external) {
                try w.print(a, "    zidl_c_ext_to(v.{s}, c.{s});\n", .{ m.name, m.name });
            } else if (hasPresentBit(m)) {
                // The bit first: a copy that runs out of memory part way is
                // still freed with the rest.
                try w.print(a, "    if (v.{[n]s}) {{ c._present |= 1ULL << {[b]d}u; zidl_c_to(*v.{[n]s}, c.{[n]s}); }}\n", .{ .n = m.name, .b = bit });
            } else {
                try w.print(a, "    zidl_c_to(v.{s}, c.{s});\n", .{ m.name, m.name });
            }
            if (hasPresentBit(m)) bit += 1;
        }
        try w.appendSlice(a, "}\n\n");
        // C -> C++
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_from(const {s} &c, {s} &v) {{\n", .{ c, cpp });
        if (empty) try w.appendSlice(a, "    (void)v;\n    (void)c;\n");
        if (base_cpp) |b| try w.print(a, "    zidl_c_from(c._base, static_cast<{s} &>(v));\n", .{b});
        bit = 0;
        for (s.members) |m| {
            if (m.annotations.is_external) {
                try w.print(a, "    zidl_c_ext_from(c.{s}, v.{s});\n", .{ m.name, m.name });
            } else if (hasPresentBit(m)) {
                try w.print(a,
                    \\    if (c._present & (1ULL << {[b]d}u)) {{
                    \\        zidl_c_value_t<decltype(*v.{[n]s})> _t{{}};
                    \\        zidl_c_from(c.{[n]s}, _t);
                    \\        v.{[n]s} = std::move(_t);
                    \\    }} else {{
                    \\        v.{[n]s}.reset();
                    \\    }}
                    \\
                , .{ .n = m.name, .b = bit });
            } else {
                try w.print(a, "    zidl_c_from(c.{s}, v.{s});\n", .{ m.name, m.name });
            }
            if (hasPresentBit(m)) bit += 1;
        }
        try w.appendSlice(a, "}\n\n");
        // free
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_free({s} &c) {{\n", .{c});
        if (base_cpp != null) try w.appendSlice(a, "    zidl_c_free(c._base);\n");
        bit = 0;
        for (s.members) |m| {
            if (m.annotations.is_external) {
                try w.print(a, "    zidl_c_ext_free(c.{s});\n", .{m.name});
            } else if (hasPresentBit(m)) {
                try w.print(a, "    if (c._present & (1ULL << {d}u)) zidl_c_free(c.{s});\n", .{ bit, m.name });
            } else {
                try w.print(a, "    zidl_c_free(c.{s});\n", .{m.name});
            }
            if (hasPresentBit(m)) bit += 1;
        }
        if (has_present) try w.appendSlice(a, "    c._present = 0;\n");
        if (empty) try w.appendSlice(a, "    (void)c;\n");
        try w.appendSlice(a, "}\n\n");
    }

    fn requireUnion(self: *ValueConv, u: *const ir.Union) Error!void {
        const c = try cNameOf(self.alloc, u.qualified_name);
        defer self.alloc.free(c);
        if (!try self.begin(c)) return;
        const cpp = try std.fmt.allocPrint(self.alloc, "::{s}", .{u.qualified_name});
        defer self.alloc.free(cpp);
        try self.declare(cpp, c);
        for (u.cases) |cas| try self.require(cas.type_ref);

        const promo = cdr_skip.unionSwitchPromotion(u.discriminant);
        const has_default = for (u.cases) |cas| {
            if (isDefaultCase(cas)) break true;
        } else false;
        const w = &self.defs;
        const a = self.alloc;

        // C++ -> C
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_to(const {s} &v, {s} &c) {{\n", .{ cpp, c });
        try w.appendSlice(a, "    c._d = static_cast<decltype(c._d)>(v._d());\n");
        try w.print(a, "    switch ({s}v._d()) {{\n", .{promo});
        for (u.cases) |cas| {
            try self.caseLabels(u, cas);
            if (cas.annotations.is_external) {
                try w.print(a, "        zidl_c_ext_to(v.{s}(), c._u.{s});\n", .{ cas.name, cas.name });
            } else {
                try w.print(a, "        zidl_c_to(v.{s}(), c._u.{s});\n", .{ cas.name, cas.name });
            }
            try w.appendSlice(a, "        break;\n");
        }
        if (!has_default) try w.appendSlice(a, "    default:\n        break;\n");
        try w.appendSlice(a, "    }\n}\n\n");

        // C -> C++
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_from(const {s} &c, {s} &v) {{\n", .{ c, cpp });
        try w.appendSlice(a, "    v._d(static_cast<decltype(v._d())>(c._d));\n");
        try w.print(a, "    switch ({s}v._d()) {{\n", .{promo});
        for (u.cases) |cas| {
            try self.caseLabels(u, cas);
            try w.print(a,
                \\    {{
                \\        zidl_c_value_t<decltype(v.{[n]s}())> _t{{}};
                \\        zidl_c_{[ext]s}from(c._u.{[n]s}, _t);
                \\        v.{[n]s}(std::move(_t));
                \\        break;
                \\    }}
                \\
            , .{ .n = cas.name, .ext = if (cas.annotations.is_external) "ext_" else "" });
        }
        if (!has_default) try w.appendSlice(a, "    default:\n        break;\n");
        try w.appendSlice(a, "    }\n}\n\n");

        // free: switch on the C++ spelling of the discriminator, so the
        // labels are the same as above.
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_free({s} &c) {{\n", .{c});
        try w.print(a, "    switch ({s}static_cast<decltype(std::declval<const {s} &>()._d())>(c._d)) {{\n", .{ promo, cpp });
        for (u.cases) |cas| {
            try self.caseLabels(u, cas);
            try w.print(a, "        zidl_c_{s}free(c._u.{s});\n        break;\n", .{ if (cas.annotations.is_external) "ext_" else "", cas.name });
        }
        if (!has_default) try w.appendSlice(a, "    default:\n        break;\n");
        try w.appendSlice(a, "    }\n}\n\n");
    }

    fn caseLabels(self: *ValueConv, u: *const ir.Union, cas: ir.UnionCase) !void {
        const w = &self.defs;
        const a = self.alloc;
        if (cas.labels.len == 0) return w.appendSlice(a, "    default:\n");
        for (cas.labels) |lbl| switch (lbl) {
            .default => try w.appendSlice(a, "    default:\n"),
            .integer => |v| try w.print(a, "    case {f}:\n", .{interface.cIntegerLiteral(v)}),
            .boolean => |b| try w.print(a, "    case {s}:\n", .{if (b) "true" else "false"}),
            .enumerator => |name| switch (ir.resolveAlias(u.discriminant)) {
                .named => |td| switch (td) {
                    .enum_ => |e| try w.print(a, "    case ::{s}::{s}:\n", .{ e.qualified_name, name }),
                    else => try w.print(a, "    case {s}:\n", .{name}),
                },
                else => try w.print(a, "    case {s}:\n", .{name}),
            },
        };
    }

    fn requireBitset(self: *ValueConv, b: *const ir.Bitset) Error!void {
        const c = try cNameOf(self.alloc, b.qualified_name);
        defer self.alloc.free(c);
        if (!try self.begin(c)) return;
        const cpp = try std.fmt.allocPrint(self.alloc, "::{s}", .{b.qualified_name});
        defer self.alloc.free(cpp);
        try self.declare(cpp, c);
        const w = &self.defs;
        const a = self.alloc;
        // Bit-fields bind to no reference, so each is assigned in turn.
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_to(const {s} &v, {s} &c) {{\n", .{ cpp, c });
        try self.bitsetFields(b, "c", "v");
        try w.appendSlice(a, "    (void)v;\n    (void)c;\n}\n\n");
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_from(const {s} &c, {s} &v) {{\n", .{ c, cpp });
        try self.bitsetFields(b, "v", "c");
        try w.appendSlice(a, "    (void)v;\n    (void)c;\n}\n\n");
        try w.print(a, "ZIDL_C_UNUSED inline void zidl_c_free({s} &) {{}}\n\n", .{c});
    }

    /// Every named field, a base bitset's first: the C and C++ types both
    /// hold them all (`Bitset.slots`).
    fn bitsetFields(self: *ValueConv, b: *const ir.Bitset, dst: []const u8, src: []const u8) !void {
        const slots = try b.slots(self.alloc);
        defer self.alloc.free(slots);
        for (slots) |slot| if (slot.name) |n| {
            try self.defs.print(self.alloc, "    {s}.{s} = {s}.{s};\n", .{ dst, n, src, n });
        };
    }
};

/// Why a value of type `tr` cannot cross the C ABI from C++, or null when
/// it can. Interfaces are handled by the caller where they may appear (a
/// parameter or result of its own, or a sequence of them).
pub fn unsupportedReason(tr: ir.TypeRef) ?[]const u8 {
    var path: [64]usize = undefined;
    return unsupportedPath(tr, &path, 0);
}

fn unsupportedPath(tr: ir.TypeRef, path: *[64]usize, depth: usize) ?[]const u8 {
    switch (tr) {
        .base => |b| return switch (b) {
            .any, .object, .value_base => "`any`, `Object` or `ValueBase` values",
            else => null,
        },
        .fixed_pt, .string, .wstring => return null,
        .map => |m| return unsupportedPath(m.key.*, path, depth) orelse unsupportedPath(m.value.*, path, depth),
        .sequence => |seq| return unsupportedPath(seq.element.*, path, depth),
        .named => |td| {
            const address = switch (td) {
                inline else => |p| @intFromPtr(p),
            };
            for (path[0..depth]) |seen| if (seen == address) return null;
            if (depth == path.len) return "values nested this deeply";
            path[depth] = address;
            const next = depth + 1;
            switch (td) {
                .typedef => |t| return unsupportedPath(t.type_ref, path, next),
                .enum_, .bitmask, .bitset => return null,
                .native => return "native types",
                // The analyzer refuses an exception as a type.
                // An entity in a module has a handle accessor; a listener
                // or a top-level interface has none.
                .interface => |iface| return if (!interface.isCallbackInterface(iface) and std.mem.indexOfScalar(u8, iface.qualified_name, ':') != null)
                    null
                else
                    "listeners or top-level interfaces inside a value",
                .exception => return "interfaces inside a value",
                .struct_ => |s| return membersUnsupported(s, path, next),
                .union_ => |u| {
                    if (unsupportedPath(u.discriminant, path, next)) |r| return r;
                    for (u.cases) |cas| if (unsupportedPath(cas.type_ref, path, next)) |r| return r;
                    return null;
                },
            }
        },
    }
}

fn membersUnsupported(s: *const ir.Struct, path: *[64]usize, depth: usize) ?[]const u8 {
    if (s.base) |base| if (unsupportedPath(.{ .named = base }, path, depth)) |r| return r;
    for (s.members) |m| if (unsupportedPath(m.type_ref, path, depth)) |r| return r;
    return null;
}

fn isDefaultCase(cas: ir.UnionCase) bool {
    if (cas.labels.len == 0) return true;
    for (cas.labels) |l| if (l == .default) return true;
    return false;
}

/// Whether a struct member has a bit in the C struct's `_present` word: an
/// optional member, unless it is external (absent when NULL). Matches the C
/// backend's own rule.
fn hasPresentBit(m: ir.StructMember) bool {
    return m.annotations.is_optional and !m.annotations.is_external;
}

fn cNameOf(alloc: std.mem.Allocator, qname: []const u8) ![]u8 {
    return interface.prefixedCNameFromQualified(alloc, qname, "");
}

/// Declarations of the fixed conversions, before the per-type ones.
const preamble_decls =
    \\[[noreturn]] ZIDL_C_UNUSED inline void zidl_c_oom();
    \\template <class T> T *zidl_c_alloc(std::size_t n);
    \\template <class T> using zidl_c_value_t = typename std::remove_cv<typename std::remove_reference<T>::type>::type;
    \\
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value>::type zidl_c_to(const T &v, T &c);
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value>::type zidl_c_from(const T &c, T &v);
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value || std::is_enum<T>::value>::type zidl_c_free(T &c);
    \\template <class A, class C> typename std::enable_if<std::is_enum<A>::value && std::is_enum<C>::value>::type zidl_c_to(const A &v, C &c);
    \\template <class C, class A> typename std::enable_if<std::is_enum<A>::value && std::is_enum<C>::value>::type zidl_c_from(const C &c, A &v);
    \\ZIDL_C_UNUSED inline void zidl_c_to(const wchar_t &v, uint16_t &c);
    \\ZIDL_C_UNUSED inline void zidl_c_from(const uint16_t &c, wchar_t &v);
    \\ZIDL_C_UNUSED inline void zidl_c_to(const ZidlFloat128 &v, ZidlFloat128 &c);
    \\ZIDL_C_UNUSED inline void zidl_c_from(const ZidlFloat128 &c, ZidlFloat128 &v);
    \\ZIDL_C_UNUSED inline void zidl_c_free(ZidlFloat128 &c);
    \\
    \\template <class Tr, class Al> void zidl_c_to(const std::basic_string<char, Tr, Al> &v, char *&c);
    \\template <class P> using zidl_c_if_str_t = typename std::enable_if<std::is_same<P, char *>::value || std::is_same<P, const char *>::value>::type;
    \\template <class P> using zidl_c_if_wstr_t = typename std::enable_if<std::is_same<P, uint16_t *>::value || std::is_same<P, const uint16_t *>::value>::type;
    \\template <class P, class Tr, class Al> zidl_c_if_str_t<P> zidl_c_from(const P &c, std::basic_string<char, Tr, Al> &v);
    \\ZIDL_C_UNUSED inline void zidl_c_free(char *&c);
    \\template <class Tr, class Al, std::size_t N> void zidl_c_to(const std::basic_string<char, Tr, Al> &v, char (&c)[N]);
    \\template <class Tr, class Al, std::size_t N> void zidl_c_from(const char (&c)[N], std::basic_string<char, Tr, Al> &v);
    \\template <class Tr, class Al> void zidl_c_to(const std::basic_string<wchar_t, Tr, Al> &v, uint16_t *&c);
    \\template <class P, class Tr, class Al> zidl_c_if_wstr_t<P> zidl_c_from(const P &c, std::basic_string<wchar_t, Tr, Al> &v);
    \\ZIDL_C_UNUSED inline void zidl_c_free(uint16_t *&c);
    \\template <class Tr, class Al, std::size_t N> void zidl_c_to(const std::basic_string<wchar_t, Tr, Al> &v, uint16_t (&c)[N]);
    \\template <class Tr, class Al, std::size_t N> void zidl_c_from(const uint16_t (&c)[N], std::basic_string<wchar_t, Tr, Al> &v);
    \\
    \\template <class A, class C, std::size_t N> void zidl_c_to(const A (&v)[N], C (&c)[N]);
    \\template <class A, class C, std::size_t N> void zidl_c_to(const std::array<A, N> &v, C (&c)[N]);
    \\template <class C, class A, std::size_t N> void zidl_c_from(const C (&c)[N], A (&v)[N]);
    \\template <class C, class A, std::size_t N> void zidl_c_from(const C (&c)[N], std::array<A, N> &v);
    \\template <class C, std::size_t N> void zidl_c_free(C (&c)[N]);
    \\
    \\template <class E, class Al, class S> auto zidl_c_to(const std::vector<E, Al> &v, S &c) -> decltype((void)c._buffer, (void)c._release);
    \\template <class S, class E, class Al> auto zidl_c_from(const S &c, std::vector<E, Al> &v) -> decltype((void)c._buffer, (void)c._release);
    \\template <class S> auto zidl_c_free(S &c) -> decltype((void)c._buffer, (void)c._release);
    \\template <class K, class V, class Cmp, class Al, class S> auto zidl_c_to(const std::map<K, V, Cmp, Al> &v, S &c) -> decltype((void)c._buffer->key, (void)c._release);
    \\template <class S, class K, class V, class Cmp, class Al> auto zidl_c_from(const S &c, std::map<K, V, Cmp, Al> &v) -> decltype((void)c._buffer->key, (void)c._release);
    \\template <class E> auto zidl_c_free(E &e) -> decltype((void)e.key, (void)e.value);
    \\
    \\template <class T, class C> void zidl_c_ext_to(const ::zidl::external<T> &v, C *&c);
    \\template <class C, class T> void zidl_c_ext_from(C *const &c, ::zidl::external<T> &v);
    \\template <class C> void zidl_c_ext_free(C *&c);
    \\
    \\
;

/// Definitions of the fixed conversions, after every declaration.
const preamble_defs =
    \\
    \\// Out of memory while building a C value: what a C++ allocation does.
    \\[[noreturn]] ZIDL_C_UNUSED inline void zidl_c_oom() {
    \\#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)
    \\    throw std::bad_alloc();
    \\#else
    \\    std::abort();
    \\#endif
    \\}
    \\
    \\// `n` zeroed `T`s from the C ABI allocator, which the C side frees.
    \\template <class T> T *zidl_c_alloc(std::size_t n) {
    \\    if (n > SIZE_MAX / sizeof(T)) zidl_c_oom();
    \\    void *p = zidl_cdr_alloc(n * sizeof(T));
    \\    if (!p) zidl_c_oom();
    \\    std::memset(p, 0, n * sizeof(T));
    \\    return static_cast<T *>(p);
    \\}
    \\
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value>::type zidl_c_to(const T &v, T &c) { c = v; }
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value>::type zidl_c_from(const T &c, T &v) { v = c; }
    \\template <class T> typename std::enable_if<std::is_arithmetic<T>::value || std::is_enum<T>::value>::type zidl_c_free(T &) {}
    \\template <class A, class C> typename std::enable_if<std::is_enum<A>::value && std::is_enum<C>::value>::type zidl_c_to(const A &v, C &c) { c = static_cast<C>(v); }
    \\template <class C, class A> typename std::enable_if<std::is_enum<A>::value && std::is_enum<C>::value>::type zidl_c_from(const C &c, A &v) { v = static_cast<A>(c); }
    \\// A wide character is one UTF-16 unit, as the C++ codec writes it.
    \\ZIDL_C_UNUSED inline void zidl_c_to(const wchar_t &v, uint16_t &c) { c = static_cast<uint16_t>(v); }
    \\ZIDL_C_UNUSED inline void zidl_c_from(const uint16_t &c, wchar_t &v) { v = static_cast<wchar_t>(c); }
    \\ZIDL_C_UNUSED inline void zidl_c_to(const ZidlFloat128 &v, ZidlFloat128 &c) { c = v; }
    \\ZIDL_C_UNUSED inline void zidl_c_from(const ZidlFloat128 &c, ZidlFloat128 &v) { v = c; }
    \\ZIDL_C_UNUSED inline void zidl_c_free(ZidlFloat128 &) {}
    \\
    \\// A C string ends at its first NUL, which zidl_cdr_free_str relies on to
    \\// size the allocation, so the copy stops there too.
    \\template <class Tr, class Al> void zidl_c_to(const std::basic_string<char, Tr, Al> &v, char *&c) {
    \\    std::size_t n = v.find('\0');
    \\    if (n == std::basic_string<char, Tr, Al>::npos) n = v.size();
    \\    c = zidl_c_alloc<char>(n + 1);
    \\    std::memcpy(c, v.data(), n);
    \\}
    \\// A pointer only: a bounded string's inline array would otherwise decay
    \\// to one and match too.
    \\template <class P, class Tr, class Al> zidl_c_if_str_t<P> zidl_c_from(const P &c, std::basic_string<char, Tr, Al> &v) {
    \\    if (c) v.assign(c); else v.clear();
    \\}
    \\ZIDL_C_UNUSED inline void zidl_c_free(char *&c) {
    \\    zidl_cdr_free_str(c);
    \\    c = nullptr;
    \\}
    \\// A bounded string held inline: what exceeds the bound is dropped, as the
    \\// C ABI drops it.
    \\template <class Tr, class Al, std::size_t N> void zidl_c_to(const std::basic_string<char, Tr, Al> &v, char (&c)[N]) {
    \\    std::size_t n = v.size() < N - 1 ? v.size() : N - 1;
    \\    std::memset(c, 0, N);
    \\    std::memcpy(c, v.data(), n);
    \\}
    \\template <class Tr, class Al, std::size_t N> void zidl_c_from(const char (&c)[N], std::basic_string<char, Tr, Al> &v) {
    \\    std::size_t n = 0;
    \\    while (n < N && c[n]) ++n;
    \\    v.assign(c, n);
    \\}
    \\
    \\// Wide strings hold UTF-16 units, one per wchar_t, as the C++ codec does.
    \\// Where wchar_t is wider, a unit past 0xFFFF becomes a surrogate pair (or
    \\// U+FFFD when it is no code point at all), so the C value is valid
    \\// UTF-16. Writes at most `cap` units to `out` (none when null) and returns
    \\// how many it wrote, never splitting a pair.
    \\template <class Tr, class Al> std::size_t zidl_c_utf16(const std::basic_string<wchar_t, Tr, Al> &v, uint16_t *out, std::size_t cap) {
    \\    std::size_t n = 0;
    \\    for (wchar_t ch : v) {
    \\        uint32_t u = static_cast<uint32_t>(ch);
    \\        if (u == 0) break;
    \\        if (u > 0x10FFFFu) u = 0xFFFDu;
    \\        if (u > 0xFFFFu) {
    \\            if (n + 2 > cap) break;
    \\            if (out) {
    \\                out[n] = static_cast<uint16_t>(0xD800u + ((u - 0x10000u) >> 10));
    \\                out[n + 1] = static_cast<uint16_t>(0xDC00u + ((u - 0x10000u) & 0x3FFu));
    \\            }
    \\            n += 2;
    \\        } else {
    \\            if (n + 1 > cap) break;
    \\            if (out) out[n] = static_cast<uint16_t>(u);
    \\            n += 1;
    \\        }
    \\    }
    \\    return n;
    \\}
    \\template <class Tr, class Al> void zidl_c_to(const std::basic_string<wchar_t, Tr, Al> &v, uint16_t *&c) {
    \\    std::size_t n = zidl_c_utf16(v, nullptr, SIZE_MAX);
    \\    c = zidl_c_alloc<uint16_t>(n + 1);
    \\    zidl_c_utf16(v, c, n);
    \\}
    \\template <class P, class Tr, class Al> zidl_c_if_wstr_t<P> zidl_c_from(const P &c, std::basic_string<wchar_t, Tr, Al> &v) {
    \\    v.clear();
    \\    if (c) for (const uint16_t *p = c; *p; ++p) v.push_back(static_cast<wchar_t>(*p));
    \\}
    \\ZIDL_C_UNUSED inline void zidl_c_free(uint16_t *&c) {
    \\    zidl_cdr_free_wstr(c);
    \\    c = nullptr;
    \\}
    \\template <class Tr, class Al, std::size_t N> void zidl_c_to(const std::basic_string<wchar_t, Tr, Al> &v, uint16_t (&c)[N]) {
    \\    std::memset(c, 0, sizeof c);
    \\    zidl_c_utf16(v, c, N - 1);
    \\}
    \\template <class Tr, class Al, std::size_t N> void zidl_c_from(const uint16_t (&c)[N], std::basic_string<wchar_t, Tr, Al> &v) {
    \\    v.clear();
    \\    for (std::size_t i = 0; i < N && c[i]; ++i) v.push_back(static_cast<wchar_t>(c[i]));
    \\}
    \\
    \\template <class A, class C, std::size_t N> void zidl_c_to(const A (&v)[N], C (&c)[N]) {
    \\    for (std::size_t i = 0; i < N; ++i) zidl_c_to(v[i], c[i]);
    \\}
    \\template <class A, class C, std::size_t N> void zidl_c_to(const std::array<A, N> &v, C (&c)[N]) {
    \\    for (std::size_t i = 0; i < N; ++i) zidl_c_to(v[i], c[i]);
    \\}
    \\template <class C, class A, std::size_t N> void zidl_c_from(const C (&c)[N], A (&v)[N]) {
    \\    for (std::size_t i = 0; i < N; ++i) zidl_c_from(c[i], v[i]);
    \\}
    \\template <class C, class A, std::size_t N> void zidl_c_from(const C (&c)[N], std::array<A, N> &v) {
    \\    for (std::size_t i = 0; i < N; ++i) zidl_c_from(c[i], v[i]);
    \\}
    \\template <class C, std::size_t N> void zidl_c_free(C (&c)[N]) {
    \\    for (std::size_t i = 0; i < N; ++i) zidl_c_free(c[i]);
    \\}
    \\
    \\// A C sequence (any struct with `_buffer` and `_release`). Its buffer is
    \\// zeroed before the elements are copied in, so it can be freed whole if a
    \\// copy runs out of memory.
    \\template <class E, class Al, class S> auto zidl_c_to(const std::vector<E, Al> &v, S &c) -> decltype((void)c._buffer, (void)c._release) {
    \\    typedef typename std::remove_pointer<decltype(c._buffer)>::type CE;
    \\    c._buffer = nullptr;
    \\    c._length = c._maximum = 0;
    \\    c._release = false;
    \\    if (v.empty()) return;
    \\    if (v.size() > UINT32_MAX) zidl_c_oom();
    \\    c._buffer = zidl_c_alloc<CE>(v.size());
    \\    c._maximum = c._length = static_cast<uint32_t>(v.size());
    \\    c._release = true;
    \\    for (std::size_t i = 0; i < v.size(); ++i) zidl_c_to(static_cast<const E &>(v[i]), c._buffer[i]);
    \\}
    \\template <class S, class E, class Al> auto zidl_c_from(const S &c, std::vector<E, Al> &v) -> decltype((void)c._buffer, (void)c._release) {
    \\    v.clear();
    \\    if (!c._buffer) return;
    \\    v.reserve(c._length);
    \\    for (uint32_t i = 0; i < c._length; ++i) {
    \\        E e{};
    \\        zidl_c_from(c._buffer[i], e);
    \\        v.push_back(std::move(e));
    \\    }
    \\}
    \\template <class S> auto zidl_c_free(S &c) -> decltype((void)c._buffer, (void)c._release) {
    \\    if (c._release && c._buffer) {
    \\        for (uint32_t i = 0; i < c._length; ++i) zidl_c_free(c._buffer[i]);
    \\        zidl_cdr_free(c._buffer, static_cast<std::size_t>(c._maximum) * sizeof *c._buffer);
    \\    }
    \\    c._buffer = nullptr;
    \\    c._length = c._maximum = 0;
    \\    c._release = false;
    \\}
    \\
    \\// A C map: a sequence of key/value entries. A key C repeats keeps its
    \\// first value.
    \\template <class K, class V, class Cmp, class Al, class S> auto zidl_c_to(const std::map<K, V, Cmp, Al> &v, S &c) -> decltype((void)c._buffer->key, (void)c._release) {
    \\    typedef typename std::remove_pointer<decltype(c._buffer)>::type CE;
    \\    c._buffer = nullptr;
    \\    c._length = c._maximum = 0;
    \\    c._release = false;
    \\    if (v.empty()) return;
    \\    if (v.size() > UINT32_MAX) zidl_c_oom();
    \\    c._buffer = zidl_c_alloc<CE>(v.size());
    \\    c._maximum = c._length = static_cast<uint32_t>(v.size());
    \\    c._release = true;
    \\    std::size_t i = 0;
    \\    for (const auto &kv : v) {
    \\        zidl_c_to(kv.first, c._buffer[i].key);
    \\        zidl_c_to(kv.second, c._buffer[i].value);
    \\        ++i;
    \\    }
    \\}
    \\template <class S, class K, class V, class Cmp, class Al> auto zidl_c_from(const S &c, std::map<K, V, Cmp, Al> &v) -> decltype((void)c._buffer->key, (void)c._release) {
    \\    v.clear();
    \\    if (!c._buffer) return;
    \\    for (uint32_t i = 0; i < c._length; ++i) {
    \\        K k{};
    \\        zidl_c_from(c._buffer[i].key, k);
    \\        V e{};
    \\        zidl_c_from(c._buffer[i].value, e);
    \\        v.emplace(std::move(k), std::move(e));
    \\    }
    \\}
    \\template <class E> auto zidl_c_free(E &e) -> decltype((void)e.key, (void)e.value) {
    \\    zidl_c_free(e.key);
    \\    zidl_c_free(e.value);
    \\}
    \\
    \\// An @external value: a C pointer, NULL when absent.
    \\template <class T, class C> void zidl_c_ext_to(const ::zidl::external<T> &v, C *&c) {
    \\    c = nullptr;
    \\    if (!v) return;
    \\    c = zidl_c_alloc<C>(1);
    \\    zidl_c_to(*v, *c);
    \\}
    \\template <class C, class T> void zidl_c_ext_from(C *const &c, ::zidl::external<T> &v) {
    \\    if (!c) {
    \\        v = nullptr;
    \\        return;
    \\    }
    \\    T t{};
    \\    zidl_c_from(*c, t);
    \\    v = ::zidl::external<T>(std::move(t));
    \\}
    \\template <class C> void zidl_c_ext_free(C *&c) {
    \\    if (!c) return;
    \\    zidl_c_free(*c);
    \\    zidl_cdr_free(c, sizeof *c);
    \\    c = nullptr;
    \\}
    \\
    \\// Frees a C value when it goes out of scope, whichever way.
    \\template <class C> struct zidl_c_guard {
    \\    C &c;
    \\    explicit zidl_c_guard(C &c_) : c(c_) {}
    \\    ~zidl_c_guard() { zidl_c_free(c); }
    \\    zidl_c_guard(const zidl_c_guard &) = delete;
    \\    zidl_c_guard &operator=(const zidl_c_guard &) = delete;
    \\};
    \\
    \\
;
