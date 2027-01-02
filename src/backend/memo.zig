//! Remembers the backends' pure predicates over IR declarations for one
//! generation (`Backend.generate`). A predicate over a struct asks the same
//! of each member's type, so a type reached along many paths, as in a DAG
//! of nested structs, would otherwise be judged once per path: exponential
//! in nesting depth. Outside a generation, as in a unit test calling a
//! predicate directly, nothing is remembered.

const std = @import("std");

pub const Cache = struct {
    map: std.AutoHashMapUnmanaged(Key, bool) = .empty,
    sizes: std.AutoHashMapUnmanaged(SizeKey, usize) = .empty,

    const Key = struct { decide: usize, decl: usize };
    const SizeKey = struct { decide: usize, decl: usize, tag: u8 };
};

const alloc = std.heap.smp_allocator;

threadlocal var active: ?*Cache = null;

/// Makes `cache` the one predicates use until `end`; returns the one it
/// replaces.
pub fn begin(cache: *Cache) ?*Cache {
    const previous = active;
    active = cache;
    return previous;
}

pub fn end(cache: *Cache, previous: ?*Cache) void {
    active = previous;
    cache.map.deinit(alloc);
    cache.sizes.deinit(alloc);
}

/// `decide(decl)`, remembered for the generation. `decide` must depend on
/// nothing but `decl`.
pub fn of(comptime decide: anytype, decl: anytype) bool {
    const cache = active orelse return decide(decl);
    const key: Cache.Key = .{ .decide = @intFromPtr(&decide), .decl = @intFromPtr(decl) };
    if (cache.map.get(key)) |known| return known;
    const result = decide(decl);
    cache.map.put(alloc, key, result) catch {};
    return result;
}

/// A size `decide` computed for `decl` and `tag` earlier in the
/// generation, if `rememberSize` kept one.
pub fn lookupSize(comptime decide: anytype, decl: anytype, tag: u8) ?usize {
    const cache = active orelse return null;
    return cache.sizes.get(.{ .decide = @intFromPtr(&decide), .decl = @intFromPtr(decl), .tag = tag });
}

/// Keeps a size for `lookupSize`. The caller keeps only what depends on
/// nothing but `decl` and `tag`.
pub fn rememberSize(comptime decide: anytype, decl: anytype, tag: u8, size: usize) void {
    const cache = active orelse return;
    cache.sizes.put(alloc, .{ .decide = @intFromPtr(&decide), .decl = @intFromPtr(decl), .tag = tag }, size) catch {};
}

test "a predicate is judged once per declaration during a generation" {
    const Decl = struct { id: u8 };
    const Count = struct {
        var calls: usize = 0;
        fn even(d: *const Decl) bool {
            calls += 1;
            return d.id % 2 == 0;
        }
    };
    const a: Decl = .{ .id = 2 };
    const b: Decl = .{ .id = 3 };
    Count.calls = 0;
    try std.testing.expect(of(Count.even, &a));
    try std.testing.expect(of(Count.even, &a));
    try std.testing.expectEqual(@as(usize, 2), Count.calls);

    var cache: Cache = .{};
    const previous = begin(&cache);
    Count.calls = 0;
    try std.testing.expect(of(Count.even, &a));
    try std.testing.expect(of(Count.even, &a));
    try std.testing.expect(!of(Count.even, &b));
    try std.testing.expectEqual(@as(usize, 2), Count.calls);
    end(&cache, previous);

    Count.calls = 0;
    _ = of(Count.even, &a);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
}
