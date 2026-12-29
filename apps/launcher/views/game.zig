//! A game: playing it, its plugins, and how it starts.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;
const Link = @import("shared_link").Link;
const listing = @import("shared_plugin_listing");
const Game = @import("../model/Game.zig");
const Linking = @import("../model/Linking.zig");
const Model = @import("../model/Model.zig");
const Play = @import("../model/Play.zig");
const Plugins = @import("../model/Plugins.zig");
const Prefs = @import("../model/Prefs.zig");
const Running = @import("../model/Running.zig");
const words = @import("../model/words.zig");
const Hero = @import("Hero.zig");
const Page = @import("Page.zig");
const plugins_view = @import("plugins.zig");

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
    try plugins(p, left, g);
    const right = body.with(.{ .width = 330, .grow = 1, .top = true, .spacing = 20 }).column();
    try updates(p, right);
    try details(p, right, g, s);
    try starts(p, right, g);
    try advanced(p, right, g, s);
}

fn back(p: Page, ui: Ui.View) !void {
    ui.with(.{ .size = .small }).button("← LIBRARY", try p.press(Model.go, .{ p.m, Model.Screen.library, "" }));
}

/// What it is, and playing it.
fn hero(p: Page, page: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const m = p.m;
    const id = g.id.slice();
    const all = page.with(.{ .padding = Page.edge }).column();
    const behind = try Hero.create(m.a, try m.covers.of(id, .wide), try .of(m, g));
    all.backdrop(.owned(behind, Hero.draw, Hero.drop));
    const ui = all.with(.{ .width = 680, .spacing = 14 }).column();
    try back(p, ui);

    const tags = ui.with(.{ .spacing = 8 }).flow();
    tags.with(.{ .tone = .main }).tag(if (g.added) "ADDED BY HAND" else try p.upper(g.store.slice()));
    try p.found(tags, .usual, g.engine.get(), g.anticheat.slice());
    if (archOf(g, s)) |arch| tags.tag(try p.upper(@tagName(arch)));
    const without = m.attachableOf(id);
    const entered = m.play.enteredOf(id);
    if (s != null or entered != null) tags.with(.{ .tone = .main, .on = true }).tag("ATTACHED") else if (without != null and m.play.stepOf(id) == .none) tags.tag("NOT ATTACHED");
    if (s) |x| switch (x.pluginsFrom) {
        .anywhere => {},
        .site => tags.with(.{ .tone = .warning }).tag("NO THIRD-PARTY PLUGINS"),
        .builtin => tags.with(.{ .tone = .warning }).tag("NO PLUGINS"),
        else => {},
    };

    ui.with(.{ .size = .big }).title(try p.upper(words.nameOf(g)));
    const when = if (s) |x| try std.fmt.allocPrint(p.a, "Running, pid {d}", .{x.pid}) else if (entered) |pid| try std.fmt.allocPrint(p.a, "Running, pid {d}", .{pid}) else if (without) |x| try std.fmt.allocPrint(p.a, "Running, pid {d}", .{x.pid}) else if (g.lastPlayed.get()) |at| try std.fmt.allocPrint(p.a, "Last played {s}", .{try words.ago(p.a, at)}) else "Never played";
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(p.a, when);
    if (g.build.optional()) |build| try line.print(p.a, " · build {s}", .{build});
    if (s == null) try changesSaid(p, &line);
    ui.with(.{ .size = .big }).text(line.items);

    const acts = ui.with(.{ .spacing = 12 }).flow();
    const main = acts.with(.{ .size = .big, .tone = .main, .enabled = m.canEnter() });
    const lost = m.daemon == null;
    const step = m.play.stepOf(id);
    if (lost) main.button("RECONNECTING...", .none) else if (s) |x| {
        main.button("RELOAD", try p.press(Running.enter, .{ &m.running, x.pid, m.prefs.of(id).console }));
        acts.with(.{ .size = .big, .tone = .second, .enabled = m.running.busy == 0 }).button("DETACH", try p.press(Running.takeOut, .{ &m.running, x.pid }));
    } else if (step != .none) {
        main.button(switch (step) {
            .none, .without, .starting => "STARTING...",
            .waiting => "WAITING...",
            .checking => "CHECKING PLUGINS...",
            .attaching => "ATTACHING...",
        }, .none);
        acts.with(.{ .size = .big }).button("CANCEL", .init(&m.play, Play.giveUp));
    } else if (entered != null) {
        main.button("ATTACHED", .none);
    } else {
        if (without != null) main.button("ATTACH", try p.press(Play.attach, .{ &m.play, id })) else {
            const both = acts.with(.{ .spacing = 2 }).row();
            both.with(.{ .size = .big, .tone = .main, .enabled = m.canEnter() }).button("PLAY", try p.press(Play.play, .{ &m.play, id, Link.PluginsFrom.anywhere }));
            const ways = both.with(.{ .key = .from("ways"), .size = .big, .tone = .main, .enabled = m.canEnter(), .icon = .from("chevron-down"), .tip = .from("Other ways to play") }).menu("");
            ways.with(.{ .icon = .from("shield-check") }).command("Play without third-party plugins", &.{}, try p.press(Play.play, .{ &m.play, id, Link.PluginsFrom.site }));
            ways.with(.{ .icon = .from("unplug") }).command("Play without plugins", &.{}, try p.press(Play.play, .{ &m.play, id, Link.PluginsFrom.builtin }));
            ways.with(.{ .icon = .from("gamepad-2") }).command("Play without Wraith", &.{}, try p.press(Play.playWithout, .{ &m.play, id }));
        }
        if (g.added) acts.with(.{ .size = .big, .tone = .danger }).button("REMOVE", try p.press(Model.removeGame, .{ m, id }));
    }
}

fn archOf(g: *const W.Install, s: ?*const Link.Session) ?W.Arch {
    return if (s) |x| x.arch else g.arch.get();
}

/// One of the game's plugins, from what's running or what would.
const Row = struct {
    id: []const u8,
    title: []const u8,
    version: []const u8,
    on: bool,
    kind: Kind,
    summary: ?[]const u8 = null,
    problem: ?[]const u8 = null,
    state: ?W.PluginState = null,
    replaces: ?W.PluginSource = null,

    /// The titles of those that stop with it.
    needed_by: []const []const u8 = &.{},

    /// For this game, as it's picked.
    fits: bool = true,

    const Kind = enum { installed, by_hand, dev, builtin, essential };

    /// Turning it off asks first.
    fn warned(r: Row) bool {
        return r.kind == .builtin or r.kind == .essential or r.needed_by.len > 0;
    }
};

fn rowsOf(p: Page) ![]const Row {
    const rows = try unsortedRows(p);
    std.mem.sort(Row, rows, p.m.game.listed.items, struct {
        fn less(all: []const W.PluginListing, x: Row, y: Row) bool {
            return listing.rankIn(all, x.id) < listing.rankIn(all, y.id);
        }
    }.less);
    return rows;
}

fn unsortedRows(p: Page) ![]Row {
    const game = &p.m.game;
    var out: std.ArrayList(Row) = .empty;
    if (game.pid != 0 and game.plugins.heard) {
        for (game.plugins.items) |*one| {
            const l = listing.find(game.listed.items, one.id.slice());
            var by: std.ArrayList([]const u8) = .empty;
            for (one.neededBy.slice()) |id| try by.append(p.a, for (game.plugins.items) |*x| {
                if (std.mem.eql(u8, x.id.slice(), id.slice())) break x.title.slice();
            } else id.slice());
            try out.append(p.a, .{
                .id = one.id.slice(),
                .title = one.title.slice(),
                .version = one.version.slice(),
                .on = !one.off,
                .kind = switch (one.source) {
                    .dev => .dev,
                    .builtin => .builtin,
                    else => if (l != null and l.?.essential) .essential else if (l != null and l.?.byHand) .by_hand else .installed,
                },
                .summary = if (l) |x| x.manifest.plugin.summary.optional() else null,
                .problem = one.problem.optional(),
                .state = one.state,
                .replaces = one.replaces.get(),
                .needed_by = by.items,
                .fits = one.fits,
            });
        }
        return out.items;
    }
    for (game.listed.items) |*one| {
        if (one.installed.optional() == null) continue;
        try out.append(p.a, .{
            .id = one.id.slice(),
            .title = one.manifest.plugin.title.slice(),
            .version = one.installed.optional().?,
            .on = !one.off,
            .kind = if (one.builtin) .builtin else if (one.essential) .essential else if (one.byHand) .by_hand else .installed,
            .summary = one.manifest.plugin.summary.optional(),
            .problem = if (one.disabled.optional()) |why| try std.fmt.allocPrint(p.a, "Turned off where it's from: {s}", .{why}) else if (one.supersededBy.optional()) |by| try std.fmt.allocPrint(p.a, "{s} runs in its place", .{by}) else listing.otherWraith(one),
            .needed_by = try titlesOf(p, game, one.neededBy.slice()),
        });
    }
    return out.items;
}

/// The titles of the installed plugins `ids` names.
fn titlesOf(p: Page, game: *const Game, ids: []const skry.String) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (ids) |id| if (listing.find(game.listed.items, id.slice())) |l| if (l.installed.optional() != null) try out.append(p.a, l.manifest.plugin.title.slice());
    return out.items;
}

fn plugins(p: Page, ui: Ui.View, g: *const W.Install) !void {
    const game = &p.m.game;
    const top = ui.with(.{ .spacing = 14 }).row();
    top.with(.{ .grow = 1 }).heading("PLUGINS IN THIS GAME");
    if (game.pid != 0) top.with(.{ .size = .small }).button("RELOAD PLUGINS", try p.press(Game.reloadPlugins, .{ game, "" }));
    if (!game.listed.heard and !game.plugins.heard) return p.note(ui, "Loading...");
    const rows = try rowsOf(p);
    var mine: usize = 0;
    // Built-ins that are off show with the rest, so they're found again
    for (rows) |r| if (r.fits and (r.kind != .builtin or !r.on)) {
        try row(p, ui, r);
        mine += 1;
    };
    if (mine == 0) kit.parts.empty(ui, "No plugins installed for this game.", .part, .color).button("FIND PLUGINS", try p.press(Model.go, .{ p.m, Model.Screen.plugins, "" }));

    var more: std.ArrayList(*const W.PluginListing) = .empty;
    for (game.listed.items) |*l| if (l.installed.optional() == null and !l.builtin and l.supersededBy.optional() == null) try more.append(p.a, l);
    if (more.items.len > 0) {
        const head = ui.with(.{ .spacing = 14 }).row();
        head.with(.{ .grow = 1 }).heading(try p.print("MORE FOR {s}", .{try p.upper(words.nameOf(g))}));
        head.with(.{ .size = .small }).button("ALL PLUGINS", try p.press(Model.go, .{ p.m, Model.Screen.plugins, "" }));
        for (more.items) |l| {
            const id = try p.a.dupe(u8, l.id.slice());
            const c = ui.with(.{ .key = l.id }).card().with(.{ .spacing = 14 }).row();
            const about = c.with(.{ .grow = 1, .spacing = 2 }).column();
            about.heading(try p.print("{s} {s}", .{ l.manifest.plugin.title.slice(), l.manifest.plugin.version.slice() }));
            if (l.manifest.plugin.summary.optional()) |summary| p.note(about, summary);
            if (p.m.plugins.isBusy(id)) c.with(.{ .size = .small, .tone = .main }).text("WORKING...") else c.with(.{ .tone = .main }).button("INSTALL", try p.press(Plugins.install, .{ &p.m.plugins, id }));
        }
    }

    var others: usize = 0;
    for (rows) |r| others += @intFromBool(!r.fits);
    if (others > 0) {
        const fold = ui.with(.{ .folded = true, .spacing = 10 }).section("FOR OTHER GAMES");
        for (rows) |r| if (!r.fits) try row(p, fold, r);
    }

    // Last, as they're rarely turned off
    var builtins: usize = 0;
    for (rows) |r| builtins += @intFromBool(r.kind == .builtin and r.on);
    if (builtins > 0) {
        const fold = ui.with(.{ .folded = true, .spacing = 10 }).section("BUILT-INS");
        for (rows) |r| if (r.kind == .builtin and r.on) try row(p, fold, r);
    }
}

fn row(p: Page, ui: Ui.View, r: Row) !void {
    const game = &p.m.game;
    const id = try p.a.dupe(u8, r.id);
    const c = ui.with(.{ .key = .from(r.id), .tone = if (r.on) .main else .plain, .spacing = 6 }).card();
    const head = c.with(.{ .spacing = 10 }).row();
    head.with(.{ .grow = 1 }).heading(r.title);
    const tags = head.with(.{ .spacing = 6 }).flow();
    tags.with(.{ .size = .small }).tag(r.version);
    if (listing.find(game.listed.items, r.id)) |l| if (listing.hasUpdate(l) and !l.off) tags.with(.{ .size = .small, .tone = .main, .on = true }).tag(try p.print("UPDATE {s}", .{l.manifest.plugin.version.slice()}));
    switch (r.kind) {
        .dev => {
            tags.with(.{ .size = .small, .tone = .warning }).tag("DEV FOLDER");
            if (r.replaces) |was| tags.with(.{ .size = .small, .tone = .second }).tag(if (was == .builtin) "REPLACES BUILT-IN" else "REPLACES INSTALLED");
        },
        .by_hand => tags.with(.{ .size = .small }).tag("BY HAND"),
        .essential => tags.with(.{ .size = .small, .tone = .warning }).tag("ESSENTIAL"),
        else => {},
    }
    if (r.state) |state| if (state != .running and r.on) tags.with(.{ .size = .small, .tone = if (state == .failed) .danger else .plain }).tag(try p.upper(std.enums.tagName(W.PluginState, state) orelse "?"));
    if (r.kind == .dev and r.state != null and r.on) head.with(.{ .size = .small, .tip = .from(try p.print("Start {s} again from its newest files", .{r.title})) }).button("RELOAD", try p.press(Game.reloadPlugins, .{ game, id }));
    const warning = std.mem.eql(u8, game.warning.items, r.id);
    const tip = try p.print("{s} {s}", .{ if (r.on) "Turn off" else "Turn on", r.title });
    if ((r.kind == .builtin or r.kind == .essential) and r.on) {
        head.with(.{ .size = .small, .tone = .danger, .on = warning }).button("TURN OFF...", try p.press(Game.warn, .{ game, id }));
    } else if (r.warned() and r.on) {
        head.with(.{ .tip = .from(tip) }).toggle("", true, try p.toggled(askOff, .{ game, id }));
    } else head.with(.{ .tip = .from(tip) }).toggle("", r.on, try p.toggled(Game.setPlugin, .{ game, id }));
    if (r.problem) |why| c.with(.{ .tone = .danger }).text(why) else if (r.summary) |summary| p.note(c, summary);
    // From the list of every game's, so it names those for other games that go with it
    if (r.kind == .installed) if (p.m.plugins.listingOf(r.id)) |l| {
        if (p.m.plugins.isBusy(id)) {
            c.with(.{ .size = .small, .tone = .main }).text("WORKING...");
        } else {
            const foot = c.with(.{ .spacing = 10 }).row();
            foot.gap();
            try plugins_view.uninstallButton(p, foot, l);
            try plugins_view.uninstallWarning(p, c, l);
        }
    };
    if (!warning) return;

    var said: std.ArrayList(u8) = .empty;
    try said.print(p.a, "{s} {s} in this game. Turn it off only if it causes trouble.", .{ switch (r.kind) {
        .essential => "Wraith needs",
        .builtin => "Wraith comes with",
        else => "Other plugins need",
    }, r.title });
    for (r.needed_by, 0..) |name, i| try said.print(p.a, "{s}{s}", .{ if (i == 0) " " else if (i + 1 == r.needed_by.len) " and " else ", ", name });
    if (r.needed_by.len > 0) try said.appendSlice(p.a, if (r.needed_by.len == 1) " needs it, so it stops too." else " need it, so they stop too.");
    const box = c.with(.{ .tone = .warning, .spacing = 10 }).card();
    box.text(said.items);
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .danger }).button("TURN OFF ANYWAY", try p.press(Game.setPlugin, .{ game, id, false }));
    acts.button("KEEP IT ON", .init(game, Game.unwarn));
}

fn askOff(game: *Game, id: []const u8, on: bool) void {
    if (on) return;
    game.warn(id);
}

/// What's installed or updated as the game starts.
fn updates(p: Page, ui: Ui.View) !void {
    var any = false;
    for (p.m.game.listed.items) |*l| any = any or startsWith(l);
    if (!any) return;
    const box = p.box(ui, "WHEN YOU PLAY");
    for (p.m.game.listed.items) |*l| if (startsWith(l)) {
        const line = box.row();
        line.with(.{ .grow = 1 }).text(l.manifest.plugin.title.slice());
        const version = l.manifest.plugin.version.slice();
        line.with(.{ .size = .small, .tone = .main }).text(if (l.installed.optional()) |was| try p.print("{s} → {s}", .{ was, version }) else try p.print("Installs {s}", .{version}));
    };
}

/// Like " · 1 to install, 2 updates when you play".
fn changesSaid(p: Page, out: *std.ArrayList(u8)) !void {
    var installs: usize = 0;
    var updated: usize = 0;
    for (p.m.game.listed.items) |*l| if (startsWith(l)) {
        if (l.installed.optional() == null) installs += 1 else updated += 1;
    };
    if (installs + updated == 0) return;
    try out.appendSlice(p.a, " · ");
    if (installs > 0) try out.print(p.a, "{d} to install", .{installs});
    if (installs > 0 and updated > 0) try out.appendSlice(p.a, ", ");
    if (updated > 0) try out.print(p.a, "{d} {s}", .{ updated, if (updated == 1) "update" else "updates" });
    try out.appendSlice(p.a, " when you play");
}

/// An essential that isn't installed, or an update to one that's on.
fn startsWith(l: *const W.PluginListing) bool {
    return (l.essential and l.installed.optional() == null and l.supersededBy.optional() == null) or (listing.hasUpdate(l) and !l.off);
}

fn details(p: Page, ui: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const box = p.box(ui, "DETAILS");
    const engine = p.fact(box, "ENGINE");
    if (g.engine.get()) |e| {
        const said = try words.detected(p.a, e);
        if (e.file.optional()) |file| try gaveAway(p, engine, said, file) else engine.text(said);
    } else engine.text("Unknown");
    // Those from a store are known by its id
    if (g.added) {
        const which = p.fact(box, "GAME ON WRAITH.IO").row();
        which.with(.{ .size = .small, .grow = 1 }).text(g.game.optional() orelse "Not picked");
        which.with(.{ .size = .small }).button(if (g.game.optional() == null) "PICK" else "CHANGE", try p.press(Linking.show, .{ &p.m.linking, g.id.slice() }));
    }
    const guards = p.fact(box, "ANTI-CHEAT");
    for (g.anticheat.slice()) |one| try gaveAway(p, guards, one.label.slice(), one.file.slice());
    if (g.anticheat.slice().len == 0) guards.text("None found");
    p.fact(box, "ARCHITECTURE").text(if (archOf(g, s)) |arch| @tagName(arch) else "Unknown");
}

/// With the file that says so.
fn gaveAway(_: Page, ui: Ui.View, what: []const u8, file: []const u8) !void {
    ui.text(what);
    ui.with(.{ .size = .small, .tone = .quiet }).text(file);
}

fn starts(p: Page, ui: Ui.View, g: *const W.Install) !void {
    const box = p.box(ui, "LAUNCH");
    const exe = p.fact(box, "EXE").row();
    exe.with(.{ .size = .small, .grow = 1 }).text(words.exeOf(g, p.m.prefs.of(g.id.slice()).exe) orelse "Any exe in its folder");
    exe.with(.{ .size = .small }).button("CHANGE", try p.press(Play.askExe, .{ &p.m.play, g.id.slice() }));
    p.fact(box, "STARTED BY").with(.{ .size = .small }).text(if (g.launch.start.get()) |start| switch (start) {
        .store, .exe => |by| by.slice(),
        .none => "Unknown",
    } else "Unknown");
    p.fact(box, "FOLDER").with(.{ .size = .small }).text(g.dir.slice());
    p.fact(box, "ID").with(.{ .size = .small }).text(g.id.slice());
}

/// How Play and Reload go about it, and other ways in.
fn advanced(p: Page, ui: Ui.View, g: *const W.Install, s: ?*const Link.Session) !void {
    const m = p.m;
    const id = g.id.slice();
    const o = m.prefs.of(id);
    const box = ui.box().with(.{ .folded = true, .spacing = 16 }).section("ADVANCED");
    p.setting(box, "Open a console with the log", o.console, if (s == null) "" else "Takes effect after a reload.", "", try p.toggled(Prefs.setConsole, .{ &m.prefs, id }));

    const start = p.fact(box, "START WITH").with(.{ .spacing = 8 }).column();
    start.choice("", &[_]Str{ .from("Store"), .from("Exe"), .from("I'll start it") }, @backingInt(o.start), try p.picked(setStart, .{ &m.prefs, id }));
    p.note(start, switch (o.start) {
        .usual => "",
        .exe => "",
        .wait => "Play waits for the game to start, then attaches.",
    });
    if (o.start == .exe) start.field("Arguments, like -windowed", o.args, try p.typed(Prefs.setArgs, .{ &m.prefs, id }), .none, .none);

    if (s == null and m.attachableOf(id) == null) {
        const in = p.fact(box, "ALREADY RUNNING").row();
        in.with(.{ .grow = 1, .tone = .quiet }).text("Attach without restarting the game.");
        in.with(.{ .tone = .second, .enabled = m.canEnter() }).button("ATTACH", try p.press(Play.attach, .{ &m.play, id }));
    }
    const by = p.fact(box, "PROXY DLL").with(.{ .spacing = 8 }).column();
    const use = m.game.proxyUse();
    by.choice("", &[_]Str{ .from("Off"), .from("While playing"), .from("Always") }, @backingInt(use), try p.picked(useProxy, .{&m.game}));
    p.note(by, switch (use) {
        .never => "A DLL beside the game that loads Wraith, for games that keep it out as they start.",
        .playing => "A DLL beside the game loads Wraith when you press Play, and goes after the game closes.",
        .always => try std.fmt.allocPrint(p.a, "{s}.dll beside the game loads Wraith however it's started.", .{@tagName(m.game.proxy.?.dll)}),
    });
}

fn useProxy(game: *Game, at: u32) void {
    game.useProxy(@fromBackingInt(@intCast(at)));
}

fn setStart(prefs: *Prefs, id: []const u8, at: u32) void {
    prefs.setStart(id, @fromBackingInt(@intCast(at)));
}
