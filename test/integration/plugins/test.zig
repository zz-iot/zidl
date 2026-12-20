//! End-to-end integration test runner for `zidl --plugin` subprocess execution.
//! Invoked by `zig build test-plugins`:
//!   zidl-plugin-test <zidl-exe> <zidl-gen-demo-exe> <sample.idl>

const std = @import("std");
const Io = std.Io;

fn runZidl(alloc: std.mem.Allocator, io: Io, zidl_exe: []const u8, args: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, zidl_exe);
    try argv.appendSlice(alloc, args);
    return std.process.run(alloc, io, .{ .argv = argv.items });
}

fn check(cond: bool, msg: []const u8) !void {
    if (!cond) {
        std.debug.print("FAIL: {s}\n", .{msg});
        return error.TestFailed;
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 4) {
        std.debug.print("usage: {s} <zidl-exe> <demo-plugin-exe> <sample.idl>\n", .{args[0]});
        std.process.exit(2);
    }
    const zidl_exe = args[1];
    const demo_exe = args[2];
    const sample_idl = args[3];

    const tmp_root = ".zig-cache/plugin-integration-test";
    Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_root);

    const plugin_path_arg = try std.fmt.allocPrint(alloc, "demo={s}", .{demo_exe});

    // 1. Normal run: core file + companion + nested companion + diagnostic forwarding.
    {
        const out_dir = try std.fs.path.join(alloc, &.{ tmp_root, "ok" });
        const res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",            "zig",
            "-o",            out_dir,
            "--plugin",      "demo",
            "--plugin-path", plugin_path_arg,
            "--plugin-opt",  "demo:tag=hello",
            sample_idl,
        });
        try check(std.meta.eql(res.term, .{ .exited = 0 }), "normal plugin run exits 0");
        try check(std.mem.indexOf(u8, res.stderr, "demo plugin ran") != null, "diagnostic forwarded");

        try Io.Dir.cwd().access(io, try std.fs.path.join(alloc, &.{ out_dir, "sample.zig" }), .{});
        const comp = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ out_dir, "sample_demo.txt" }), alloc, .limited(64 * 1024));
        try check(std.mem.eql(u8, comp, "lang=zig\nstem=sample\ntag=hello\nsensor=true\nts=true\ncore=sample.zig\n"), "companion content matches");

        const nested = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ out_dir, "nested/sample_extra.txt" }), alloc, .limited(64 * 1024));
        try check(std.mem.eql(u8, nested, "nested-ok\n"), "nested companion content matches");
    }

    // 1b. Core files accuracy across C, C++, and Java + atomic rejection of `sample_cdr.c` collision.
    {
        const cases = [_]struct { lang: []const u8, expected_core: []const u8 }{
            .{ .lang = "c", .expected_core = "core=sample.h,sample_cdr.c\n" },
            .{ .lang = "cpp", .expected_core = "core=sample.hpp,sample_cdr.cpp\n" },
            .{ .lang = "java", .expected_core = "core=Sample.java\n" },
        };
        for (cases) |tc| {
            const out_dir = try std.fs.path.join(alloc, &.{ tmp_root, tc.lang });
            const res = try runZidl(alloc, io, zidl_exe, &.{
                "-b",            tc.lang,
                "-o",            out_dir,
                "--plugin",      "demo",
                "--plugin-path", plugin_path_arg,
                sample_idl,
            });
            try check(std.meta.eql(res.term, .{ .exited = 0 }), tc.lang);
            const comp = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ out_dir, "sample_demo.txt" }), alloc, .limited(64 * 1024));
            try check(std.mem.indexOf(u8, comp, tc.expected_core) != null, tc.expected_core);
        }

        // Clobbering sample_cdr.c must fail AND leave no earlier plugin files on disk.
        const c_col_dir = try std.fs.path.join(alloc, &.{ tmp_root, "c_cdr_collision" });
        const col_res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",            "c",
            "-o",            c_col_dir,
            "--plugin",      "demo",
            "--plugin-path", plugin_path_arg,
            "--plugin-opt",  "demo:mode=collision",
            "--plugin-opt",  "demo:target=sample_cdr.c",
            sample_idl,
        });
        try check(!std.meta.eql(col_res.term, .{ .exited = 0 }), "sample_cdr.c collision rejected");
        const partial_missing = if (Io.Dir.cwd().access(io, try std.fs.path.join(alloc, &.{ c_col_dir, "should_not_be_written.txt" }), .{})) |_| false else |_| true;
        try check(partial_missing, "collision leaves no partial earlier plugin files");
    }

    // 1c. Missing plugin names the plugin instead of reporting IDL FileNotFound.
    {
        const out_dir = try std.fs.path.join(alloc, &.{ tmp_root, "missing_plugin" });
        const res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",       "zig",
            "-o",       out_dir,
            "--plugin", "nosuchplugin_xyz",
            sample_idl,
        });
        try check(!std.meta.eql(res.term, .{ .exited = 0 }), "missing plugin exits non-zero");
        try check(std.mem.indexOf(u8, res.stderr, "nosuchplugin_xyz") != null, "missing plugin error names plugin");
    }

    // 2. --plugin-only skips core output.
    {
        const out_dir = try std.fs.path.join(alloc, &.{ tmp_root, "only" });
        const res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",            "zig",
            "-o",            out_dir,
            "--plugin",      "demo",
            "--plugin-path", plugin_path_arg,
            "--plugin-only", sample_idl,
        });
        try check(std.meta.eql(res.term, .{ .exited = 0 }), "--plugin-only exits 0");
        const core_missing = if (Io.Dir.cwd().access(io, try std.fs.path.join(alloc, &.{ out_dir, "sample.zig" }), .{})) |_| false else |_| true;
        try check(core_missing, "--plugin-only omits core sample.zig");
        try Io.Dir.cwd().access(io, try std.fs.path.join(alloc, &.{ out_dir, "sample_demo.txt" }), .{});
    }

    // 3. --dump-plugin-request emits valid JSON with type_table and plugin_options.
    {
        const res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",                    "cpp",
            "--dump-plugin-request", "--plugin",
            "demo",                  "--plugin-opt",
            "demo:views=true",       sample_idl,
        });
        try check(std.meta.eql(res.term, .{ .exited = 0 }), "--dump-plugin-request exits 0");
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, res.stdout, .{});
        const root = parsed.value.object;
        try check(root.get("protocol_version").?.integer == 1, "protocol_version == 1");
        try check(std.mem.eql(u8, root.get("language").?.string, "cpp"), "language == cpp");
        try check(std.mem.eql(u8, root.get("plugin_options").?.object.get("views").?.string, "true"), "plugin_options.views == true");
        const tt = root.get("spec").?.object.get("type_table").?.object;
        try check(tt.get("Demo::Sensor") != null, "type_table has Demo::Sensor");
        try check(tt.get("Demo::Color") != null, "type_table has Demo::Color");
        try check(tt.get("Demo::Flags") != null, "type_table has Demo::Flags");

        // Without --plugin and with multiple inputs: single JSON doc with empty plugin_options.
        const res2 = try runZidl(alloc, io, zidl_exe, &.{
            "-b",                    "cpp",
            "--dump-plugin-request", "--plugin-opt",
            "demo:views=true",       sample_idl,
            sample_idl,
        });
        try check(std.meta.eql(res2.term, .{ .exited = 0 }), "--dump-plugin-request multi-input exits 0");
        const parsed2 = try std.json.parseFromSlice(std.json.Value, alloc, res2.stdout, .{});
        try check(parsed2.value.object.get("plugin_options").?.object.count() == 0, "empty plugin_options without --plugin");

        // has_type_metadata: false for a struct nested in an imported interface,
        // which the imported IR keeps only by name.
        const iface_idl = try std.fs.path.join(alloc, &.{ tmp_root, "iface.idl" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = iface_idl, .data = "module B { interface I { struct S { long x; }; void op(in S a); }; struct P { long y; }; };\n" });
        const user_idl = try std.fs.path.join(alloc, &.{ tmp_root, "user.idl" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = user_idl, .data = "import \"iface.idl\";\nmodule A { struct T { B::I::S s; B::P p; }; };\n" });
        const res3 = try runZidl(alloc, io, zidl_exe, &.{ "-b", "c", "--dump-plugin-request", user_idl });
        try check(std.meta.eql(res3.term, .{ .exited = 0 }), "--dump-plugin-request with an import exits 0");
        const parsed3 = try std.json.parseFromSlice(std.json.Value, alloc, res3.stdout, .{});
        const tt3 = parsed3.value.object.get("spec").?.object.get("type_table").?.object;
        try check(tt3.get("A::T").?.object.get("has_type_metadata").?.bool, "A::T has_type_metadata");
        try check(tt3.get("B::P").?.object.get("has_type_metadata").?.bool, "imported B::P has_type_metadata");
        try check(!tt3.get("B::I::S").?.object.get("has_type_metadata").?.bool, "imported B::I::S has no type metadata");
    }

    // 4. Error paths: plugin error, path traversal, core-file collision, bad protocol version.
    for ([_][]const u8{ "error", "traversal", "collision", "bad_version" }) |mode| {
        const out_dir = try std.fs.path.join(alloc, &.{ tmp_root, mode });
        const opt = try std.fmt.allocPrint(alloc, "demo:mode={s}", .{mode});
        const res = try runZidl(alloc, io, zidl_exe, &.{
            "-b",            "zig",
            "-o",            out_dir,
            "--plugin",      "demo",
            "--plugin-path", plugin_path_arg,
            "--plugin-opt",  opt,
            sample_idl,
        });
        try check(!std.meta.eql(res.term, .{ .exited = 0 }), mode);
    }

    std.debug.print("plugin integration tests: all checks passed\n", .{});
}
