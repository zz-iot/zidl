//! Minimal subprocess plugin executable used by `zig build test-plugins`.
//! Reads PluginRequest JSON on stdin and writes PluginResponse JSON on stdout.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var in_buf: [4096]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const req_bytes = try stdin_r.interface.allocRemaining(alloc, .unlimited);

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const stdout = &stdout_w.interface;

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, req_bytes, .{});
    const root = parsed.value.object;

    const lang = root.get("language").?.string;
    const stem = root.get("input_stem").?.string;
    const popts = root.get("plugin_options").?.object;
    const mode = if (popts.get("mode")) |v| v.string else "ok";
    const tag = if (popts.get("tag")) |v| v.string else "none";

    var aw: std.Io.Writer.Allocating = .init(alloc);
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    if (std.mem.eql(u8, mode, "bad_version")) {
        try stdout.writeAll("{\"protocol_version\":99,\"files\":[]}\n");
        try stdout.flush();
        return;
    }
    if (std.mem.eql(u8, mode, "error")) {
        try stdout.writeAll("{\"protocol_version\":1,\"error\":\"intentional plugin failure\",\"files\":[]}\n");
        try stdout.flush();
        return;
    }
    if (std.mem.eql(u8, mode, "traversal")) {
        try stdout.writeAll("{\"protocol_version\":1,\"files\":[{\"path\":\"../escape.txt\",\"content\":\"bad\"}]}\n");
        try stdout.flush();
        return;
    }
    if (std.mem.eql(u8, mode, "collision")) {
        const core_files = root.get("core_files").?.array;
        const target = if (popts.get("target")) |t|
            t.string
        else if (core_files.items.len > 0)
            core_files.items[0].string
        else
            "sample.zig";
        try jw.beginObject();
        try jw.objectField("protocol_version");
        try jw.write(@as(u32, 1));
        try jw.objectField("files");
        try jw.beginArray();
        // Emit a safe file BEFORE the colliding file to verify atomic rejection.
        try jw.beginObject();
        try jw.objectField("path");
        try jw.write("should_not_be_written.txt");
        try jw.objectField("content");
        try jw.write("partial\n");
        try jw.endObject();
        try jw.beginObject();
        try jw.objectField("path");
        try jw.write(target);
        try jw.objectField("content");
        try jw.write("clobber\n");
        try jw.endObject();
        try jw.endArray();
        try jw.endObject();
        try aw.writer.writeByte('\n');
        try stdout.writeAll(aw.written());
        try stdout.flush();
        return;
    }

    // Normal mode: emit a companion summary file + a nested file.
    const type_table = root.get("spec").?.object.get("type_table").?.object;
    const has_sensor = type_table.get("Demo::Sensor") != null;
    const has_ts = type_table.get("Demo::Timestamp") != null;
    const core_files = root.get("core_files").?.array;
    var cf_buf: std.ArrayListUnmanaged(u8) = .empty;
    for (core_files.items, 0..) |cf, idx| {
        if (idx > 0) try cf_buf.append(alloc, ',');
        try cf_buf.appendSlice(alloc, cf.string);
    }
    const content = try std.fmt.allocPrint(
        alloc,
        "lang={s}\nstem={s}\ntag={s}\nsensor={}\nts={}\ncore={s}\n",
        .{ lang, stem, tag, has_sensor, has_ts, cf_buf.items },
    );

    try jw.beginObject();
    try jw.objectField("protocol_version");
    try jw.write(@as(u32, 1));
    try jw.objectField("diagnostics");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("severity");
    try jw.write("note");
    try jw.objectField("message");
    try jw.write("demo plugin ran");
    try jw.endObject();
    try jw.endArray();
    try jw.objectField("files");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("path");
    try jw.write(try std.fmt.allocPrint(alloc, "{s}_demo.txt", .{stem}));
    try jw.objectField("content");
    try jw.write(content);
    try jw.endObject();
    try jw.beginObject();
    try jw.objectField("path");
    try jw.write(try std.fmt.allocPrint(alloc, "nested/{s}_extra.txt", .{stem}));
    try jw.objectField("content");
    try jw.write("nested-ok\n");
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');

    try stdout.writeAll(aw.written());
    try stdout.flush();
}
