//! A game: playing it, its plugins while it runs, and how it starts.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Link = @import("shared_link").Link;
const Game = @import("../model/Game.zig");
const Model = @import("../model/Model.zig");
const Play = @import("../model/Play.zig");
const Prefs = @import("../model/Prefs.zig");
const Running = @import("../model/Running.zig");
const words = @import("../model/words.zig");
const Hero = @import("Hero.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;
const Str = kit.String;

pub fn show(p: Page, ui: Ui.View) !void {
    const m = p.m;
    const g = m.game.install() orelse {
        const gone = ui.with(.{ .padding = Page.edge, .spacing = 18 }).column();
        try back(p, gone);
        return p.note(gone, "This game isn't installed anymore.");
    };
    const s = m.sessionOf(g.id.slice());
    try hero(p, ui, g, s);
    const body = ui.with(.{ .padding = Page.edge, .spacing = 20 }).flow();
    const left = body.with(.{ .width = 420, .grow = 1.6, .top = true, .spacing = 14 }).column();
    left.heading(.from("PLUGINS"));
    if (s == null) p.note(left, "Start the game with Wraith to see its plugins.") else try plugins(p, left);
    const right = body.with(.{ .width = 330, .grow = 1, .top = true, .spacing = 20 }).column();
    try details(p, right, g, s);
    try starts(p, right, g);
    try advanced(p, right, g, s);
}

fn back(p: Page, ui: Ui.View) !void {
    ui.with(.{ .size = .small }).button(.from("← LIBRARY"), try p.press(Model.go, .{ p.m, Model.Screen.library, "" }));
}

/// What it is, and playing it.
fn hero(p: Page, page: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const m = p.m;
    const id = g.id.slice();
    const all = page.with(.{ .padding = Page.edge }).column();
    const behind = try Hero.create(m.a, try m.covers.of(id, .wide));
    all.backdrop(.owned(behind, Hero.draw, Hero.drop));
    const ui = all.with(.{ .width = 680, .spacing = 14 }).column();
    try back(p, ui);

    const tags = ui.with(.{ .spacing = 8 }).flow();
    tags.with(.{ .tone = .main }).tag(if (g.added) .from("ADDED BY HAND") else try p.upper(g.store.slice()));
    try p.found(tags, .usual, g.engine.get(), g.anticheat.slice());
    if (archOf(g, s)) |arch| tags.tag(try p.upper(@tagName(arch)));
    const without = m.attachableOf(id);
    if (s != null) tags.with(.{ .tone = .main, .on = true }).tag(.from("ATTACHED")) else if (without != null) tags.tag(.from("NOT ATTACHED"));

    ui.with(.{ .size = .big }).title(try p.upper(words.nameOf(g)));
    const when = if (s) |x| try std.fmt.allocPrint(p.a, "Running, pid {d}", .{x.pid}) else if (without) |x| try std.fmt.allocPrint(p.a, "Running, pid {d}", .{x.pid}) else if (g.lastPlayed.get()) |at| try std.fmt.allocPrint(p.a, "Last played {s}", .{try words.ago(p.a, at)}) else "Never played";
    ui.with(.{ .size = .big }).text(if (g.build.optional()) |build| try p.print("{s} · build {s}", .{ when, build }) else .from(when));

    const acts = ui.with(.{ .spacing = 12 }).flow();
    const main = acts.with(.{ .size = .big, .tone = .main, .enabled = m.play.starting == null and m.running.busy == 0 });
    const waiting = if (m.play.starting) |x| if (std.mem.eql(u8, x.id, id)) x else null else null;
    if (s) |x| {
        main.button(.from("RELOAD"), try p.press(Running.enter, .{ &m.running, x.pid, m.prefs.of(id).console }));
        acts.with(.{ .size = .big, .tone = .second, .enabled = m.running.busy == 0 }).button(.from("DETACH"), try p.press(Running.takeOut, .{ &m.running, x.pid }));
    } else if (waiting) |x| {
        main.button(.from(x.what), .none);
        acts.with(.{ .size = .big }).button(.from("CANCEL"), .init(&m.play, Play.giveUp));
    } else {
        if (without != null) main.button(.from("ATTACH"), try p.press(Play.attach, .{ &m.play, id })) else main.button(.from("PLAY"), try p.press(Play.play, .{ &m.play, id }));
        if (g.added) acts.with(.{ .size = .big, .tone = .danger }).button(.from("REMOVE"), try p.press(Model.removeGame, .{ m, id }));
    }
}

fn archOf(g: *const W.Install, s: ?*const Link.Session) ?W.Arch {
    return if (s) |x| x.arch else g.arch.get();
}

fn plugins(p: Page, ui: Ui.View) !void {
    const game = &p.m.game;
    if (!game.plugins.heard) return p.note(ui, "Loading…");
    if (game.plugins.items.len == 0) return p.note(ui, "No plugins.");
    const grid = ui.with(.{ .spacing = 14 }).grid(260);
    for (game.plugins.items) |*one| {
        const card = grid.with(.{ .key = one.id, .tone = if (one.off) .plain else .main }).card();
        const head = card.row();
        head.with(.{ .grow = 1 }).heading(one.title);
        head.with(.{ .tip = try p.print("{s} {s}", .{ if (one.off) "Turn on" else "Turn off", one.title.slice() }) }).toggle(.from(""), !one.off, try p.toggled(Game.setPlugin, .{ game, one.id.slice() }));
        const tags = card.with(.{ .spacing = 6 }).flow();
        const source: struct { []const u8, Ui.Tone } = switch (one.source) {
            .dev => .{ "DEV", .warning },
            .builtin => .{ "BUILT-IN", .second },
            else => .{ "INSTALLED", .plain },
        };
        tags.with(.{ .size = .small, .tone = source[1] }).tag(try p.print("{s} · v{s}", .{ source[0], one.version.slice() }));
        tags.with(.{ .size = .small, .tone = switch (one.state) {
            .running => .main,
            .failed => .danger,
            else => .plain,
        } }).tag(try p.upper(std.enums.tagName(W.PluginState, one.state) orelse "?"));
        if (one.problem.optional()) |why| card.with(.{ .tone = .danger }).text(.from(why));
        if (one.neededBy.slice().len == 0) continue;
        var needing: std.ArrayList(u8) = .empty;
        for (one.neededBy.slice(), 0..) |id, i| try needing.print(p.a, "{s}{s}", .{ if (i > 0) ", " else "Needed by ", id.slice() });
        p.note(card, needing.items);
    }
}

fn details(p: Page, ui: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const box = p.box(ui, "DETAILS");
    const engine = p.fact(box, "ENGINE");
    if (g.engine.get()) |e| try gaveAway(p, engine, e) else engine.text(.from("Unknown"));
    const guards = p.fact(box, "ANTI-CHEAT");
    for (g.anticheat.slice()) |one| try gaveAway(p, guards, one);
    if (g.anticheat.slice().len == 0) guards.text(.from("None found"));
    p.fact(box, "ARCHITECTURE").text(.from(if (archOf(g, s)) |arch| @tagName(arch) else "Unknown"));
}

/// With the file that says so.
fn gaveAway(p: Page, ui: Ui.View, d: W.Detected) !void {
    ui.text(.from(try words.detected(p.a, d)));
    ui.with(.{ .size = .small, .tone = .quiet }).text(d.file);
}

fn starts(p: Page, ui: Ui.View, g: *const W.Install) !void {
    const box = p.box(ui, "LAUNCH");
    const exe = p.fact(box, "EXE").row();
    exe.with(.{ .size = .small, .grow = 1 }).text(.from(words.exeOf(g, p.m.prefs.of(g.id.slice()).exe) orelse "Any exe in its folder"));
    exe.with(.{ .size = .small }).button(.from("CHANGE"), try p.press(Play.askExe, .{ &p.m.play, g.id.slice() }));
    p.fact(box, "STARTED BY").with(.{ .size = .small }).text(if (g.launch.start.get()) |start| switch (start) {
        .store, .exe => |by| by,
        .none => .from("Unknown"),
    } else .from("Unknown"));
    p.fact(box, "FOLDER").with(.{ .size = .small }).text(g.dir);
    p.fact(box, "ID").with(.{ .size = .small }).text(g.id);
}

/// How Play and Reload go about it, and other ways in.
fn advanced(p: Page, ui: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const m = p.m;
    const id = g.id.slice();
    const o = m.prefs.of(id);
    const box = ui.box().with(.{ .folded = true, .spacing = 16 }).section(.from("ADVANCED"));
    p.setting(box, "Open a console with the log", o.console, if (s == null) "" else "Takes effect after a reload.", "", try p.toggled(Prefs.setConsole, .{ &m.prefs, id }));

    const start = p.fact(box, "START WITH").with(.{ .spacing = 8 }).column();
    start.choice(.from(""), .from(&[_]Str{ .from("Store"), .from("Exe"), .from("I'll start it") }), @backingInt(o.start), try p.picked(setStart, .{ &m.prefs, id }));
    p.note(start, switch (o.start) {
        .usual => "",
        .exe => "",
        .wait => "Play waits for the game to start, then attaches.",
    });
    if (o.start == .exe) start.field(.from("Arguments, like -windowed"), .from(o.args), try p.typed(Prefs.setArgs, .{ &m.prefs, id }), .none, .none);

    if (s == null and m.attachableOf(id) == null) {
        const in = p.fact(box, "ALREADY RUNNING").row();
        in.with(.{ .grow = 1, .tone = .quiet }).text(.from("Gets into the game without starting it again."));
        in.with(.{ .tone = .second, .enabled = m.play.starting == null }).button(.from("ATTACH"), try p.press(Play.attach, .{ &m.play, id }));
    }
    const beside = m.game.proxy;
    p.setting(box, "Proxy DLL", beside != null, if (beside) |one| try std.fmt.allocPrint(p.a, "{s}.dll beside the game loads Wraith on every launch.", .{@tagName(one.dll)}) else "A DLL beside the game that loads Wraith on every launch.", "", .init(&m.game, Game.setProxy));
}

fn setStart(prefs: *Prefs, id: []const u8, at: u32) void {
    prefs.setStart(id, @fromBackingInt(@intCast(at)));
}
