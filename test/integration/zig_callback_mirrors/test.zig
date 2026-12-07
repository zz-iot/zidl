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
