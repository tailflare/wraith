//! The Tweaks window: every tweak by plugin and group, to turn on, reorder, set a shortcut for and change values.

const std = @import("std");
const atomic = @import("lib_atomic");
const rt = @import("skry_rt_zig");
const handlers = @import("lib_view").handlers;
const value = @import("shared_settings").value;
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

pub const options: W.PanelOptions = .{ .key = .from("tweaks"), .title = .from("Tweaks"), .icon = .from("sliders-horizontal"), .size = .{ .width = 660, .height = 560 }, .least = .{ .width = 420, .height = 220 }, .flush = true, .order = 10 };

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

/// Why the last change failed, or empty.
problem: []const u8 = "",

/// The game's values are seen, so they're looked at every frame.
has_values: atomic.Value(bool) = .init(false),

/// Which of its changes it has built.
built: atomic.Value(u32) = .init(0),

pub fn init(a: Allocator, api: W.Api) TweaksPage {
    return .{ .a = a, .api = api, .tweaks = .init(a, api.tweaks()), .rows = .{ .a = a }, .keys = .init(a) };
}

pub fn deinit(p: *TweaksPage) void {
    p.tweaks.deinit();
    p.keys.deinit();
    p.rows.deinit();
    p.turned.deinit(p.a);
    p.a.free(p.search);
    p.a.free(p.problem);
}

/// Whether what it shows has changed. Any thread.
pub fn isStale(p: *const TweaksPage) bool {
    return p.has_values.load(.monotonic) or p.built.load(.monotonic) != p.api.tweaks().changes();
}

/// Sets the text.
fn say(p: *TweaksPage, to: *[]const u8, text: []const u8) void {
    const copy = p.a.dupe(u8, text) catch return;
    p.a.free(to.*);
    to.* = copy;
}

fn did(p: *TweaksPage, result: anyerror!void) void {
    if (result) p.say(&p.problem, "") else |err| {
        const why = rt.explanation(p.api.runtime(), err);
        p.say(&p.problem, if (why.len > 0) why else @errorName(err));
    }
}

pub fn build(p: *TweaksPage, a: Allocator, ui: Ui.View) !void {
    p.row_a = a;
    p.keys.read(p.api);
    p.built.store(p.api.tweaks().changes(), .monotonic);
    p.tweaks.stale = true;
    p.tweaks.follow();
    const in = ui.with(.{ .spacing = 0 }).column();
    try p.bar(a, in);
    if (p.problem.len > 0) in.with(.{ .padding = 10 }).column().with(.{ .tone = .danger }).text(.from(p.problem));

    const filter: Rows.Filter = .{ .text = std.mem.trim(u8, p.search, " "), .only_on = p.only_on };
    try p.rows.build(p.tweaks.all, filter, &p.turned);
    const rows = p.rows.all.items;
    const has_values = for (rows) |row| {
        if (row.what == .value) break true;
    } else false;
    p.has_values.store(has_values, .monotonic);
    if (rows.len == 0) {
        const none = if (p.tweaks.all.len == 0) "No tweaks for this game yet. Plugins can add them, or make your own in the Workbench." else if (filter.text.len > 0) "No matches." else "No tweaks are on.";
        return in.with(.{ .padding = 12 }).column().with(.{ .tone = .quiet }).text(.from(none));
    }
    const keys = try a.alloc(u64, rows.len);
    const shapes = try a.alloc(Ui.Shape, rows.len);
    for (rows, keys, shapes) |row, *key, *shape| {
        key.* = row.key();
        shape.* = .{ .depth = row.depth, .folds = row.folds, .open = if (row.what == .plugin) !p.turned.contains(row.key()) else row.what == .tweak and Rows.isOpen(row.tweak, &p.turned), .fixed = row.what != .tweak };
    }
    const table = in.tableOf(.from(&[_]Ui.Column{ .{ .part = 0.64 }, .{ .part = 0.36 } }), .from(keys), .init(p, rowOf));
    table.tree(.from(shapes));
    table.folded(.init(p, fold));
    table.opened(.init(p, turn));
    if (!filter.any()) table.dragged(.init(p, move));
}

fn bar(p: *TweaksPage, a: Allocator, ui: Ui.View) !void {
    const tools = ui.toolbar();
    tools.with(.{ .icon = .from("power"), .enabled = p.tweaks.anyOn(), .tip = .from("Turn off every tweak") }).button(.from("All off"), .init(p, allOff));
    tools.toggle(.from("Only show active"), p.only_on, .init(p, onlyOn));
    tools.with(.{ .tip = .from("Show tweaks that are on or have a key over the game") }).toggle(.from("Show on screen"), p.api.settings().of(Saved.Overlay).get().tweaksOnScreen, .init(p, keepOnScreen));
    tools.with(.{ .grow = 1 }).search(.empty, .from(p.search), try handlers.searched(a, find, .{p}));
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
    p.say(&p.search, text);
}

fn turn(p: *TweaksPage, key: u64) void {
    const row = p.at(key) orelse return;
    if (!row.folds) return;
    if (!p.turned.remove(key)) p.turned.put(p.a, key, {}) catch {};
}

fn fold(p: *TweaksPage, key: u64, _: bool) void {
    p.turn(key);
}

fn at(p: *const TweaksPage, key: u64) ?*const Rows.Row {
    for (p.rows.all.items) |*row| if (row.key() == key) return row;
    return null;
}

fn move(p: *TweaksPage, key: u64, to: u64, place: Ui.RowPlace) void {
    const moved = p.at(key) orelse return;
    const by = p.at(to) orelse return;
    if (moved.what == .tweak and by.what == .tweak) p.did(p.tweaks.drop(moved.tweak, by.tweak, place == .after));
}

// Its rows

/// Till the next build, as the tweaks they're of are.
fn rowOf(p: *TweaksPage, ui: Ui.View, i: u64) void {
    if (i >= p.rows.all.items.len) return;
    const row = &p.rows.all.items[@intCast(i)];
    (switch (row.what) {
        .plugin => ui.with(.{ .grow = 1 }).row().with(.{ .size = .small }).heading(row.tweak.pluginTitle),
        .problem => ui.with(.{ .grow = 1 }).row().with(.{ .tone = .danger, .grow = 1, .cut = true }).text(row.tweak.problem),
        .tweak => p.tweakRow(ui, row.tweak),
        .value => |v| p.valueRow(ui, row.tweak, v),
    }) catch std.log.warn("out of memory for a tweak's row", .{});
}

fn tweakRow(p: *TweaksPage, ui: Ui.View, t: *const W.TweakInfo) !void {
    const a = p.row_a;
    const flip = try handlers.toggled(a, setOn, .{ p, t });
    const runs = try handlers.press(a, run, .{ p, t });
    const name = ui.with(.{ .grow = 1, .spacing = 8 }).row();
    if (t.kind == .action) name.with(.{ .tone = .quiet, .icon = .from("play"), .tip = .from("Run once") }).button(.empty, runs) else name.with(.{ .partly = t.isPartOn }).toggle(.empty, t.on, flip);
    if (t.kind == .group) name.with(.{ .size = .small }).heading(t.title) else name.with(.{ .cut = true, .tone = if (t.state == .failed) .danger else .plain }).text(t.title);
    const now: skry.String = switch (t.state) {
        .starting => .from("starting..."),
        .stopping => .from("stopping..."),
        .running => if (t.kind == .action) .from("running") else t.help,
        else => t.help,
    };
    name.with(.{ .tone = .quiet, .grow = 1, .cut = true }).text(now);
    ui.with(.{ .grow = 1 }).chord(.empty, .from(Tweaks.keyOf(a, p.api.input(), t)), try handlers.chorded(a, setKey, .{ p, t }));

    if (t.kind == .action) ui.command(.from("Run"), p.keys.now.turn, runs) else ui.command(.from(if (t.on) "Turn off" else "Turn on"), p.keys.now.turn, try handlers.press(a, setOn, .{ p, t, !t.on }));
    ui.with(.{ .enabled = !t.isDefaultKey }).command(.from("Reset key"), .empty, try handlers.press(a, resetKey, .{ p, t }));
    ui.with(.{ .enabled = Tweaks.isChanged(t) }).command(.from("Reset values"), .empty, try handlers.press(a, reset, .{ p, t, skry.String.empty }));
    ui.line();
    ui.with(.{ .enabled = p.tweaks.anyOn() }).command(.from("All off"), .empty, .init(p, allOff));
}

fn valueRow(p: *TweaksPage, ui: Ui.View, t: *const W.TweakInfo, v: *const W.SettingInfo) !void {
    const a = p.row_a;
    ui.with(.{ .grow = 1 }).row().with(.{ .cut = true, .tip = v.help }).text(v.label);
    const use = ui.with(.{ .grow = 1, .spacing = 4 }).row();
    try value.describe(a, use.with(.{ .grow = 1 }), .empty, v, setValue, .{ p, t, v });
    if (v.isDefault) return;
    use.reset(.from("Reset"), try handlers.press(a, reset, .{ p, t, v.name }));
}

fn setOn(p: *TweaksPage, t: *const W.TweakInfo, on: bool) void {
    p.did(p.tweaks.api.setOn(t.id, on).check());
}

fn run(p: *TweaksPage, t: *const W.TweakInfo) void {
    p.did(p.tweaks.api.run(t.id).check());
}

fn setKey(p: *TweaksPage, t: *const W.TweakInfo, text: []const u8) void {
    const name = std.mem.trim(u8, text, " ");
    if (name.len == 0) return p.did(p.tweaks.api.setKey(t.id, .none).check());
    const to = p.api.input().chord(.from(name));
    if (to.get() == null) return p.say(&p.problem, "Not a valid key. Try something like Ctrl+F8.");
    p.did(p.tweaks.api.setKey(t.id, to).check());
}

fn resetKey(p: *TweaksPage, t: *const W.TweakInfo) void {
    p.did(p.tweaks.api.resetKey(t.id).check());
}

/// One of its values, or all for no name.
fn reset(p: *TweaksPage, t: *const W.TweakInfo, name: skry.String) void {
    p.did(p.tweaks.api.reset(t.id, name).check());
}

fn setValue(p: *TweaksPage, t: *const W.TweakInfo, v: *const W.SettingInfo, to: W.SettingValue) void {
    p.did(p.tweaks.api.set(t.id, v.name, to).check());
}
