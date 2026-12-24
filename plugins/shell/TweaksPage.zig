//! The Tweaks window: every tweak by plugin and group, to turn on and reorder, with what the picked one has beside them.

const std = @import("std");
const atomic = @import("lib_atomic");
const rt = @import("skry_rt_zig");
const handlers = @import("lib_view").handlers;
const Keys = @import("shared_settings").Keys;
const wraith = @import("wraith");
const Saved = @import("wraith_shell").Wraith.Shell;
const Tweaks = @import("shared_tweaks");
const Rows = @import("Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const TweaksPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("tweaks"), .title = .from("Tweaks"), .icon = .from("sliders-horizontal"), .size = .{ .width = 820, .height = 560 }, .least = .{ .width = 560, .height = 220 }, .flush = true, .order = 10 };

a: Allocator,
api: W.Api,
tweaks: Tweaks,
rows: Rows,

/// For its rows, until the next build.
row_a: Allocator = undefined,

/// Rows the player folded or unfolded.
turned: Rows.Turned = .empty,
search: []const u8 = "",
keys: Keys(Saved.TweakKeys),
only_on: bool = false,

/// The picked one.
play: Tweaks.Play,

/// The row to pick, once a command asks for its key.
seeks: u64 = 0,

/// The picked one has values the game can change, so they're looked at every frame.
has_values: atomic.Value(bool) = .init(false),

/// Which of its changes it has built.
built: atomic.Value(u32) = .init(0),

pub fn init(a: Allocator, api: W.Api) TweaksPage {
    return .{ .a = a, .api = api, .tweaks = .init(a, api.tweaks()), .rows = .{ .a = a }, .keys = .init(a), .play = .{ .a = a, .api = api } };
}

pub fn deinit(p: *TweaksPage) void {
    p.tweaks.deinit();
    p.keys.deinit();
    p.rows.deinit();
    p.turned.deinit(p.a);
    p.a.free(p.search);
    p.play.deinit();
}

/// Whether what it shows has changed. Any thread.
pub fn isStale(p: *const TweaksPage) bool {
    return p.has_values.load(.monotonic) or p.built.load(.monotonic) != p.api.tweaks().changes();
}

pub fn build(p: *TweaksPage, a: Allocator, ui: Ui.View) !void {
    p.row_a = a;
    p.keys.read(p.api);
    p.built.store(p.api.tweaks().changes(), .monotonic);
    p.tweaks.stale = true;
    p.tweaks.follow();
    const in = ui.with(.{ .spacing = 0 }).column();
    try p.bar(a, in);
    const filter: Rows.Filter = .{ .text = std.mem.trim(u8, p.search, " "), .only_on = p.only_on };
    try p.rows.build(try Rows.arranged(a, p.tweaks.all), filter, &p.turned);
    const rows = p.rows.all.items;
    const picked = p.tweaks.of(p.play.id.get());
    p.has_values.store(if (picked) |t| t.values.len > 0 else false, .monotonic);
    if (rows.len == 0) {
        const none = if (p.tweaks.all.len == 0) "No tweaks for this game yet. Plugins can add them, or make your own in the Workbench." else if (filter.text.len > 0) "No matches." else "No tweaks are on.";
        return in.with(.{ .padding = 12 }).column().with(.{ .tone = .quiet }).text(none);
    }
    const sides = in.sides(0.6);
    const keys = try a.alloc(u64, rows.len);
    const shapes = try a.alloc(Ui.Shape, rows.len);
    for (rows, keys, shapes) |row, *key, *shape| {
        key.* = row.key();
        shape.* = .{ .depth = row.depth, .folds = row.folds, .open = !p.turned.contains(row.key()), .fixed = row.what != .tweak };
    }
    const table = sides.tableOf(&[_]Ui.Column{.{ .part = 1 }}, keys, .init(p, rowOf));
    table.tree(shapes);
    table.folded(.init(p, fold));
    table.opened(.init(p, turnRow));
    table.picked(.init(p, pick));
    if (p.seeks != 0) table.show(&[_]u64{p.seeks});
    if (!filter.any()) table.dragged(.init(p, move));

    const beside = sides.scroll(0).with(.{ .padding = 12, .spacing = 8 }).column();
    const t = picked orelse return beside.with(.{ .tone = .quiet }).text("Pick a tweak to change its values and key.");
    // Text typed for one isn't for the next
    const its = beside.with(.{ .key = .from(try a.dupe(u8, t.id.slice())), .spacing = 8 }).column();
    try p.play.switchIn(a, its.with(.{ .key = .from("name") }).subject(t.title.slice()), t);
    const from = try tipOf(a, t);
    const place = if (from.len > 0) from.slice() else if (p.tweaks.of(t.parent.slice())) |g| try std.fmt.allocPrint(a, "In {s}", .{g.title.slice()}) else "";
    if (place.len > 0) _ = its.with(.{ .key = .from("about"), .size = .small }).subject(place);
    try p.play.build(a, its, t);
}

fn pick(p: *TweaksPage, all: []const u64) void {
    p.seeks = 0;
    if (all.len == 0) return;
    const row = p.at(all[@intCast(all.len - 1)]) orelse return;
    if (row.what != .plugin) p.play.show(row.tweak.id.slice());
}

/// The next key pressed is its.
fn listen(p: *TweaksPage, id: []const u8) void {
    p.seeks = Rows.keyOf(id, "");
    p.play.ask(id);
}

fn bar(p: *TweaksPage, a: Allocator, ui: Ui.View) !void {
    const tools = ui.toolbar();
    tools.with(.{ .icon = .from("power"), .enabled = p.tweaks.anyOn(), .tip = .from("Turn off every tweak") }).button("All off", .init(p, allOff));
    tools.toggle("Only show active", p.only_on, .init(p, onlyOn));
    tools.with(.{ .tip = .from("Show tweaks that are on or have a key over the game") }).toggle("Show on screen", p.api.settings().of(Saved.Overlay).get().tweaksOnScreen, .init(p, keepOnScreen));
    tools.with(.{ .grow = 1 }).search("", p.search, try handlers.searched(a, find, .{p}));
}

fn allOff(p: *TweaksPage) void {
    p.tweaks.api.allOff();
}

fn onlyOn(p: *TweaksPage, on: bool) void {
    p.only_on = on;
}

fn keepOnScreen(p: *TweaksPage, on: bool) void {
    const overlay = p.api.settings().of(Saved.Overlay);
    var now = overlay.get();
    now.tweaksOnScreen = on;
    overlay.set(now);
}

fn find(p: *TweaksPage, text: []const u8) void {
    const copy = p.a.dupe(u8, text) catch return;
    p.a.free(p.search);
    p.search = copy;
}

fn turnRow(p: *TweaksPage, key: u64) void {
    const row = p.at(key) orelse return;
    if (!row.folds) return;
    if (!p.turned.remove(key)) p.turned.put(p.a, key, {}) catch {};
}

fn fold(p: *TweaksPage, key: u64, _: bool) void {
    p.turnRow(key);
}

fn at(p: *const TweaksPage, key: u64) ?*const Rows.Row {
    for (p.rows.all.items) |*row| if (row.key() == key) return row;
    return null;
}

fn move(p: *TweaksPage, key: u64, to: u64, place: Ui.RowPlace) void {
    const moved = p.at(key) orelse return;
    const by = p.at(to) orelse return;
    if (moved.what == .tweak and by.what == .tweak) p.play.did(moved.tweak.id.slice(), p.tweaks.drop(moved.tweak, by.tweak, place == .after));
}

// Its rows

/// Till the next build, as the tweaks they're of are.
fn rowOf(p: *TweaksPage, ui: Ui.View, i: u64) void {
    if (i >= p.rows.all.items.len) return;
    const row = &p.rows.all.items[@intCast(i)];
    (switch (row.what) {
        .plugin => ui.with(.{ .grow = 1 }).row().with(.{ .size = .small }).heading(row.tweak.pluginTitle.slice()),
        .problem => ui.with(.{ .grow = 1 }).row().with(.{ .tone = .danger, .grow = 1, .cut = true }).text(row.tweak.problem.slice()),
        .tweak => p.tweakRow(ui, row.tweak),
    }) catch std.log.warn("out of memory for a tweak's row", .{});
}

fn tweakRow(p: *TweaksPage, ui: Ui.View, t: *const W.TweakInfo) !void {
    const a = p.row_a;
    const id = t.id.slice();
    const name = ui.with(.{ .grow = 1, .spacing = 8 }).row();
    switch (t.mode) {
        .once => name.with(.{ .tone = .quiet, .icon = .from("play"), .tip = .from("Run once") }).button("", try handlers.press(a, Tweaks.Play.run, .{ &p.play, id })),
        .live => name.with(.{ .tone = .quiet, .icon = .from("pencil"), .tip = .from("See and change") }).button("", try handlers.press(a, Tweaks.Play.show, .{ &p.play, id })),
        else => name.with(.{ .partly = t.isPartOn }).toggle("", t.on, try handlers.toggled(a, Tweaks.Play.turn, .{ &p.play, id })),
    }
    const tip = try tipOf(a, t);
    if (t.kind == .group) name.with(.{ .size = .small, .cut = true, .tip = tip }).heading(t.title.slice()) else name.with(.{ .cut = true, .tip = tip, .tone = if (t.state == .failed) .danger else .plain }).text(t.title.slice());
    const now: skry.String = switch (t.state) {
        .starting => .from("starting..."),
        .stopping => .from("stopping..."),
        .running => if (t.mode == .once) .from("running") else t.help,
        else => t.help,
    };
    name.with(.{ .tone = .quiet, .grow = 1, .cut = true, .tip = tip }).text(now.slice());
    const key = Tweaks.keyOf(a, p.api.input(), t);
    if (key.len > 0) name.with(.{ .tone = .quiet, .size = .small }).text(key);

    try p.play.put(a, ui, t, p.keys.now.turn.slice(), listen, p);
    ui.line();
    ui.with(.{ .enabled = p.tweaks.anyOn() }).command("All off", &.{}, .init(p, allOff));
}

/// The plugins that do one of Wraith's.
fn tipOf(a: Allocator, t: *const W.TweakInfo) error{OutOfMemory}!skry.String {
    var said: std.ArrayList(u8) = .empty;
    for (t.providers.slice(), 0..) |title, i| try said.print(a, "{s}{s}", .{ if (i == 0) "From " else ", ", title.slice() });
    return .from(said.items);
}
