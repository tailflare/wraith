//! The settings UI: a tree of plugins and their sections on the left with the selected one's settings, or every key. Can also show one plugin.

const std = @import("std");
const copied = @import("lib_memory").copied;
const view = @import("lib_view");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
pub const value = @import("value.zig");
pub const Keys = @import("Keys.zig").Keys;
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const handlers = view.handlers;

const log = std.log.scoped(.settings);

const Settings = @This();

const names_wide = 210;

a: Allocator,
api: W.Api,

/// Only shows this plugin, which must have settings.
only: ?[]const u8 = null,

/// Memory that lasts until the next build.
arena: std.heap.ArenaAllocator,

/// Whose are shown, the first's while it's null or gone.
plugin: ?[]const u8 = null,

/// The only one of its sections that's shown, by label. All are if it's null or gone.
section: ?[]const u8 = null,

/// The tree's rows in `arena`, and the plugins that are unfolded in it.
rows: []const Row = &.{},
open: std.hash_map.Auto(u64, void) = .empty,
all_keys: bool = false,

/// The setting that's getting another key, by id, and any invalid key that was typed.
adding: ?u64 = null,
wrong: ?u64 = null,

pub fn init(a: Allocator, api: W.Api, only: ?[]const u8) Settings {
    return .{ .a = a, .api = api, .only = only, .arena = .init(a) };
}

/// Once nothing it built is used.
pub fn deinit(s: *Settings) void {
    s.arena.deinit();
    if (s.plugin) |p| s.a.free(p);
    if (s.section) |x| s.a.free(x);
    s.open.deinit(s.a);
}

pub fn build(s: *Settings, ui: Ui.View) void {
    _ = s.arena.reset(.retain_capacity);
    s.tryBuild(s.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn tryBuild(s: *Settings, a: Allocator, ui: Ui.View) !void {
    const all = try arranged(a, try copied(a, s.api.settings().list()));
    if (all.len == 0) return ui.with(.{ .tone = .quiet }).text("No settings. Running plugins have none.");
    if (s.only != null) return page(s, a, ui, all);
    const in = ui.with(.{ .spacing = 16 }).row();
    try names(s, a, in.with(.{ .width = names_wide }).column(), all);
    // One panel each, so it remembers its scrolling and what's folded
    const key = if (s.all_keys) "all keys" else try std.fmt.allocPrint(a, "{s}/{s}", .{ pickedIn(s, all), sectionIn(s, all) orelse "" });
    try page(s, a, in.with(.{ .key = .from(key), .grow = 1 }).scroll(0), all);
}

/// Shows a plugin's settings, one section of them, or every key.
fn pick(s: *Settings, keys: []const u64) void {
    const row = s.rowAt((if (keys.len > 0) keys[keys.len - 1] else return)) orelse return;
    s.show(row.plugin, row.section) catch return;
    s.all_keys = row.plugin.len == 0;
    s.adding = null;
    s.wrong = null;
}

fn show(s: *Settings, plugin: []const u8, section: ?[]const u8) !void {
    if (plugin.len == 0) return;
    const one = try s.a.dupe(u8, plugin);
    errdefer s.a.free(one);
    const other = if (section) |x| try s.a.dupe(u8, x) else null;
    if (s.plugin) |was| s.a.free(was);
    if (s.section) |was| s.a.free(was);
    s.plugin = one;
    s.section = other;
}

/// A copy of one setting, for its handlers.
const At = struct {
    name: W.SettingName,

    fn of(a: Allocator, g: *const W.SettingGroup, i: *const W.SettingInfo) !At {
        return .{ .name = .{ .plugin = try copy(a, g.plugin), .group = try copy(a, g.name), .setting = try copy(a, i.name) } };
    }

    fn copy(a: Allocator, s: skry.String) !skry.String {
        return .from(try a.dupe(u8, s.slice()));
    }
};

fn idOf(g: *const W.SettingGroup, i: *const W.SettingInfo) u64 {
    var h: std.hash.Wyhash = .init(0);
    for ([_]skry.String{ g.plugin, g.name, i.name }) |s| {
        h.update(s.slice());
        h.update(&.{0});
    }
    return h.final();
}

/// Whose page it's on. The shell's are on Wraith's, as a player doesn't know they're apart.
fn whose(g: *const W.SettingGroup) []const u8 {
    const id = g.plugin.slice();
    return if (std.mem.eql(u8, id, "wraith.shell")) "wraith" else id;
}

/// Wraith's page first, then the others as they came, each with its groups by their order.
fn arranged(a: Allocator, all: []const W.SettingGroup) ![]const W.SettingGroup {
    var out: std.ArrayList(W.SettingGroup) = try .initCapacity(a, all.len);
    for (all) |g| {
        if (!std.mem.eql(u8, whose(&g), g.plugin.slice())) continue;
        out.appendAssumeCapacity(g);
    }
    for (all) |g| {
        const on = whose(&g);
        if (std.mem.eql(u8, on, g.plugin.slice())) continue;
        var at = out.items.len;
        while (at > 0 and !std.mem.eql(u8, whose(&out.items[at - 1]), on)) at -= 1;
        var moved = g;
        moved.pluginTitle = .from("Wraith");
        out.insertAssumeCapacity(if (at == 0) out.items.len else at, moved);
    }
    std.mem.sort(W.SettingGroup, out.items, {}, struct {
        fn before(_: void, x: W.SettingGroup, y: W.SettingGroup) bool {
            return isWraiths(&x) and !isWraiths(&y);
        }

        fn isWraiths(g: *const W.SettingGroup) bool {
            return std.mem.eql(u8, whose(g), "wraith");
        }
    }.before);
    // The shell's are among Wraith's
    var from: usize = 0;
    for (0..out.items.len) |i| {
        if (i + 1 < out.items.len and std.mem.eql(u8, whose(&out.items[i]), whose(&out.items[i + 1]))) continue;
        std.mem.sort(W.SettingGroup, out.items[from .. i + 1], {}, struct {
            fn before(_: void, x: W.SettingGroup, y: W.SettingGroup) bool {
                return x.order < y.order;
            }
        }.before);
        from = i + 1;
    }
    return out.items;
}

/// The selected plugin, or the first.
fn pickedIn(s: *const Settings, all: []const W.SettingGroup) []const u8 {
    if (s.only orelse s.plugin) |p| for (all) |*g| if (std.mem.eql(u8, whose(g), p)) return p;
    return if (all.len > 0) whose(&all[0]) else "";
}

/// The selected section, if its plugin still has it.
fn sectionIn(s: *const Settings, all: []const W.SettingGroup) ?[]const u8 {
    const picked = pickedIn(s, all);
    const label = s.section orelse return null;
    for (all) |*g| if (std.mem.eql(u8, whose(g), picked) and std.mem.eql(u8, g.label.slice(), label)) return label;
    return null;
}

/// A plugin in the tree, a section of one, or every key, whose plugin is empty.
const Row = struct {
    plugin: []const u8,
    section: ?[]const u8 = null,
    label: []const u8,
    folds: bool = false,

    fn key(r: *const Row) u64 {
        return keyOf(r.plugin, r.section);
    }
};

fn keyOf(plugin: []const u8, section: ?[]const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(plugin);
    if (section) |x| {
        h.update(&.{0});
        h.update(x);
    }
    return h.final();
}

/// Every plugin with the sections of those that are open, then every key. Copies in `a`.
fn rowsOf(a: Allocator, all: []const W.SettingGroup, open: *const std.hash_map.Auto(u64, void)) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    var plugin: usize = 0;
    for (all, 0..) |*g, i| {
        if (i == 0 or !std.mem.eql(u8, whose(&all[i - 1]), whose(g))) {
            plugin = out.items.len;
            try out.append(a, .{ .plugin = try a.dupe(u8, whose(g)), .label = try a.dupe(u8, g.pluginTitle.slice()) });
        } else if (!sameLabel(all[0..i], g)) out.items[plugin].folds = true;
    }
    var i: usize = 0;
    while (i < out.items.len) : (i += 1) {
        const row = out.items[i];
        if (!row.folds or !open.contains(row.key())) continue;
        for (all, 0..) |*g, n| {
            if (!std.mem.eql(u8, whose(g), row.plugin) or sameLabel(all[0..n], g)) continue;
            i += 1;
            const label = try a.dupe(u8, g.label.slice());
            try out.insert(a, i, .{ .plugin = row.plugin, .section = label, .label = label });
        }
    }
    try out.append(a, .{ .plugin = "", .label = "All keys" });
    return out.items;
}

fn rowAt(s: *const Settings, key: u64) ?*const Row {
    for (s.rows) |*row| if (row.key() == key) return row;
    return null;
}

fn names(s: *Settings, a: Allocator, ui: Ui.View, all: []const W.SettingGroup) !void {
    s.rows = try rowsOf(a, all, &s.open);
    const keys = try a.alloc(u64, s.rows.len);
    const shapes = try a.alloc(Ui.Shape, s.rows.len);
    for (s.rows, keys, shapes) |*row, *key, *shape| {
        key.* = row.key();
        shape.* = .{ .depth = @intFromBool(row.section != null), .folds = row.folds, .open = s.open.contains(row.key()) };
    }
    const picked = pickedIn(s, all);
    const t = ui.with(.{ .key = .from("names") }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, keys, .init(s, nameRow));
    t.tree(shapes);
    t.picks(&[_]u64{if (s.all_keys) keyOf("", null) else keyOf(picked, sectionIn(s, all))});
    if (!s.all_keys and sectionIn(s, all) != null) t.lit(&[_]u64{keyOf(picked, null)});
    t.picked(.init(s, pick));
    t.opened(.init(s, turn));
    t.folded(.init(s, fold));
}

fn nameRow(s: *Settings, ui: Ui.View, i: u64) void {
    if (i >= s.rows.len) return;
    const row = &s.rows[@intCast(i)];
    ui.with(.{ .grow = 1, .cut = true, .icon = .from(if (row.plugin.len == 0) "keyboard" else "") }).text(row.label);
}

fn turn(s: *Settings, key: u64) void {
    if ((s.rowAt(key) orelse return).folds) s.fold(key, !s.open.contains(key));
}

fn fold(s: *Settings, key: u64, open: bool) void {
    if (open) s.open.put(s.a, key, {}) catch {} else _ = s.open.remove(key);
}

fn page(s: *Settings, a: Allocator, ui: Ui.View, all: []const W.SettingGroup) !void {
    const keys = try keysOf(a, all);
    if (s.all_keys) return allKeys(s, a, ui.with(.{ .spacing = 14 }).column(), keys);
    const picked = pickedIn(s, all);
    const only = if (s.only == null) sectionIn(s, all) else null;
    const in = ui.with(.{ .spacing = 14 }).column();
    for (all, 0..) |*first, n| {
        if (only) |label| if (!std.mem.eql(u8, first.label.slice(), label)) continue;
        if (!std.mem.eql(u8, whose(first), picked) or sameLabel(all[0..n], first)) continue;
        const part = in.with(.{ .key = first.name, .spacing = 8 }).section(first.label.slice());
        for (all[n..]) |*g| if (sameLabel(&.{first.*}, g)) try groupRows(s, a, part, g, keys);
    }
}

/// Whether one of `some` is on the same page with the same label, so they're one section.
fn sameLabel(some: []const W.SettingGroup, g: *const W.SettingGroup) bool {
    for (some) |*x| if (std.mem.eql(u8, whose(x), whose(g)) and std.mem.eql(u8, x.label.slice(), g.label.slice())) return true;
    return false;
}

fn groupRows(s: *Settings, a: Allocator, part: Ui.View, g: *const W.SettingGroup, keys: []const Key) !void {
    if (g.help.len > 0) part.with(.{ .tone = .quiet }).text(g.help.slice());
    for (g.settings.slice()) |*i| {
        const id = try std.fmt.allocPrint(a, "{s}.{s}", .{ g.name.slice(), i.name.slice() });
        const can = i.disabled.len == 0;
        const row = part.with(.{ .key = .from(id), .spacing = 8, .enabled = can }).row();
        if (!can) part.with(.{ .key = .from(try std.fmt.allocPrint(a, "{s} why", .{id})), .tone = .quiet, .size = .small }).text(i.disabled.slice());
        if (i.value.get().? == .keys) try keyRow(s, a, row, g, i, i.label, keys) else try value.describe(a, row.with(.{ .grow = 1, .tip = i.help }).column(), i.label, i, setValue, .{ s, try At.of(a, g, i) });
        try value.browse(a, s.a, row, s.api, id, i, setPath, .{ s.api, try At.of(a, g, i) });
        try after(s, a, row, g, i);
    }
    if (std.mem.eql(u8, g.name.slice(), "Wraith.OverlaySettings"))
        part.with(.{ .key = .from("windows"), .tip = .from("Studio, the workbench and every other window go back to how they first were, in every game") }).button("Put all windows back", .init(s, putWindowsBack));
}

fn putWindowsBack(s: *Settings) void {
    s.api.overlay().putWindowsBack();
}

/// Puts it back, and where it's saved.
fn after(s: *Settings, a: Allocator, row: Ui.View, g: *const W.SettingGroup, i: *const W.SettingInfo) !void {
    const at: At = try .of(a, g, i);
    row.with(.{ .key = .from("reset"), .size = .small, .icon = .from("undo-2"), .tip = .from("Reset"), .enabled = !i.isDefault })
        .button("", try handlers.press(a, reset, .{ s, at }));
    const game = i.scope == .game;
    row.with(.{
        .key = .from("scope"),
        .size = .small,
        .on = game,
        .icon = .from(if (game) "gamepad-2" else "globe"),
        .tip = .from(if (game) "Only for this game. Click to use for every game." else "For every game. Click to use only for this one."),
    }).button("", try handlers.press(a, setScope, .{ s, at, @as(W.SettingScope, if (game) .global else .game) }));
}

// Keys

const Key = struct {
    group: *const W.SettingGroup,
    info: *const W.SettingInfo,
    chords: []const Ui.Chord,
};

fn keysOf(a: Allocator, all: []const W.SettingGroup) ![]const Key {
    var out: std.ArrayList(Key) = .empty;
    for (all) |*g| for (g.settings.slice()) |*i| switch (i.value.get().?) {
        .keys => |k| try out.append(a, .{ .group = g, .info = i, .chords = k.slice() }),
        else => {},
    };
    return out.items;
}

/// Every plugin's keys, grouped by plugin.
fn allKeys(s: *Settings, a: Allocator, ui: Ui.View, keys: []const Key) !void {
    if (keys.len == 0) return ui.with(.{ .tone = .quiet }).text("No keys. Running plugins have none.");
    var part: Ui.View = .none;
    for (keys, 0..) |k, n| {
        if (n == 0 or !std.mem.eql(u8, whose(keys[n - 1].group), whose(k.group))) part = ui.with(.{ .key = .from(whose(k.group)), .spacing = 8 }).section(k.group.pluginTitle.slice());
        const id = try std.fmt.allocPrint(a, "{s}.{s}", .{ k.group.name.slice(), k.info.name.slice() });
        const row = part.with(.{ .key = .from(id), .spacing = 8 }).row();
        try keyRow(s, a, row, k.group, k.info, k.info.label, keys);
        try after(s, a, row, k.group, k.info);
    }
}

/// Each of its keys, with one more to add another.
fn keyRow(s: *Settings, a: Allocator, row: Ui.View, g: *const W.SettingGroup, i: *const W.SettingInfo, label: skry.String, keys: []const Key) !void {
    const id = idOf(g, i);
    const now = i.value.get().?.keys.slice();
    const about = row.with(.{ .grow = 1, .spacing = 2, .tip = i.help }).column();
    about.text(label.slice());
    const others = try clashes(a, keys, g, i);
    if (others.len > 0) about.with(.{ .tone = .warning, .size = .small, .tip = .from("Pressing it triggers all of these.") }).text(try std.fmt.allocPrint(a, "Also used by {s}", .{others}));
    if (s.wrong == id) about.with(.{ .tone = .danger, .size = .small }).text("Not a valid key. Try something like Ctrl+F8.");
    const at = try At.of(a, g, i);
    const chords = row.with(.{ .key = .from("keys"), .spacing = 4 }).row();
    for (now, 0..) |c, n| {
        const text = try a.dupe(u8, s.api.input().chordText(c));
        chords.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{n})) }).chord("", text, try handlers.chorded(a, setKey, .{ s, at, id, n }));
    }
    const adding = s.adding == id;
    if (adding or now.len == 0) return chords.with(.{ .key = .from("add"), .on = adding }).chord("", "", try handlers.chorded(a, setKey, .{ s, at, id, now.len }));
    chords.with(.{ .key = .from("more"), .size = .small, .icon = .from("plus"), .tip = .from("Add another key") })
        .button("", try handlers.press(a, addKey, .{ s, id }));
}

fn addKey(s: *Settings, id: u64) void {
    s.adding = id;
}

/// Others using any of these keys, like "Studio: Take a picture". Skips Wraith's own that work in different places.
fn clashes(a: Allocator, keys: []const Key, g: *const W.SettingGroup, i: *const W.SettingInfo) ![]const u8 {
    const now = i.value.get().?.keys.slice();
    var out: std.ArrayList(u8) = .empty;
    for (keys) |k| {
        if (k.info == i or !shares(k.chords, now)) continue;
        if (i.isDefault and k.info.isDefault and isOurs(g) and isOurs(k.group)) continue;
        try out.print(a, "{s}{s}: {s}", .{ if (out.items.len > 0) ", " else "", k.group.pluginTitle.slice(), k.info.label.slice() });
    }
    return out.items;
}

fn shares(x: []const Ui.Chord, y: []const Ui.Chord) bool {
    for (x) |one| if (view.keys.has(y, one)) return true;
    return false;
}

/// Wraith's, or one of its plugins'.
fn isOurs(g: *const W.SettingGroup) bool {
    const id = g.plugin.slice();
    return std.mem.eql(u8, id, "wraith") or std.mem.startsWith(u8, id, "wraith.");
}

/// Sets its `n`th key to `text`, or removes it if empty. One past the last adds one.
fn setKey(s: *Settings, at: At, id: u64, n: usize, text: []const u8) void {
    s.adding = null;
    s.wrong = null;
    const name = std.mem.trim(u8, text, " ");
    const to: ?Ui.Chord = if (name.len == 0) null else s.api.input().chord(name) orelse {
        s.wrong = id;
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    for (s.api.settings().list()) |*g| for (g.settings.slice()) |*i| {
        if (!std.mem.eql(u8, g.plugin.slice(), at.name.plugin.slice()) or !std.mem.eql(u8, g.name.slice(), at.name.group.slice()) or !std.mem.eql(u8, i.name.slice(), at.name.setting.slice())) continue;
        const now = switch (i.value.get().?) {
            .keys => |keys| keys.slice(),
            else => return,
        };
        if (to == null and n >= now.len) return;
        var chords = std.ArrayList(Ui.Chord).initCapacity(arena.allocator(), now.len + 1) catch return;
        for (now, 0..) |c, k| if (k != n and (to == null or !view.keys.has(&.{to.?}, c))) chords.appendAssumeCapacity(c);
        // Where it was
        if (to) |chord| chords.insertAssumeCapacity(@min(n, chords.items.len), chord);
        return set(s, at.name, .of(.{ .keys = .from(chords.items) }));
    };
}

// What the player does

/// In a task.
fn setPath(api: W.Api, at: At, to: W.SettingValue) void {
    done(at.name, api.settings().set(at.name, to));
}

fn set(s: *Settings, name: W.SettingName, to: W.SettingValue) void {
    done(name, s.api.settings().set(name, to));
}

fn done(name: W.SettingName, result: anytype) void {
    result catch |err| log.warn("can't change {s}.{s}: {t}", .{ name.group.slice(), name.setting.slice(), err });
}

fn setValue(s: *Settings, at: At, to: W.SettingValue) void {
    set(s, at.name, to);
}

fn reset(s: *Settings, at: At) void {
    done(at.name, s.api.settings().reset(at.name));
}

fn setScope(s: *Settings, at: At, to: W.SettingScope) void {
    done(at.name, s.api.settings().setScope(at.name, to));
}

const tests = struct {
    test "Wraith's page is first, with the shell's after its own" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var all: [4]W.SettingGroup = undefined;
        for (&all, [_][]const u8{ "wraith.shell", "wraith.studio", "wraith", "wraith.workbench" }) |*g, id| g.* = .{
            .plugin = .from(id),
            .pluginTitle = .from(id),
            .name = .from(id),
            .label = .from("Overlay"),
            .help = .empty,
            .order = 0,
            .settings = .empty,
        };
        const out = try arranged(arena.allocator(), &all);
        for ([_][]const u8{ "wraith", "wraith.shell", "wraith.studio", "wraith.workbench" }, out) |want, g| try std.testing.expectEqualStrings(want, g.plugin.slice());
        try std.testing.expectEqualStrings("Wraith", out[1].pluginTitle.slice());
        try std.testing.expect(sameLabel(out[0..1], &out[1]) and !sameLabel(out[0..2], &out[2]));
    }

    test "the tree has a plugin's sections once it's unfolded, in their order" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var all: [5]W.SettingGroup = undefined;
        for (&all, [_][3][]const u8{ .{ "wraith", "Undo", "1" }, .{ "wraith", "Overlay", "-5" }, .{ "wraith.shell", "Audio", "-4" }, .{ "wraith.shell", "Overlay", "-5" }, .{ "wraith.studio", "Keys", "0" } }) |*g, x| g.* = .{
            .plugin = .from(x[0]),
            .pluginTitle = .from(x[0]),
            .name = .from(x[1]),
            .label = .from(x[1]),
            .help = .empty,
            .order = try std.fmt.parseInt(i32, x[2], 10),
            .settings = .empty,
        };
        const list_ = try arranged(a, &all);
        var open: std.hash_map.Auto(u64, void) = .empty;
        defer open.deinit(std.testing.allocator);
        const closed = try rowsOf(a, list_, &open);
        try std.testing.expectEqual(3, closed.len);
        try std.testing.expect(closed[0].folds and !closed[1].folds);
        try open.put(std.testing.allocator, closed[0].key(), {});
        const rows = try rowsOf(a, list_, &open);
        for ([_][]const u8{ "wraith", "Overlay", "Audio", "Undo", "wraith.studio", "All keys" }, rows) |want, row| try std.testing.expectEqualStrings(want, row.label);
    }
};

test {
    _ = tests;
    _ = value;
}
