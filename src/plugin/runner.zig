//! Plugin discovery, subprocess execution, and safe output-file writing.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const protocol = @import("protocol.zig");

pub const PluginSpec = struct {
    name: []const u8,
    explicit_path: ?[]const u8 = null,
};

pub const InvokeResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *InvokeResult, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

pub const RunnerError = error{
    InvalidPluginName,
    PluginPathNotFound,
    PluginOutputCollision,
};

/// Validate a plugin name (`[a-zA-Z0-9_-]+`) so it cannot inject path segments.
pub fn validatePluginName(name: []const u8) RunnerError!void {
    if (name.len == 0) return RunnerError.InvalidPluginName;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
        if (!ok) return RunnerError.InvalidPluginName;
    }
}

/// Resolve the executable path for a plugin:
///   1. Explicit `--plugin-path <name>=<path>` (resolved to a real path so
///      relative paths without a directory separator never fall back to `PATH`)
///   2. Sibling of the running `zidl` binary (`<zidl-dir>/zidl-gen-<name>[.exe]`)
///   3. Bare `zidl-gen-<name>[.exe]` resolved via `PATH` by `std.process.spawn`
pub fn resolveExecutable(
    alloc: std.mem.Allocator,
    io: Io,
    spec: PluginSpec,
) ![]u8 {
    try validatePluginName(spec.name);
    if (spec.explicit_path) |explicit| {
        Io.Dir.cwd().access(io, explicit, .{}) catch return RunnerError.PluginPathNotFound;
        if (Io.Dir.cwd().realPathFileAlloc(io, explicit, alloc)) |real_z| {
            defer alloc.free(real_z);
            return alloc.dupe(u8, real_z);
        } else |_| {
            return alloc.dupe(u8, explicit);
        }
    }

    const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";
    const exe_name = try std.fmt.allocPrint(alloc, "zidl-gen-{s}{s}", .{ spec.name, exe_suffix });
    errdefer alloc.free(exe_name);

    if (std.process.executableDirPathAlloc(io, alloc)) |exe_dir| {
        defer alloc.free(exe_dir);
        const sibling = try std.fs.path.join(alloc, &.{ exe_dir, exe_name });
        if (Io.Dir.cwd().access(io, sibling, .{})) |_| {
            alloc.free(exe_name);
            return sibling;
        } else |_| {
            alloc.free(sibling);
        }
    } else |_| {}

    return exe_name;
}

const StdinWriterCtx = struct {
    io: Io,
    file: Io.File,
    data: []const u8,
    err: ?anyerror = null,

    fn run(self: *@This()) void {
        defer self.file.close(self.io);
        var buf: [4096]u8 = undefined;
        var w = self.file.writerStreaming(self.io, &buf);
        w.interface.writeAll(self.data) catch |e| {
            self.err = e;
            return;
        };
        w.interface.flush() catch |e| {
            self.err = e;
            return;
        };
    }
};

/// Spawn `exe_path`, stream `request_json` to stdin on a background thread,
/// collect stdout and stderr concurrently (preventing pipe deadlocks on all OSes),
/// and wait for process exit.
pub fn invoke(
    alloc: std.mem.Allocator,
    io: Io,
    exe_path: []const u8,
    request_json: []const u8,
) !InvokeResult {
    var child = try std.process.spawn(io, .{
        .argv = &.{exe_path},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    errdefer child.kill(io);

    // Transfer stdin ownership to the writer thread so `child.kill` won't double-close it.
    const stdin_file = child.stdin.?;
    child.stdin = null;

    var writer_ctx: StdinWriterCtx = .{
        .io = io,
        .file = stdin_file,
        .data = request_json,
    };
    const writer_thread = try std.Thread.spawn(.{}, StdinWriterCtx.run, .{&writer_ctx});
    var joined = false;
    defer if (!joined) writer_thread.join();
    // Registered AFTER writer_thread's defer so on any read error `child.kill`
    // runs FIRST, unblocking the writer thread with EPIPE before `join()`.
    defer child.kill(io);

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    while (multi_reader.fill(4096, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    writer_thread.join();
    joined = true;

    const term = try child.wait(io);
    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer alloc.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    errdefer alloc.free(stderr);

    // Only surface a stdin write error if the child did not already exit non-zero
    // (a plugin that rejects early and closes stdin gives EPIPE, whose stderr/exit
    // code is the real diagnostic).
    if (writer_ctx.err) |we| {
        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (exited_ok) return we;
    }

    return .{
        .term = term,
        .stdout = stdout,
        .stderr = stderr,
    };
}

pub const FileStamp = struct {
    size: u64,
    mtime_ns: i96,
};

pub const DirSnapshot = struct {
    entries: std.StringHashMapUnmanaged(FileStamp) = .empty,

    pub fn deinit(self: *DirSnapshot, alloc: std.mem.Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.entries.deinit(alloc);
    }
};

fn normalizeRelPath(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const dup = try alloc.dupe(u8, raw);
    for (dup) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return dup;
}

/// Record every file currently in `output_dir` (recursively) so we can detect
/// every file written by a core backend invocation, including Java and `--split-files`.
pub fn snapshotDir(alloc: std.mem.Allocator, io: Io, output_dir: []const u8) !DirSnapshot {
    var snap: DirSnapshot = .{};
    errdefer snap.deinit(alloc);

    const base_dir = if (output_dir.len == 0) "." else output_dir;
    var dir = Io.Dir.cwd().openDir(io, base_dir, .{ .iterate = true }) catch return snap;
    defer dir.close(io);

    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const st = dir.statFile(io, entry.path, .{}) catch continue;
        const key = try normalizeRelPath(alloc, entry.path);
        try snap.entries.put(alloc, key, .{
            .size = st.size,
            .mtime_ns = st.mtime.nanoseconds,
        });
    }
    return snap;
}

/// Compare `output_dir` after `be.generate` against `before` (plus any hinted
/// single-file names that exist on disk) to produce the sorted list of actual
/// relative paths written by the core backend.
pub fn collectWrittenCoreFiles(
    alloc: std.mem.Allocator,
    io: Io,
    output_dir: []const u8,
    before: *const DirSnapshot,
    hinted: []const []const u8,
) ![]const []const u8 {
    var after = try snapshotDir(alloc, io, output_dir);
    defer after.deinit(alloc);

    var hint_set: std.StringHashMapUnmanaged(void) = .empty;
    defer hint_set.deinit(alloc);
    for (hinted) |h| try hint_set.put(alloc, h, {});

    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }

    var it = after.entries.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        const stamp = kv.value_ptr.*;
        const is_new_or_changed = if (before.entries.get(path)) |prev|
            prev.size != stamp.size or prev.mtime_ns != stamp.mtime_ns
        else
            true;
        if (is_new_or_changed or hint_set.contains(path)) {
            try out.append(alloc, try alloc.dupe(u8, path));
        }
    }

    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return out.toOwnedSlice(alloc);
}

/// Write validated plugin output files into `output_dir`, rejecting collisions
/// with `already_written` (core files or earlier plugins) and creating parent
/// subdirectories as needed. Validates ALL paths before writing any file so a
/// mid-response collision never leaves partial output on disk.
pub fn writeGeneratedFiles(
    alloc: std.mem.Allocator,
    io: Io,
    output_dir: []const u8,
    files: []const protocol.GeneratedFile,
    already_written: *std.StringHashMapUnmanaged(void),
) !void {
    // Pass 1: validate every path and check collisions before touching disk.
    var batch_seen: std.StringHashMapUnmanaged(void) = .empty;
    defer batch_seen.deinit(alloc);
    for (files) |f| {
        try protocol.validateRelativeOutputPath(f.path);
        if (already_written.contains(f.path)) return RunnerError.PluginOutputCollision;
        const gop = try batch_seen.getOrPut(alloc, f.path);
        if (gop.found_existing) return RunnerError.PluginOutputCollision;
    }

    // Pass 2: write all files and record them in `already_written`.
    const base_dir = if (output_dir.len == 0) "." else output_dir;
    for (files) |f| {
        const full_path = if (std.mem.eql(u8, base_dir, "."))
            try alloc.dupe(u8, f.path)
        else
            try std.fs.path.join(alloc, &.{ base_dir, f.path });
        defer alloc.free(full_path);

        if (std.fs.path.dirname(full_path)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                try Io.Dir.cwd().createDirPath(io, parent);
            }
        }

        const out_file = try Io.Dir.cwd().createFile(io, full_path, .{});
        defer out_file.close(io);
        var buf: [4096]u8 = undefined;
        var w = out_file.writerStreaming(io, &buf);
        try w.interface.writeAll(f.content);
        try w.interface.flush();
        try already_written.put(alloc, try alloc.dupe(u8, f.path), {});
    }
}

test "validatePluginName accepts alphanumeric, dash, underscore and rejects paths" {
    try validatePluginName("zzdds");
    try validatePluginName("my_plugin-2");
    try std.testing.expectError(RunnerError.InvalidPluginName, validatePluginName(""));
    try std.testing.expectError(RunnerError.InvalidPluginName, validatePluginName("../bad"));
    try std.testing.expectError(RunnerError.InvalidPluginName, validatePluginName("a/b"));
}

test "resolveExecutable handles explicit missing path and PATH fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(
        RunnerError.PluginPathNotFound,
        resolveExecutable(alloc, io, .{ .name = "demo", .explicit_path = "/nonexistent/zidl-gen-demo" }),
    );
    const fallback = try resolveExecutable(alloc, io, .{ .name = "nonexistent_xyz" });
    defer alloc.free(fallback);
    const expected = if (builtin.os.tag == .windows) "zidl-gen-nonexistent_xyz.exe" else "zidl-gen-nonexistent_xyz";
    try std.testing.expectEqualStrings(expected, fallback);

    // Explicit path that exists returns a copy of that path.
    const self_exe = try std.process.executablePathAlloc(io, alloc);
    defer alloc.free(self_exe);
    const resolved_explicit = try resolveExecutable(alloc, io, .{ .name = "demo", .explicit_path = self_exe });
    defer alloc.free(resolved_explicit);
    try std.testing.expectEqualStrings(self_exe, resolved_explicit);
}

test "invoke pipes stdin to stdout on POSIX" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var res = try invoke(alloc, io, "/bin/cat", "hello-plugin\n");
    defer res.deinit(alloc);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    try std.testing.expectEqualStrings("hello-plugin\n", res.stdout);
    try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
}

test "writeGeneratedFiles writes files and rejects collisions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/wf", .{tmp.sub_path});
    defer alloc.free(out_dir);
    try Io.Dir.cwd().createDirPath(io, out_dir);

    var written: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = written.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        written.deinit(alloc);
    }

    try writeGeneratedFiles(alloc, io, out_dir, &.{
        .{ .path = "sub/a.txt", .content = "hello" },
    }, &written);

    const read_path = try std.fs.path.join(alloc, &.{ out_dir, "sub/a.txt" });
    defer alloc.free(read_path);
    const read_back = try Io.Dir.cwd().readFileAlloc(io, read_path, alloc, .limited(1024));
    defer alloc.free(read_back);
    try std.testing.expectEqualStrings("hello", read_back);

    // Second write to same path must fail with PluginOutputCollision and leave
    // earlier files in the colliding batch unwritten.
    try std.testing.expectError(
        RunnerError.PluginOutputCollision,
        writeGeneratedFiles(alloc, io, out_dir, &.{
            .{ .path = "sub/not_written.txt", .content = "no" },
            .{ .path = "sub/a.txt", .content = "dup" },
        }, &written),
    );
    const not_written_path = try std.fs.path.join(alloc, &.{ out_dir, "sub/not_written.txt" });
    defer alloc.free(not_written_path);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, not_written_path, .{}));
}

test "snapshotDir and collectWrittenCoreFiles detect newly written files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/snap", .{tmp.sub_path});
    defer alloc.free(out_dir);
    try Io.Dir.cwd().createDirPath(io, out_dir);

    var before = try snapshotDir(alloc, io, out_dir);
    defer before.deinit(alloc);

    var written: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = written.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        written.deinit(alloc);
    }
    try writeGeneratedFiles(alloc, io, out_dir, &.{
        .{ .path = "b_cdr.c", .content = "c" },
        .{ .path = "a.h", .content = "h" },
    }, &written);

    const core = try collectWrittenCoreFiles(alloc, io, out_dir, &before, &.{"a.h"});
    defer {
        for (core) |p| alloc.free(p);
        alloc.free(core);
    }
    try std.testing.expectEqual(@as(usize, 2), core.len);
    try std.testing.expectEqualStrings("a.h", core[0]);
    try std.testing.expectEqualStrings("b_cdr.c", core[1]);
}
