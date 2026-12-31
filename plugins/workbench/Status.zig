//! The workbench's status bar: how the game is running, and any problems.

const std = @import("std");
const Debugging = @import("Debugging.zig");
const Families = @import("Families.zig");
const File = @import("File.zig");
const Environment = @import("panels/Environment.zig");
const Shared = @import("Shared.zig");
const Loops = @import("Loops.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Page = @import("plugins_shared").Page;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const Status = @This();

shared: *Shared,
arena: std.heap.ArenaAllocator,
families: Families,

/// What knows the game's name.
file: *File,

/// What says how many errors there have been.
log: *@import("panels/Log.zig"),

/// The threads that are stopped.
stopped: *Page,

/// The game's frame count at the last check.
frames: u64 = 0,
at: ?u64 = null,
drawing: bool = false,

pub fn deinit(s: *Status) void {
    s.families.deinit();
    s.arena.deinit();
}

fn look(s: *Status) void {
    const now = units.nanos(s.shared.api);
    if (s.at) |at| if (now - at < std.time.ns_per_s) return;
    const total = s.shared.api.time().frames().stats().totalFrames;
    s.drawing = total != s.frames;
    s.frames = total;
    s.at = now;
}

/// Each frame.
pub fn build(s: *Status, ui: Ui.View) void {
    s.look();
    _ = s.arena.reset(.retain_capacity);
    s.describe(s.arena.allocator(), ui) catch {};
}

fn describe(s: *Status, a: std.mem.Allocator, ui: Ui.View) !void {
    const d = &s.shared.debugging;
    const stopped = d.current();
    const line = ui.with(.{ .spacing = 18 }).row();
    const how = line.with(.{ .key = .from("how"), .spacing = 6 }).row();
    how.with(.{ .width = 8 }).canvas(8, .init(s, light));
    say(how, .soft, if (stopped != null) "Stopped" else if (s.drawing) "Running" else "Not drawing");
    const game = line.with(.{ .key = .from("game"), .spacing = 4 }).row();
    const name = s.file.gameName();
    game.with(.{ .tone = .soft, .cut = true, .tip = .from(name) }).text(try short(a, name));
    if (s.shared.project.unsaved()) game.with(.{ .key = .from("unsaved"), .tone = .warning, .tip = .from("Unsaved changes") }).text("*");
    try s.families.build(a, game);
    if (stopped) |one| {
        var crashed: usize = 0;
        for (d.stopped) |*x| crashed += @intFromBool(x.reason == .crash);
        say(line, .soft, d.where(a, Debugging.ipOf(&one.cpu)));
        const at = line.with(.{ .key = .from("stopped"), .tip = .from("Show") }).row();
        at.press(.init(s, showStopped));
        say(at, .warning, units.say(a, "{d} thread{s} stopped", .{ d.stopped.len, plural(d.stopped.len) }));
        if (crashed > 0) say(line, .danger, units.say(a, "{d} crash{s}", .{ crashed, if (crashed == 1) "" else "es" }));
    }
    if (s.log.errors > 0) {
        const at = line.with(.{ .key = .from("errors"), .tip = .from("Open log") }).row();
        at.press(.init(s, showLog));
        say(at, .danger, units.say(a, "{d} error{s}", .{ s.log.errors, plural(s.log.errors) }));
    }
    const tweaks = &s.shared.tweaks;
    for ([_]usize{ tweaks.count(.on), tweaks.count(.failed) }, [_][]const u8{ "on", "failed" }, [_]Ui.Tone{ .soft, .danger }) |n, what, tone| {
        if (n > 0) say(line, tone, units.say(a, "{d} tweak{s} {s}", .{ n, plural(n), what }));
    }
    const working = try a.dupe(W.ProgressInfo, s.shared.api.tasks().allProgress());
    // Asking for a plugin's title ends what the list had
    for (working) |*p| p.* = .{ .plugin = .from(try a.dupe(u8, p.plugin.slice())), .title = .from(try a.dupe(u8, p.title.slice())), .done = p.done, .total = p.total };
    for (working) |*p| say(line, .main, units.say(a, "{s}: {s}{s}", .{ units.whose(p.plugin.slice()), p.title.slice(), progressOf(a, p) }));
    // The rest are at its right
    line.with(.{ .key = .from("room"), .grow = 1 }).text("");
    say(line, .soft, Environment.deviceName(s.shared));
    for (try a.dupe(W.FrameLoop, s.shared.loops.all()), 0..) |x, i| {
        // The game's is there always, as it says when it isn't drawing
        if (i == 0 or x.isDrawing) say(line, .soft, units.say(a, "{s} {d:.0} fps", .{ Loops.name(x), x.frames.stats().fps }));
    }
    say(line, .soft, units.say(a, "{s} pid {d}", .{ Environment.arch, std.os.windows.GetCurrentProcessId() }));
}

/// Like `, 43%`, or `, 12,345` if it can't say of how many.
fn progressOf(a: std.mem.Allocator, p: *const W.ProgressInfo) []const u8 {
    if (p.total.get()) |total| return units.say(a, ", {d}%", .{@min(p.done, total) * 100 / @max(total, 1)});
    return if (p.done > 0) units.say(a, ", {s}", .{units.count(a, p.done)}) else "";
}

/// Characters of the game's name shown, the rest in its tip.
const name_most = 30;

fn short(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var it = (std.unicode.Utf8View.init(name) catch return name).iterator();
    for (0..name_most) |_| _ = it.nextCodepointSlice() orelse return name;
    if (it.i == name.len) return name;
    return std.fmt.allocPrint(a, "{s}…", .{std.mem.trimEnd(u8, name[0..it.i], " -:")});
}

fn say(ui: Ui.View, tone: Ui.Tone, text: []const u8) void {
    ui.with(.{ .tone = tone, .cut = true }).text(text);
}

fn light(s: *Status, d: Ui.Draw, size: Vec2f) void {
    const runs = s.drawing and s.shared.debugging.current() == null;
    d.circle(.{ .x = size.x / 2, .y = size.y / 2 }, size.x / 2, if (runs) d.colors().success else d.colors().warn, 0);
}

fn showStopped(s: *Status) void {
    s.shared.raise = s.stopped;
}

fn showLog(s: *Status) void {
    s.shared.raise = &s.log.view.page;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}
