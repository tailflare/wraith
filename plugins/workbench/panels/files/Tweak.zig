//! The selected tweak, action or group in Project: its switch, values, shortcut and state in the game.

const std = @import("std");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const skry = @import("wraith_ui").skry;
const handlers = @import("lib_view").handlers;
const value = @import("shared_settings").value;
const isChanged = @import("shared_tweaks").isChanged;
const Facts = @import("../../places/Facts.zig");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Text = @import("lib_view").Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Tweak = @This();

shared: *Shared,

/// Whose it shows, or empty.
id: Text = .{},

/// Its key's asked for from its commands, and how many have been, so each is asked for anew.
asks: bool = false,
asked: u32 = 0,

/// When its data was last looked at.
looked: ?u64 = null,

/// Why the last change failed, or empty.
problem: Text = .{},

/// Nanoseconds between looks at its data, which the game may change.
const every = 200 * std.time.ns_per_ms;

pub fn deinit(p: *Tweak) void {
    p.id.deinit();
    p.problem.deinit();
}

/// Shows the tweak with this id.
pub fn show(p: *Tweak, id: []const u8) void {
    if (std.mem.eql(u8, p.id.get(), id)) return;
    p.id.set(p.shared.a, id) catch return;
    p.problem.clear();
    p.asks = false;
}

pub fn shown(p: *const Tweak) ?*const W.TweakInfo {
    return p.shared.tweaks.of(p.id.get());
}

fn did(p: *Tweak, result: anyerror!void) void {
    if (result) p.problem.clear() else |err| p.problem.set(p.shared.a, p.shared.why(err)) catch {};
}

/// Adds its commands, wherever it's shown. `a` lasts until the next build.
pub fn put(p: *Tweak, a: std.mem.Allocator, ui: Ui.View, t: *const W.TweakInfo) !void {
    const id = try a.dupe(u8, t.id.slice());
    for (offers(t, &p.shared.keys.panel.now)) |o| ui.with(.{ .enabled = o.enabled, .tip = .from(o.tip) }).command(.from(o.label), o.keys, try handlers.press(a, doTo, .{ p, id, o.does }));
}

fn doTo(p: *Tweak, id: []const u8, what: Does) void {
    if (p.shared.tweaks.of(id)) |t| p.do(t, what);
}

const Does = enum { run, turn, again, listen, no_key, reset_key, reset_values };

const Offer = struct { does: Does, label: []const u8, keys: skry.ConstSlice(Ui.Chord) = .empty, enabled: bool = true, tip: []const u8 = "" };

fn offers(t: *const W.TweakInfo, keys: *const Settings.PanelKeys) [6]Offer {
    return .{
        if (t.kind == .action) .{ .does = .run, .label = "Run", .keys = keys.turn } else .{ .does = .turn, .label = if (t.on) "Turn off" else "Turn on", .keys = keys.turn },
        .{ .does = .again, .label = "Run again", .enabled = t.on or t.isPartOn, .tip = "Restart its active tweaks with the changes" },
        .{ .does = .listen, .label = "Set key..." },
        .{ .does = .no_key, .label = "No key", .enabled = t.key.get() != null },
        .{ .does = .reset_key, .label = "Reset key", .enabled = !t.isDefaultKey, .tip = "Default" },
        .{ .does = .reset_values, .label = "Reset values", .enabled = isChanged(t), .tip = "Default" },
    };
}

fn do(p: *Tweak, t: *const W.TweakInfo, what: Does) void {
    const api = p.shared.tweaks.api;
    p.did(switch (what) {
        .run => api.run(t.id).check(),
        .turn => api.setOn(t.id, !t.on).check(),
        .again => return for (t.places.slice()) |at| p.shared.running.scripts.run(at.file),
        .listen => return p.listen(t),
        .no_key => api.setKey(t.id, .none).check(),
        .reset_key => api.resetKey(t.id).check(),
        .reset_values => api.reset(t.id, .empty).check(),
    });
}

/// The next key pressed is its.
fn listen(p: *Tweak, t: *const W.TweakInfo) void {
    p.show(t.id.slice());
    p.asks = true;
    p.asked +%= 1;
    p.shared.inspecting = true;
}

/// Its shortcut as written, or empty, in `a`.
pub fn keyOf(p: *const Tweak, a: std.mem.Allocator, t: *const W.TweakInfo) []const u8 {
    const key = t.key.get() orelse return "";
    return a.dupe(u8, p.shared.api.input().chordText(key).slice()) catch "";
}

/// Something else to say of it.
pub const More = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, f: *const Facts) anyerror!void };

pub fn build(p: *Tweak, a: std.mem.Allocator, ui: Ui.View, more: ?More) !void {
    const t = p.shown() orelse return ui.with(.{ .tone = .quiet }).text(.from("Select a tweak in Project to change it."));
    const id = try a.dupe(u8, t.id.slice());
    const values = t.values.slice();
    const now = units.nanos(p.shared.api);
    if (values.len > 0 and (p.looked == null or now - p.looked.? > every)) {
        p.looked = now;
        p.shared.tweaks.stale = true;
    }
    // Text typed for one isn't for the next
    const f: Facts = .init(ui.with(.{ .key = .from(id), .spacing = 4 }).column(), a, p.shared, null);
    try p.heading(&f, t, id);
    if (values.len > 0) {
        const in = f.head("values", if (t.kind == .group) "Shared values" else "Values");
        if (isChanged(t)) in.ui.corner().with(.{ .tone = .quiet, .icon = .from("undo-2"), .tip = .from("Reset all") }).button(.from("Reset"), try handlers.press(a, reset, .{ p, id, "" }));
        for (values) |*v| try p.valueRow(&in, id, v);
    }
    try p.keyRow(&f.head("key", if (t.kind == .action) "Running it" else "Turning it on"), t, id);
    if (more) |x| try x.func(x.ctx, &f);
    const in = f.head("game", "In the game");
    in.say("State", toneOf(t), stateOf(t));
    for (t.places.slice(), 0..) |at, i| {
        const to = in.room(if (i == 0) "Writes to" else "Also writes to").with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1, .tip = .from("Go there") }).row();
        to.with(.{ .tone = .main, .grow = 1, .cut = true }).text(.from(units.say(a, "{s}:{d}", .{ std.fs.path.basenamePosix(at.file.slice()), at.line })));
        to.press(try handlers.press(a, goTo, .{ p, try a.dupe(u8, at.file.slice()), at.line }));
    }
    try p.put(a, ui, t);
}

fn goTo(p: *Tweak, path: []const u8, line: u32) void {
    p.shared.edit = .{ .path = path, .problem = .{ .file = .from(path), .line = line, .message = .empty } };
}

fn heading(p: *Tweak, f: *const Facts, t: *const W.TweakInfo, id: []const u8) !void {
    const kind = switch (t.kind) {
        .tweak => "Tweak",
        .group => "Group",
        else => "Action",
    };
    const file = if (t.places.len == 1) std.fs.path.basenamePosix(t.places.slice()[0].file.slice()) else units.say(f.a, "{d} files", .{t.places.len});
    const in = if (p.shared.tweaks.of(t.parent.slice())) |g| g.title.slice() else "";
    const tools = f.heading(units.say(f.a, "{s} in {s}{s}{s}", .{ kind, file, if (in.len > 0) ", " else "", in }), t.title.slice());
    if (t.kind == .action) {
        tools.with(.{ .icon = .from("play"), .tone = .main, .enabled = t.state != .starting and t.state != .running }).button(.from("Run"), try handlers.press(f.a, doTo, .{ p, id, .run }));
    } else tools.with(.{ .partly = t.isPartOn, .tip = .from(if (t.isPartOn) "Its shared code is active because one of its tweaks is on" else "") }).toggle(.from("On"), t.on, try handlers.toggled(f.a, turn, .{ p, id }));
    if (t.help.len > 0) f.note(.soft, t.help.slice());
    if (t.problem.len > 0) f.note(.danger, t.problem.slice());
    if (p.problem.get().len > 0) f.note(.danger, p.problem.get());
}

fn turn(p: *Tweak, id: []const u8, on: bool) void {
    p.did(p.shared.tweaks.api.setOn(.from(id), on).check());
}

fn stateOf(t: *const W.TweakInfo) []const u8 {
    return switch (t.state) {
        .off => if (t.kind == .action) "not running" else "off",
        .starting => "starting",
        .running => if (t.kind == .action) "running" else if (t.isPartOn) "active, used by its tweaks" else "on",
        .stopping => "stopping",
        else => "failed",
    };
}

fn toneOf(t: *const W.TweakInfo) Ui.Tone {
    return switch (t.state) {
        .running => .success,
        .failed => .danger,
        .off => .soft,
        else => .quiet,
    };
}

fn valueRow(p: *Tweak, f: *const Facts, id: []const u8, v: *const W.SettingInfo) !void {
    const name = try f.a.dupe(u8, v.name.slice());
    const row = f.ui.with(.{ .key = .from(name), .spacing = 4, .tip = v.help }).named(v.label);
    try value.describe(f.a, row.with(.{ .key = .from("value"), .grow = 1 }), .empty, v, setValue, .{ p, id, name });
    if (v.isDefault) return;
    row.with(.{ .key = .from("reset") }).reset(.from("Default"), try handlers.press(f.a, reset, .{ p, id, name }));
}

fn setValue(p: *Tweak, id: []const u8, name: []const u8, to: W.SettingValue) void {
    p.did(p.shared.tweaks.api.set(.from(id), .from(name), to).check());
}

/// One of its values, or all for no name.
fn reset(p: *Tweak, id: []const u8, name: []const u8) void {
    p.did(p.shared.tweaks.api.reset(.from(id), .from(name)).check());
}

/// What presses it.
fn keyRow(p: *Tweak, f: *const Facts, t: *const W.TweakInfo, id: []const u8) !void {
    const row = f.room("Key");
    const key = if (p.asks) units.say(f.a, "asked {d}", .{p.asked}) else "key";
    row.with(.{ .key = .from(key), .grow = 1, .on = p.asks }).chord(.empty, .from(p.keyOf(f.a, t)), try handlers.chorded(f.a, setKey, .{ p, id }));
    if (!t.isDefaultKey) row.with(.{ .key = .from("reset") }).reset(.from("Default"), try handlers.press(f.a, doTo, .{ p, id, .reset_key }));
}

fn setKey(p: *Tweak, id: []const u8, text: []const u8) void {
    const asked = p.asks;
    p.asks = false;
    const name = std.mem.trim(u8, text, " ");
    // It was left empty, so it keeps the old one
    if (name.len == 0 and asked) return;
    if (name.len == 0) return p.did(p.shared.tweaks.api.setKey(.from(id), .none).check());
    const to = p.shared.api.input().chord(.from(name));
    if (to.get() == null) return p.problem.set(p.shared.a, "Not a valid key. Try something like Ctrl+F8.") catch {};
    p.did(p.shared.tweaks.api.setKey(.from(id), to).check());
}
