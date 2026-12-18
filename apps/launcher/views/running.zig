//! Games running Wraith, and getting into others.

const std = @import("std");
const kit = @import("lib_ui");
const C = @import("shared_commands").Commands;
const Model = @import("../model/Model.zig");
const Processes = @import("../model/Processes.zig");
const Play = @import("../model/Play.zig");
const Running = @import("../model/Running.zig");
const words = @import("../model/words.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, page: Ui.View) !void {
    const m = p.m;
    const r = &m.running;
    const ui, const head = p.titled(page, "RUNNING");
    const without = try m.without(p.a);
    head.with(.{ .tone = .main }).tag(try p.print("ATTACHED {d}", .{m.sessions.items.len}));
    if (without.len > 0) head.tag(try p.print("NOT ATTACHED {d}", .{without.len}));
    head.gap();
    head.toggle(.from("Open a console with the log"), m.prefs.saved.runningConsole, .init(m, setConsole));
    head.button(.from("REFRESH"), .init(m, Model.refreshRunning));

    try joined(p, p.box(ui, "ATTACHED"));
    if (without.len > 0) try others(p, p.box(ui, "NOT ATTACHED"), without);

    const ways = ui.with(.{ .spacing = 20 }).grid(380);
    const now = p.box(ways, "ATTACH TO A RUNNING GAME");
    p.note(now, "For games that aren't in your library.");
    now.with(.{ .tone = .main, .enabled = r.busy == 0 }).button(.from("PICK A PROCESS"), .init(&m.processes, Processes.show));

    const soon = p.box(ways, "WAIT FOR A GAME");
    p.note(soon, "Attaches when it starts. Enter an exe name, an exe path or a folder.");
    const watch = soon.row();
    watch.with(.{ .grow = 1 }).field(.from("game.exe, or a path"), .from(r.watch_for.items), try p.typed(Running.setWatch, .{r}), .none, .none);
    watch.with(.{ .tone = .second }).button(.from("FOLDER"), .init(r, Running.pickFolder));
    watch.with(.{ .tone = .main, .enabled = r.watching == null and isTyped(r.watch_for.items) }).button(.from("WATCH"), .init(r, Running.watch));
    if (r.watching) |w| {
        const waiting = soon.row();
        waiting.with(.{ .tone = .main, .grow = 1 }).text(try p.print("● Waiting for {s}", .{w.what}));
        waiting.with(.{ .size = .small }).button(.from("STOP"), .init(r, Running.stopWatching));
    }

    const exe = p.box(ways, "LAUNCH AN EXE");
    p.note(exe, "Starts an exe with Wraith attached.");
    const launch = exe.row();
    launch.with(.{ .grow = 1 }).field(.from("Exe path and arguments"), .from(r.exe.items), try p.typed(Running.setExe, .{r}), .none, .none);
    launch.with(.{ .tone = .second }).button(.from("BROWSE"), .init(r, Running.browse));
    launch.with(.{ .tone = .main, .enabled = r.busy == 0 and isTyped(r.exe.items) }).button(.from("LAUNCH"), .init(r, Running.launch));
}

fn isTyped(text: []const u8) bool {
    return std.mem.trim(u8, text, " ").len > 0;
}

fn setConsole(m: *Model, on: bool) void {
    m.prefs.set(.runningConsole, on);
}

// The column widths. The first and the game's share the rest
const widths = .{ .process = 150, .arch = 40, .pid = 60, .game = 180, .runtime = 90, .acts = 210 };

/// What its columns are.
fn heads(ui: Ui.View, runtime: []const u8) void {
    const top = ui.row();
    inline for (.{ "PROCESS", "ARCH", "PID", "GAME" }, .{ widths.process, widths.arch, widths.pid, widths.game }, .{ 1, 0, 0, 2 }) |name, width, grow| top.with(.{ .size = .small, .tone = .quiet, .width = width, .grow = grow }).text(.from(name));
    top.with(.{ .size = .small, .tone = .quiet, .width = widths.runtime }).text(.from(runtime));
    top.with(.{ .width = widths.acts }).text(.from(""));
}

/// Games with Wraith attached.
fn joined(p: Page, ui: Ui.View) !void {
    const m = p.m;
    if (m.sessions.items.len == 0) return p.note(ui, "Not attached to any games.");
    heads(ui, "RUNTIME");
    for (m.sessions.items) |*s| {
        const row = ui.with(.{ .key = try p.print("{d}", .{s.pid}) }).row();
        row.with(.{ .width = widths.process, .grow = 1, .tip = s.exe }).text(.from(std.fs.path.basenameWindows(s.exe.slice())));
        row.with(.{ .size = .small, .width = widths.arch }).text(.from(@tagName(s.arch)));
        row.with(.{ .size = .small, .width = widths.pid }).text(try p.print("{d}", .{s.pid}));
        const game = row.with(.{ .width = widths.game, .grow = 2, .spacing = 8 }).flow();
        game.with(.{ .size = .small }).button(.from(words.nameOf(m.gameOf(s.install.id.slice()) orelse &s.install)), try p.press(Model.open, .{ m, s.install.id.slice() }));
        try p.found(game, .small, s.install.engine.get(), &.{});
        row.with(.{ .size = .small, .tone = .main, .width = widths.runtime }).text(try p.print("● {s}", .{s.version.slice()}));
        const acts = row.with(.{ .width = widths.acts, .spacing = 8 }).row();
        acts.gap();
        acts.with(.{ .tone = .second, .enabled = m.running.busy == 0 }).button(.from("RELOAD"), try p.press(Running.reload, .{ &m.running, s.pid }));
        acts.with(.{ .enabled = m.running.busy == 0 }).button(.from("DETACH"), try p.press(Running.takeOut, .{ &m.running, s.pid }));
    }
}

/// Games without Wraith, dimmed.
fn others(p: Page, ui: Ui.View, list: []const *const C.Attachable) !void {
    const m = p.m;
    heads(ui, "");
    for (list) |x| {
        const id = x.id.slice();
        const g = m.gameOf(id).?;
        const row = ui.with(.{ .key = try p.print("{d}", .{x.pid}) }).row();
        row.with(.{ .tone = .quiet, .width = widths.process, .grow = 1, .tip = x.exe }).text(.from(std.fs.path.basenameWindows(x.exe.slice())));
        row.with(.{ .size = .small, .tone = .quiet, .width = widths.arch }).text(.from(if (g.arch.get()) |arch| @tagName(arch) else "?"));
        row.with(.{ .size = .small, .tone = .quiet, .width = widths.pid }).text(try p.print("{d}", .{x.pid}));
        const game = row.with(.{ .width = widths.game, .grow = 2, .spacing = 8 }).flow();
        game.with(.{ .size = .small }).button(.from(words.nameOf(g)), try p.press(Model.open, .{ m, id }));
        try p.found(game, .small, g.engine.get(), g.anticheat.slice());
        row.with(.{ .width = widths.runtime }).text(.from(""));
        const acts = row.with(.{ .width = widths.acts, .spacing = 8 }).row();
        acts.gap();
        acts.with(.{ .tone = .main, .enabled = m.play.starting == null }).button(.from("ATTACH"), try p.press(Play.attach, .{ &m.play, id }));
    }
}
