//! Asks the player what to do after a crash, in our own window. Falls back to a Windows message box if that doesn't open in time.

const std = @import("std");
const os = @import("lib_os");
const native = @import("lib_window");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const resources = @import("shared_resources");
const After = @import("shared_link").Link.AfterCrash;
const Report = @import("Report.zig");

const M = os.sys.Win32.UI.WindowsAndMessaging;
const HiDpi = os.sys.Win32.UI.HiDpi;
const paint = kit.paint;
const Rect = paint.Rect;

const Dialog = @This();

/// How long our window has to be drawn.
const window_ms = 5000;

const Tab = enum { stack, log, registers, plugins, memory, modules, environment };

a: std.mem.Allocator,
io: std.Io,
report: *const Report,
theme: kit.Theme,

/// The report's text, for the clipboard.
text: [:0]const u8,

summary: []const u8,

/// Whichever's first to change it is who asks.
asking: os.atomic.Value(Asking) = .init(.none),

/// Our window's ready, or can't be.
settled: os.sync.Signal = .{},

fonts: kit.fonts.System = undefined,
window: *kit.Window = undefined,

// Its window's thread's
tab: Tab = .stack,
copied: bool = false,

/// Closing it ends the game.
answer: After = .end,

const Asking = enum(u8) { none, window, box };

/// `arena` outlives every thread.
pub fn ask(a: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, report: *const Report) After {
    _ = HiDpi.SetProcessDpiAwarenessContext(HiDpi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const d = init(a, arena, io, report) catch return .handBack;
    if (!d.ready(open, window_ms)) return d.box(arena);
    // As Windows puts it behind a topmost game if it can't have the focus
    if (os.sys.opt(M.GetForegroundWindow())) |front| native.bringOver(&.{d.window.on.handle}, front);
    d.window.on.show(false);
    d.window.on.focus();
    d.window.wait();
    return d.answer;
}

fn init(a: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, report: *const Report) !*Dialog {
    var text: std.Io.Writer.Allocating = .init(arena);
    try report.writeText(&text.writer);
    var summary: std.Io.Writer.Allocating = .init(arena);
    try report.writeSummary(&summary.writer);
    const d = try arena.create(Dialog);
    d.* = .{ .a = a, .io = io, .report = report, .theme = try .parse(arena, resources.themeCalled(report.theme).json), .text = try text.toOwnedSliceSentinel(0), .summary = summary.written() };
    return d;
}

/// Whether `make` opens a window within `ms`. Runs on its own thread, as it may get stuck.
fn ready(d: *Dialog, comptime make: fn (d: *Dialog) anyerror!void, ms: u32) bool {
    const Making = struct {
        fn run(x: *Dialog) void {
            defer x.settled.set();
            make(x) catch return;
            _ = x.asking.cmpxchgStrong(.none, .window, .acq_rel, .acquire);
        }
    };
    const thread = os.thread.spawn("Wraith crash dialog", d, Making.run) catch return false;
    thread.detach();
    _ = d.settled.wait(ms);
    return d.asking.cmpxchgStrong(.none, .box, .acq_rel, .acquire) != null;
}

fn open(d: *Dialog) anyerror!void {
    d.fonts = .open(d.io);
    d.window = try .open(d.a, .{
        .title = "The game crashed",
        .width = 780,
        .height = 560,
        .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
        .surface = .{ .system = &d.fonts, .theme = d.theme },
        .draw = .{ .ctx = d, .func = draw },
        .banner = "Wraith",
        .color = d.theme.colors.danger,
        .buttons = &.{ .maximize, .close },
        // The game may be, and fullscreen
        .topmost = true,
        .visible = false,
    });
    try d.window.prepare();
}

fn box(d: *const Dialog, arena: std.mem.Allocator) After {
    const text = std.fmt.allocPrint(arena, "{s}\n\nThe report and minidump are in {s}\n\nOK continues, letting the game handle it, which usually closes it. Cancel aborts, closing it now.", .{ d.summary, d.folder() }) catch return .handBack;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, text) catch return .handBack;
    const picked = M.MessageBoxW(os.sys.none(native.Handle), wide, std.unicode.utf8ToUtf16LeStringLiteral("Wraith: the game crashed"), .{ .MB_OKCANCEL = true, .MB_ICONHAND = true, .MB_TOPMOST = true, .MB_SETFOREGROUND = true });
    return if (picked == .IDCANCEL) .end else .handBack;
}

fn folder(d: *const Dialog) []const u8 {
    return std.fs.path.dirname(d.report.files.report) orelse ".";
}

// Its frames

const edge = 28;
const button_h = 40;

pub fn draw(ctx: *anyopaque, s: *kit.Surface) void {
    const d: *Dialog = @ptrCast(@alignCast(ctx));
    const w = &s.ui;
    const all = s.room;
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    _ = c.ImGui_Begin("Crash", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoScrollWithMouse);
    c.ImGui_PopStyleVar();
    defer c.ImGui_End();
    w.begin();
    const t = &w.theme.colors;
    w.p.light(.{ .x = all.x + all.w * 0.8, .y = all.y }, all.w * 0.6, 260, paint.fade(t.danger, 0.2));

    const in: Rect = .{ .x = all.x + edge, .y = all.y + 18, .w = all.w - 2 * edge, .h = all.h - 18 - edge };
    const under = d.what(w, in);
    const foot = in.bottom() - button_h;
    d.details(w, .{ .x = in.x, .y = under + 8, .w = in.w, .h = @max(foot - 60 - under - 8, 80) });

    const note = std.fmt.allocPrint(w.scratch(), "The report and minidump are in {s}", .{d.folder()}) catch "The game will probably close.";
    _ = w.p.block(w.body(13).in(t.dim), in.x, foot - 48, .{ .room = in.w, .fit = .wrap }, note);
    if (w.button("folder", .{ .x = in.x, .y = foot, .w = 150, .h = button_h }, .plain, "OPEN FOLDER")) os.process.open(d.a, d.folder()) catch {};
    if (w.button("copy", .{ .x = in.x + 162, .y = foot, .w = 150, .h = button_h }, .plain, if (d.copied) "COPIED" else "COPY REPORT")) {
        c.ImGui_SetClipboardText(d.text);
        d.copied = true;
    }
    if (w.button("pass", .{ .x = in.right() - 322, .y = foot, .w = 155, .h = button_h }, .edge, "CONTINUE")) d.close(.handBack);
    if (w.button("end", .{ .x = in.right() - 155, .y = foot, .w = 155, .h = button_h }, .danger, "ABORT")) d.close(.end);
}

fn close(d: *Dialog, answer: After) void {
    d.answer = answer;
    d.window.on.hide();
    d.window.closed.set();
}

/// Draws what happened at the top of `in`. Returns where it ends.
fn what(d: *const Dialog, w: *kit.Widgets, in: Rect) f32 {
    const t = &w.theme.colors;
    var heading = w.heavy(28, 3).in(t.dangerText);
    heading.glow = .{ .color = paint.fade(t.danger, 0.7), .radius = 14 };
    w.p.textIn(heading, .{ .x = in.x, .y = in.y, .w = in.w, .h = 36 }, .left, "THE GAME CRASHED");
    const about = std.fmt.allocPrint(w.scratch(), "{s}  ·  {s}  ·  pid {d}  ·  Wraith {s}", .{ d.report.exe, Report.arch, d.report.pid, d.report.version }) catch d.report.exe;
    w.p.textIn(w.body(14).in(t.dim), .{ .x = in.x, .y = in.y + 38, .w = in.w, .h = 20 }, .left, about);

    const style = w.strong(16).in(t.dangerText);
    const block: paint.Block = .{ .room = in.w - 36, .fit = .wrap };
    const long = @ceil(style.measure(block, d.summary).y);
    const high = @min(long, 100);
    const card: Rect = .{ .x = in.x, .y = in.y + 70, .w = in.w, .h = high + 26 };
    const shape: paint.Shape = .cut(card, 14, 14);
    w.p.fillShape(shape, t.dangerBg);
    w.p.glowInside(shape, paint.fade(t.danger, 0.25), 20);
    w.p.outline(shape, t.danger, 1);
    const inside = w.scroll("summary", card.inset(1));
    _ = w.p.block(style, inside.from.x + 17, inside.from.y + 12, block, d.summary);
    inside.close(w, long + 24);
    return card.bottom();
}

const tab_h = 36;
const row_h = 18;

/// The rest of the report, a tab each.
fn details(d: *Dialog, w: *kit.Widgets, in: Rect) void {
    const t = &w.theme.colors;
    var x = in.x;
    for (std.enums.values(Tab), [_][:0]const u8{ "STACK", "LOG", "REGISTERS", "PLUGINS", "MEMORY", "MODULES", "ENVIRONMENT" }) |tab, label| {
        var clicked = false;
        x = w.tab(label, x, in.y, d.tab == tab, label, &clicked);
        if (clicked) d.tab = tab;
    }
    const r: Rect = .{ .x = in.x, .y = in.y + tab_h, .w = in.w, .h = in.h - tab_h };
    w.p.fill(r, t.side);
    w.p.outline(.rect(r), t.line, 1);

    // Each scrolls on its own
    c.ImGui_PushIDInt(@backingInt(d.tab));
    defer c.ImGui_PopID();
    const inside = w.scroll("rows", r.inset(1));
    var row: Rect = .{ .x = inside.from.x + 12, .y = inside.from.y + 8, .w = r.w - 34, .h = row_h };
    const style = w.mono(12);
    switch (d.tab) {
        .stack => for (d.report.stack) |*f| {
            row.y += @max(w.p.block(style.in(t.soft), row.x, row.y, .{ .room = row.w, .fit = .wrap }, f.where).y, row_h);
        },
        .log => for (d.report.log) |*l| {
            const color = if (std.mem.eql(u8, l.level, "err")) t.dangerLight else if (std.mem.eql(u8, l.level, "warn")) t.warn else t.soft;
            const text = std.fmt.allocPrint(w.scratch(), "{s: <5} {s}  {s}", .{ l.level, l.scope, l.message }) catch l.message;
            row.y += w.p.block(style.in(color), row.x, row.y, .{ .room = row.w, .fit = .wrap }, text).y + 3;
        },
        .registers => for (d.report.registers) |*one| {
            const text = std.fmt.allocPrint(w.scratch(), "{s: <7} 0x{x:0>[2]}", .{ one.name, one.value, @sizeOf(usize) * 2 }) catch continue;
            w.p.textIn(style.in(t.soft), row, .left, text);
            row.y += row_h;
        },
        .plugins => for (d.report.plugins) |*one| line(w, &row, if (one.problem != null) t.warn else t.soft, "{f}", .{one}),
        .memory => {
            for (d.report.memory.rows()) |one| line(w, &row, t.soft, "{s: <18} {f}", .{ one.name, Report.Size{ .bytes = one.bytes } });
            row.y += row_h;
            if (d.report.heaps.len > 0) line(w, &row, t.soft, "Wraith's and its plugins' (now, at most, how many)", .{});
            for (d.report.heaps) |*one| line(w, &row, t.soft, "{f}", .{one});
        },
        .modules => for (d.report.modules) |*one| line(w, &row, t.soft, "{f}", .{one}),
        .environment => {
            var group: []const u8 = "";
            for (d.report.environment) |one| {
                if (!std.mem.eql(u8, group, one.group)) line(w, &row, t.dim, "{s}", .{one.group});
                group = one.group;
                line(w, &row, t.soft, "  {s}: {s}", .{ one.name, one.value });
            }
        },
    }
    inside.close(w, row.y + 8 - inside.from.y);
}

/// Draws one, wrapped, and moves `row` past it.
fn line(w: *kit.Widgets, row: *Rect, color: paint.Color, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(w.scratch(), fmt, args) catch return;
    row.y += @max(w.p.block(w.mono(12).in(color), row.x, row.y, .{ .room = row.w, .fit = .wrap }, text).y, row_h);
}

const tests = struct {
    const testing = std.testing;

    test "a window that can't be had, or is late, is left for the box" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const Fake = struct {
            var go: os.sync.Signal = .{};

            fn quick(_: *Dialog) anyerror!void {}

            fn broken(_: *Dialog) anyerror!void {
                return error.CantDraw;
            }

            fn late(_: *Dialog) anyerror!void {
                _ = go.wait(null);
            }
        };
        try testing.expect((try init(testing.allocator, a, testing.io, &Report.sample)).ready(Fake.quick, 5000));
        try testing.expect(!(try init(testing.allocator, a, testing.io, &Report.sample)).ready(Fake.broken, 5000));
        const d = try init(testing.allocator, a, testing.io, &Report.sample);
        try testing.expect(!d.ready(Fake.late, 20));
        Fake.go.set();
        _ = d.settled.wait(null);
        try testing.expectEqual(.box, d.asking.load(.acquire));
    }
};

test {
    _ = tests;
}
