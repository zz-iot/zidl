//! Backend interface and language mapping backends for zidl.
//!
//! Public API:
//!   - `interface`   — `Backend` vtable type, `Options`, `cNameFromQualified`
//!   - `c`           — C language mapping backend
//!   - `CBackend`    — re-export of `c.CBackend` for convenience
//!   - `findByLanguageId` — resolve `-b <lang>` to a backend factory

const std = @import("std");

pub const interface = @import("interface.zig");
pub const cdr_skip = @import("cdr_skip.zig");
pub const canonical_key = @import("canonical_key.zig");
pub const memo = @import("memo.zig");
pub const c = @import("c.zig");
pub const cpp = @import("cpp.zig");
pub const java = @import("java.zig");
pub const python = @import("python.zig");
pub const rust = @import("rust.zig");
pub const zig = @import("zig.zig");
pub const typesupport_library = @import("typesupport_library.zig");
pub const zig_typeobject_proto = @import("zig_typeobject_proto.zig");
pub const lifecycle_audit = @import("lifecycle_audit.zig");

pub const Backend = interface.Backend;
pub const EmittedFiles = interface.EmittedFiles;
pub const Options = interface.Options;
pub const Profile = interface.Profile;
pub const validateXrce = interface.validateXrce;
pub const CBackend = c.CBackend;
pub const CppBackend = cpp.CppBackend;
pub const JavaBackend = java.JavaBackend;
pub const PythonBackend = python.PythonBackend;
pub const RustBackend = rust.RustBackend;
pub const ZigBackend = zig.ZigBackend;

/// Create a `Backend` by language identifier (e.g. `"c"`, `"cpp"`, `"java"`, `"python"`, `"rust"`, `"zig"`).
///
/// Returns `null` for unknown language IDs.
/// The caller is responsible for calling `backend.deinit()` when done.
pub fn findByLanguageId(
    alloc: std.mem.Allocator,
    language_id: []const u8,
) !?Backend {
    if (std.mem.eql(u8, language_id, "c")) {
        const be = try CBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "cpp")) {
        const be = try CppBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "java")) {
        const be = try JavaBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "python")) {
        const be = try PythonBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "rust")) {
        const be = try RustBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "zig")) {
        const be = try ZigBackend.create(alloc);
        return be.backend();
    }
    return null;
}

test {
    std.testing.refAllDecls(@This());
}

test "Rust, whose @external members are never empty, refuses a type whose default value would hold itself" {
    const alloc = std.testing.allocator;
    const ir = @import("../ir/root.zig");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var p = @import("../parser.zig").Parser.init("struct Loop { long v; @external Loop next; };", arena.allocator());
    const spec = try p.parseSpecification();
    var az = try @import("../semantic/root.zig").Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    for ([_][]const u8{"rust"}, [_][]const u8{"Rust"}) |id, language| {
        const be = (try findByLanguageId(alloc, id)).?;
        defer be.deinit();
        var buf: [256]u8 = undefined;
        var diag: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(error.UnsupportedExternalMember, be.generate(&ir_spec, .{ .input_stem = "loop", .diagnostic = &diag }));
        const want = try std.fmt.allocPrint(alloc, "{s}: Loop.next: an @external member is never empty here, so this type's default value would hold itself; make the member @optional, or not the union's first case.", .{language});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, diag.buffered());
    }
}

test "the C ABI bindings of C++, Rust and Python pass @external members" {
    const alloc = std.testing.allocator;
    const ir = @import("../ir/root.zig");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var p = @import("../parser.zig").Parser.init("struct Leaf { long v; }; union Pick switch (long) { case 1: @external Leaf big; };", arena.allocator());
    const spec = try p.parseSpecification();
    var az = try @import("../semantic/root.zig").Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    for ([_][]const u8{ "cpp", "rust", "python" }) |id| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const out_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer alloc.free(out_dir);
        const be = (try findByLanguageId(alloc, id)).?;
        defer be.deinit();
        try be.generate(&ir_spec, .{ .input_stem = "pick", .output_dir = out_dir, .generate_interfaces = true });
    }
}

test "C rejects an @external array of a struct or union defined after it" {
    const alloc = std.testing.allocator;
    const ir = @import("../ir/root.zig");
    const sources = [_][]const u8{
        "struct L; struct H { @external L arr[2]; }; struct L { long v; };",
        "union U; struct W { @external U arr[2]; }; union U switch (long) { case 1: W w; };",
        "struct L; typedef L Alias; union H switch (long) { case 1: @external Alias arr[2]; }; struct L { long v; };",
    };
    const owners = [_][]const u8{ "H.arr", "W.arr", "H.arr" };
    for (sources, owners) |source, owner| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var p = @import("../parser.zig").Parser.init(source, arena.allocator());
        const spec = try p.parseSpecification();
        var az = try @import("../semantic/root.zig").Analyzer.init(alloc);
        defer az.deinit();
        try az.analyze(&spec);
        var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
        defer ir_spec.deinit();
        const be = (try findByLanguageId(alloc, "c")).?;
        defer be.deinit();
        var buf: [256]u8 = undefined;
        var diag: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(error.UnsupportedExternalMember, be.generate(&ir_spec, .{ .input_stem = "late", .diagnostic = &diag }));
        const want = try std.fmt.allocPrint(alloc, "C: {s}: an @external array of a struct or union defined after it is not supported yet.", .{owner});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, diag.buffered());
    }
}

test "C and C++ views and builders reject @external members" {
    const alloc = std.testing.allocator;
    const ir = @import("../ir/root.zig");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var p = @import("../parser.zig").Parser.init("struct Leaf { long v; }; struct Holder { @external Leaf l; };", arena.allocator());
    const spec = try p.parseSpecification();
    var az = try @import("../semantic/root.zig").Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    for ([_][]const u8{ "c", "cpp" }, [_][]const u8{ "C", "C++" }) |id, language| {
        const be = (try findByLanguageId(alloc, id)).?;
        defer be.deinit();
        var buf: [256]u8 = undefined;
        var diag: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(error.UnsupportedExternalMember, be.generate(&ir_spec, .{ .input_stem = "views", .generate_views = true, .diagnostic = &diag }));
        const want = try std.fmt.allocPrint(alloc, "{s}: Holder.l: views and builders (--generate-views) do not support @external members yet.", .{language});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, diag.buffered());
    }
}

test "every backend generates types that share nested types along many paths in time linear in depth" {
    // Level i holds level i-1 twice, directly or through a typedef,
    // sequence, array or union, so a walk judging each path anew visits
    // 2^depth types: this would not finish.
    const alloc = std.testing.allocator;
    const ir = @import("../ir/root.zig");
    const depth = 40;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc, "struct N0 { @key long id; string s; };\n");
    for (1..depth + 1) |i| {
        const p = i - 1;
        const line = switch (i % 3) {
            0 => try std.fmt.allocPrint(alloc, "union N{d} switch (long) {{ case 1: N{d} a; case 2: N{d} b; }};\n", .{ i, p, p }),
            1 => try std.fmt.allocPrint(alloc, "typedef N{d} A{d}; typedef sequence<N{d}, 4> S{d}; struct N{d} {{ @key A{d} a; S{d} b; N{d} c[2]; }};\n", .{ p, p, p, p, i, p, p, p }),
            else => try std.fmt.allocPrint(alloc, "struct N{d} {{ N{d} a; N{d} b; }};\n", .{ i, p, p }),
        };
        defer alloc.free(line);
        try source.appendSlice(alloc, line);
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var p = @import("../parser.zig").Parser.init(source.items, arena.allocator());
    const spec = try p.parseSpecification();
    var az = try @import("../semantic/root.zig").Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    for ([_][]const u8{ "c", "cpp", "java", "python", "rust", "zig" }) |id| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const out_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer alloc.free(out_dir);
        const be = (try findByLanguageId(alloc, id)).?;
        defer be.deinit();
        try be.generate(&ir_spec, .{ .input_stem = "deep", .output_dir = out_dir, .generate_views = true });
    }
}
