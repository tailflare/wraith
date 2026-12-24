//! The log at the bottom of the Develop page. `tell` is for the model's thread, the rest for the window's.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const log_lines = @import("shared_log_lines");
const Model = @import("../model/Model.zig");
const words = @import("../model/words.zig");
const Page = @import("Page.zig");

const Rect = kit.paint.Rect;
const Tools = kit.Tools;

const LogBox = @This();

a: std.mem.Allocator,
m: *Model,
lines: kit.Lines,

/// Whose it is, or the daemon's.
pid: ?u32 = null,

/// Over the rest.
lock: os.sync.Mutex = .{},
shown: bool = false,

/// Only its top shows.
folded: bool,

sources: Sources,

const Sources = struct {
    arena: std.heap.ArenaAllocator,
    names: []const []const u8 = &.{"Wraith"},
    pids: []const ?u32 = &.{null},
};

pub fn init(a: std.mem.Allocator, m: *Model) LogBox {
    return .{ .a = a, .m = m, .lines = .init(a), .folded = m.prefs.saved.foldLog, .sources = .{ .arena = .init(a) } };
}

pub fn deinit(b: *LogBox) void {
    b.lines.deinit();
    b.sources.arena.deinit();
}

/// Saves whether it's folded.
pub fn run(b: *LogBox) void {
    b.lock.lock();
    defer b.lock.unlock();
    if (b.folded != b.m.prefs.saved.foldLog) b.m.prefs.set(.foldLog, b.folded);
}

/// What the model knows has changed.
pub fn tell(b: *LogBox) void {
    b.lock.lock();
    defer b.lock.unlock();
    b.shown = b.m.screen == .develop and (b.m.daemon != null or b.m.games.heard);
    var next: Sources = .{ .arena = .init(b.a) };
    b.find(&next) catch return next.arena.deinit();
    b.sources.arena.deinit();
    b.sources = next;
}

fn find(b: *LogBox, to: *Sources) !void {
    const a = to.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var pids: std.ArrayList(?u32) = .empty;
    try names.append(a, "Wraith");
    try pids.append(a, null);
    for (b.m.sessions.items) |*s| {
        try names.append(a, try std.fmt.allocPrint(a, "{s} ({d})", .{ words.nameOf(&s.install), s.pid }));
        try pids.append(a, s.pid);
    }
    // Keep a closed game's log on screen
    if (b.pid) |pid| if (std.mem.indexOfScalar(?u32, pids.items, pid) == null) {
        const i = std.mem.indexOfScalar(?u32, b.sources.pids, pid).?;
        try names.append(a, try a.dupe(u8, b.sources.names[i]));
        try pids.append(a, pid);
    };
    to.names = names.items;
    to.pids = pids.items;
}

/// The space left above it on page `r`.
pub fn room(b: *LogBox, r: Rect) Rect {
    b.lock.lock();
    defer b.lock.unlock();
    return if (b.shown) .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h - b.highOn(r) } else r;
}

/// Under it on the page.
const below = 24;

/// How much of page `r` it takes.
fn highOn(b: *const LogBox, r: Rect) f32 {
    return if (b.folded) Tools.along_h + 3 + below else @round(r.h * 0.42);
}

/// Draws it on page `r`, if that's the Develop page.
pub fn draw(b: *LogBox, ui: *kit.Widgets, r: Rect) void {
    b.lock.lock();
    defer b.lock.unlock();
    if (!b.shown) return;
    var read = b.m.logs.take();
    defer read.clear();
    for (read.items) |e| b.lines.add(.of(&log_lines.of(&e)));

    const high = b.highOn(r);
    const all: Rect = .{ .x = r.x + Page.edge, .y = r.bottom() - high, .w = @max(r.w - 2 * Page.edge, 1), .h = @max(high - below, 1) };
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin("Log", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoFocusOnAppearing);
    c.ImGui_PopStyleVarEx(2);
    defer c.ImGui_End();
    const back = ui.p;
    defer ui.p = back;
    ui.p = ui.painter(c.ImGui_GetWindowDrawList().?);
    const t = &ui.theme.colors;
    ui.p.fill(all, t.panel);
    const in: Rect = .{ .x = all.x + 1, .y = all.y + 2, .w = all.w - 2, .h = all.h - 3 };
    if (b.folded) {
        var top: Tools = .along(ui, in);
        b.title(&top);
    } else b.lines.drawWhole(ui, in, "Messages from Wraith and its plugins show here.", .{ .ctx = b, .func = tools });
    ui.p.outline(.rect(all), t.line, 1);
    ui.neon(.{ .x = all.x, .y = all.y, .w = all.w, .h = 2 });
}

fn tools(ctx: *anyopaque, t: *Tools) void {
    const b: *LogBox = @ptrCast(@alignCast(ctx));
    b.title(t);
    var i = std.mem.indexOfScalar(?u32, b.sources.pids, b.pid) orelse 0;
    if (!t.pick("source", std.math.clamp(t.r.w - 340, 100, 260), b.sources.names, &i)) return;
    b.pid = b.sources.pids[i];
    b.lines.clear();
    b.m.logs.pick(b.pid);
}

/// Its name, and the button that folds it.
fn title(b: *LogBox, t: *Tools) void {
    const icon: u21 = if (b.folded) kit.icon.named("chevron-up") else kit.icon.named("chevron-down");
    if (t.button(if (b.folded) "Show the log" else "Fold the log", .{ .bare = true, .icon = icon })) {
        b.folded = !b.folded;
        Model.bell.set();
    }
    var style = t.w.strong(14).in(t.w.theme.colors.text);
    style.caps = true;
    t.w.p.textIn(style, t.take(@ceil(style.width("Log")) + 4), .left, "Log");
}
