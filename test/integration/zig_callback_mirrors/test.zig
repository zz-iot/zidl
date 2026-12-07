//! A @callback operation taking a struct that needs a C-ABI mirror: its C
//! signature takes the mirror, which exists with or without
//! --zig-generate-c-api, and the Zig handler gets the struct converted
//! back, nested structs and strings included.
const std = @import("std");
const t = std.testing;
const plain = @import("plain").cbm;
const c_api = @import("c_api").cbm;

fn Seen(comptime M: type) type {
    return struct {
        calls: u32 = 0,
        revision: u64 = 0,
        state: M.Phase = .IDLE,
        epoch: [4]u8 = @splat(0),
        label: [16]u8 = @splat(0),
        label_len: usize = 0,
        n: i32 = 0,
        note: [16]u8 = @splat(0),
        note_len: usize = 0,
        count: i32 = 0,

        fn onAlias(self: *@This(), r: M.ReportAlias) void {
            self.revision = r.revision;
        }

        fn onFill(_: *@This(), r: *M.Report) void {
            r.revision = 11;
            r.note = "filled";
        }

        fn onUpdate(_: *@This(), r: *M.Report) void {
            r.revision += 1;
        }

        fn onReport(self: *@This(), r: M.Report, count: i32) void {
            self.calls += 1;
            self.revision = r.revision;
            self.state = r.state;
            self.epoch = r.epoch;
            @memcpy(self.label[0..r.detail.label.len], r.detail.label);
            self.label_len = r.detail.label.len;
            self.n = r.detail.n;
            @memcpy(self.note[0..r.note.len], r.note);
            self.note_len = r.note.len;
            self.count = count;
        }
    };
}

fn check(comptime M: type) !void {
    var seen: Seen(M) = .{};
    const listener = M.reportListener(&seen, .{
        .on_report = Seen(M).onReport,
        .on_alias = Seen(M).onAlias,
        .on_fill = Seen(M).onFill,
        .on_update = Seen(M).onUpdate,
    });

    const report: M.Report = .{
        .revision = 7,
        .state = .BUSY,
        .epoch = .{ 1, 2, 3, 4 },
        .detail = .{ .label = "inner", .n = -5 },
        .note = "outer",
    };
    var mirror: M.ReportCAbi = .{};
    M.ReportToCAbi(&report, &mirror);
    defer M.ReportCAbiFree(&mirror);

    // As a C caller would call it.
    listener.on_report.?(&mirror, 3, listener.listener_data);

    try t.expectEqual(@as(u32, 1), seen.calls);
    try t.expectEqual(@as(u64, 7), seen.revision);
    try t.expectEqual(M.Phase.BUSY, seen.state);
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &seen.epoch);
    try t.expectEqualStrings("inner", seen.label[0..seen.label_len]);
    try t.expectEqual(@as(i32, -5), seen.n);
    try t.expectEqualStrings("outer", seen.note[0..seen.note_len]);
    try t.expectEqual(@as(i32, 3), seen.count);

    // Through a typedef of the struct.
    listener.on_alias.?(&mirror, listener.listener_data);
    try t.expectEqual(@as(u64, 7), seen.revision);

    // What the handler fills in reaches the caller's mirror.
    // An out param's storage is write-only: only scalars here, so nothing
    // the callee overwrites is owned.
    var filled: M.ReportCAbi = .{ .revision = 99 };
    filled.detail.n = 42;
    defer M.ReportCAbiFree(&filled);
    listener.on_fill.?(&filled, listener.listener_data);
    try t.expectEqual(@as(u64, 11), filled.revision);
    try t.expectEqualStrings("filled", std.mem.span(filled.note.?));
    // An out param starts from the default, not what the caller held.
    try t.expectEqual(@as(i32, 0), filled.detail.n);
    try t.expectEqualStrings("", std.mem.span(filled.detail.label.?));
    listener.on_update.?(&filled, listener.listener_data);
    try t.expectEqual(@as(u64, 12), filled.revision);
    try t.expectEqualStrings("filled", std.mem.span(filled.note.?));
}

fn GridSeen(comptime M: type) type {
    return struct {
        calls: u32 = 0,
        max0: ?u32 = 0,
        max1: ?u32 = 0,
        cell_label: [16]u8 = @splat(0),
        cell_label_len: usize = 0,
        cell_n: i32 = 0,
        tag: [16]u8 = @splat(0),
        tag_len: usize = 0,
        levels: ?[2]i32 = null,

        fn onGrid(self: *@This(), g: M.Grid) void {
            self.calls += 1;
            self.max0 = g.bounds[0].max;
            self.max1 = g.bounds[1].max;
            const cell = g.cells[1][0];
            @memcpy(self.cell_label[0..cell.label.len], cell.label);
            self.cell_label_len = cell.label.len;
            self.cell_n = cell.n;
            @memcpy(self.tag[0..g.tags[2].len], g.tags[2]);
            self.tag_len = g.tags[2].len;
            self.levels = g.levels;
        }

        // Scalars only: the thunk frees what the handler leaves behind.
        fn onMakeGrid(_: *@This(), g: *M.Grid) void {
            g.bounds[1].max = 9;
            g.cells[1][0].n = 5;
            g.levels = .{ 3, 4 };
        }
    };
}

/// Arrays of structs with mirrors, of strings, and an @optional array
/// cross the callback element by element.
fn checkGrid(comptime M: type) !void {
    var seen: GridSeen(M) = .{};
    const listener = M.gridListener(&seen, .{
        .on_grid = GridSeen(M).onGrid,
        .on_make_grid = GridSeen(M).onMakeGrid,
    });

    var grid: M.Grid = .{};
    grid.bounds[1].max = 7;
    grid.cells[1][0] = .{ .label = "cell", .n = -2 };
    grid.tags[2] = "tag";
    grid.levels = .{ 1, 2 };
    var mirror: M.GridCAbi = .{};
    M.GridToCAbi(&grid, &mirror);
    defer M.GridCAbiFree(&mirror);
    try t.expectEqualStrings("cell", std.mem.span(mirror.cells[1][0].label.?));
    try t.expectEqualStrings("tag", std.mem.span(mirror.tags[2].?));

    listener.on_grid.?(&mirror, listener.listener_data);
    try t.expectEqual(@as(u32, 1), seen.calls);
    try t.expectEqual(@as(?u32, null), seen.max0);
    try t.expectEqual(@as(?u32, 7), seen.max1);
    try t.expectEqualStrings("cell", seen.cell_label[0..seen.cell_label_len]);
    try t.expectEqual(@as(i32, -2), seen.cell_n);
    try t.expectEqualStrings("tag", seen.tag[0..seen.tag_len]);
    try t.expectEqual(@as(?[2]i32, .{ 1, 2 }), seen.levels);

    // Absent in C stays absent.
    mirror._present = 0;
    mirror.bounds[1]._present = 0;
    listener.on_grid.?(&mirror, listener.listener_data);
    try t.expectEqual(@as(?u32, null), seen.max1);
    try t.expectEqual(@as(?[2]i32, null), seen.levels);

    var made: M.GridCAbi = .{};
    defer M.GridCAbiFree(&made);
    listener.on_make_grid.?(&made, listener.listener_data);
    try t.expect(made.bounds[0]._present == 0);
    try t.expect(made.bounds[1]._present != 0);
    try t.expectEqual(@as(u32, 9), made.bounds[1].max);
    try t.expectEqual(@as(i32, 5), made.cells[1][0].n);
    try t.expectEqualStrings("", std.mem.span(made.cells[1][0].label.?));
    try t.expectEqualStrings("", std.mem.span(made.tags[0].?));
    try t.expect(made._present != 0);
    try t.expectEqual([2]i32{ 3, 4 }, made.levels);
}

test "arrays in a callback's struct param cross through their mirrors without the C API" {
    try checkGrid(plain);
}

test "arrays in a callback's struct param cross through their mirrors with the C API" {
    try checkGrid(c_api);
}

test "a callback's struct param arrives through its mirror without the C API" {
    try check(plain);
}

test "a callback's struct param arrives through its mirror with the C API" {
    try check(c_api);
}

test "only the structs a callback takes get a mirror without the C API" {
    try t.expect(@hasDecl(plain, "ReportCAbi"));
    try t.expect(@hasDecl(plain, "InnerCAbi"));
    try t.expect(!@hasDecl(plain, "UnusedCAbi"));
    try t.expect(@hasDecl(c_api, "UnusedCAbi"));
}
