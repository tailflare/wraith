//! The settings UI: plugins on the left with the selected one's settings, or every key. Can also show one plugin.

const std = @import("std");
const view = @import("lib_view");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
pub const value = @import("value.zig");
pub const Keys = @import("Keys.zig").Keys;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const handlers = view.handlers;

const log = std.log.scoped(.settings);

const Settings = @This();

const names_wide = 190;

a: Allocator,
api: W.Api,

/// Only shows this plugin, which must have settings.
only: ?[]const u8 = null,

/// Memory that lasts until the next build.
arena: std.heap.ArenaAllocator,

/// Whose are shown, the first's while it's null or gone.
plugin: ?[]const u8 = null,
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
}

pub fn build(s: *Settings, ui: Ui.View) void {
    _ = s.arena.reset(.retain_capacity);
    s.tryBuild(s.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn tryBuild(s: *Settings, a: Allocator, ui: Ui.View) !void {
    const all = try arranged(a, list(s));
    if (all.len == 0) return ui.with(.{ .tone = .quiet }).text("No settings. Running plugins have none.");
    if (s.only != null) return page(s, a, ui, all);
    const in = ui.with(.{ .spacing = 16 }).row();
    try names(s, a, in.with(.{ .width = names_wide }).scroll(0), all);
    // One panel each, so it remembers its scrolling and what's folded
    const key = if (s.all_keys) "all keys" else pickedIn(s, all);
    try page(s, a, in.with(.{ .key = .from(key), .grow = 1 }).scroll(0), all);
}

/// Shows `id`'s settings, or every key if null.
fn pick(s: *Settings, id: ?[]const u8) void {
    if (id) |x| {
        const copy = s.a.dupe(u8, x) catch return;
        if (s.plugin) |was| s.a.free(was);
        s.plugin = copy;
    }
    s.all_keys = id == null;
    s.adding = null;
    s.wrong = null;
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

/// Valid until this task calls it again.
fn list(s: *Settings) []const W.SettingGroup {
    var p = s.api.settings().list();
    defer p.drop();
    var out: skry.Slice(W.SettingGroup) = .empty;
    p.take(&out) catch |err| {
        log.warn("can't list the settings: {t}", .{err});
        return &.{};
    };
    return out.slice();
}

/// Whose page it's on. The shell's are on Wraith's, as a player doesn't know they're apart.
fn whose(g: *const W.SettingGroup) []const u8 {
    const id = g.plugin.slice();
    return if (std.mem.eql(u8, id, "wraith.shell")) "wraith" else id;
}

/// Each page's together, and where the first of them was.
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
    return out.items;
}

/// The selected plugin's index in `all`.
fn pickedIn(s: *const Settings, all: []const W.SettingGroup) []const u8 {
    if (s.only orelse s.plugin) |p| for (all) |*g| if (std.mem.eql(u8, whose(g), p)) return p;
    return if (all.len > 0) whose(&all[0]) else "";
}

fn names(s: *Settings, a: Allocator, ui: Ui.View, all: []const W.SettingGroup) !void {
    const picked = pickedIn(s, all);
    const in = ui.with(.{ .spacing = 4 }).column();
    // They come grouped by plugin
    for (all, 0..) |*g, i| {
        const id = whose(g);
        if (i > 0 and std.mem.eql(u8, whose(&all[i - 1]), id)) continue;
        option(in, id, !s.all_keys and std.mem.eql(u8, id, picked), "", g.pluginTitle.slice(), try handlers.press(a, pick, .{ s, @as(?[]const u8, try a.dupe(u8, id)) }));
    }
    in.gap();
    option(in, "all keys", s.all_keys, "keyboard", "All keys", try handlers.press(a, pick, .{ s, @as(?[]const u8, null) }));
}

fn option(ui: Ui.View, id: []const u8, on: bool, icon: []const u8, label: []const u8, clicked: handlers.Press) void {
    const o = ui.with(.{ .key = .from(id), .padding = 9 }).row();
    view.parts.option(o, on, clicked);
    o.with(.{ .icon = .from(icon), .tone = if (on) .main else .plain, .grow = 1 }).text(label);
}

fn page(s: *Settings, a: Allocator, ui: Ui.View, all: []const W.SettingGroup) !void {
    const keys = try keysOf(a, all);
    if (s.all_keys) return allKeys(s, a, ui.with(.{ .spacing = 14 }).column(), keys);
    const picked = pickedIn(s, all);
    const in = ui.with(.{ .spacing = 14 }).column();
    for (all, 0..) |*first, n| {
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
        const row = part.with(.{ .key = .from(id), .spacing = 8 }).row();
        if (i.value.get().? == .keys) try keyRow(s, a, row, g, i, i.label, keys) else try value.describe(a, row.with(.{ .grow = 1, .tip = i.help }).column(), i.label, i, setValue, .{ s, try At.of(a, g, i) });
        try value.browse(a, s.a, row, s.api, id, i, setPath, .{ s.api, try At.of(a, g, i) });
        try after(s, a, row, g, i);
    }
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

/// Wraith's, or a plugin's that comes with it.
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
    for (list(s)) |*g| for (g.settings.slice()) |*i| {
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

fn done(name: W.SettingName, p: Skry.Promise(W.SettingError)) void {
    defer p.drop();
    var refused: W.SettingError = undefined;
    (if (p.take(&refused)) refused.check() else |err| err) catch |err| log.warn("can't change {s}.{s}: {t}", .{ name.group.slice(), name.setting.slice(), err });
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

test "the shell's are on Wraith's page, after its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var all: [4]W.SettingGroup = undefined;
    for (&all, [_][]const u8{ "wraith.shell", "wraith.studio", "wraith", "wraith.workbench" }) |*g, id| g.* = .{
        .plugin = .from(id),
        .pluginTitle = .from(id),
        .name = .from(id),
        .label = .from("Overlay"),
        .help = .empty,
        .settings = .empty,
    };
    const out = try arranged(arena.allocator(), &all);
    for ([_][]const u8{ "wraith.studio", "wraith", "wraith.shell", "wraith.workbench" }, out) |want, g| try std.testing.expectEqualStrings(want, g.plugin.slice());
    try std.testing.expectEqualStrings("Wraith", out[2].pluginTitle.slice());
    try std.testing.expect(sameLabel(out[0..2], &out[2]) and !sameLabel(out[0..3], &out[3]));
}

test {
    _ = value;
}
