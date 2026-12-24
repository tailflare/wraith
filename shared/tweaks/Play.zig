//! What the player gets of a tweak: its values, key and state. The Tweaks window and the workbench's Play tab show it.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const value = @import("shared_settings").value;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const Tweaks = @import("Tweaks.zig");
const handlers = lib_view.handlers;
const skry = wraith.skry;
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Play = @This();

a: Allocator,
api: W.Api,

/// Whose it shows, or empty.
id: lib_view.Text = .{},

/// Its key's asked for, and how many have been, so each is asked for anew.
asks: bool = false,
asked: u32 = 0,

/// Why the last change failed, or empty.
problem: lib_view.Text = .{},

pub fn deinit(p: *Play) void {
    p.id.deinit();
    p.problem.deinit();
}

/// Shows the tweak with this id.
pub fn show(p: *Play, id: []const u8) void {
    if (std.mem.eql(u8, p.id.get(), id)) return;
    p.id.set(p.a, id) catch return;
    p.problem.clear();
    p.asks = false;
}

/// The next key pressed is this one's.
pub fn ask(p: *Play, id: []const u8) void {
    p.show(id);
    p.asks = true;
    p.asked +%= 1;
}

/// One that fails is shown, with why.
pub fn did(p: *Play, id: []const u8, result: anyerror!void) void {
    if (result) p.problem.clear() else |err| {
        p.show(id);
        const why = rt.explanation(p.api.runtime(), err);
        p.problem.set(p.a, if (why.len > 0) why else @errorName(err)) catch {};
    }
}

/// Its commands, wherever it's shown. `a` lasts until the next build, and `listens` calls `ask`.
pub fn put(p: *Play, a: Allocator, ui: Ui.View, t: *const W.TweakInfo, keys: []const Ui.Chord, comptime listens: anytype, ctx: anytype) !void {
    const id = try a.dupe(u8, t.id.slice());
    if (t.mode == .live) return;
    if (t.mode == .once) ui.command("Run", keys, try handlers.press(a, run, .{ p, id })) else {
        ui.command(if (t.on) "Turn off" else "Turn on", keys, try handlers.press(a, press, .{ p, id }));
        ui.with(.{ .on = t.atLaunch }).command("Turn on with the game", &.{}, try handlers.press(a, setAtLaunch, .{ p, id, !t.atLaunch }));
    }
    ui.command("Set key...", &.{}, try handlers.press(a, listens, .{ ctx, id }));
    ui.with(.{ .enabled = t.key.get() != null }).command("No key", &.{}, try handlers.press(a, noKey, .{ p, id }));
    ui.with(.{ .enabled = !t.isDefaultKey }).command("Reset key", &.{}, try handlers.press(a, resetKey, .{ p, id }));
    ui.with(.{ .enabled = Tweaks.isChanged(t) }).command("Reset values", &.{}, try handlers.press(a, reset, .{ p, id, "" }));
}

/// Its switch, or what runs it.
pub fn switchIn(p: *Play, a: Allocator, ui: Ui.View, t: *const W.TweakInfo) !void {
    const id = try a.dupe(u8, t.id.slice());
    if (t.mode == .live) return;
    if (t.mode == .once) {
        ui.with(.{ .icon = .from("play"), .tone = .main, .enabled = t.state != .starting and t.state != .running }).button("Run", try handlers.press(a, run, .{ p, id }));
    } else ui.with(.{ .partly = t.isPartOn, .tip = .from(if (t.isPartOn) "Its shared code is active because one of its tweaks is on" else "") }).toggle("On", t.on, try handlers.toggled(a, turn, .{ p, id }));
}

/// What went wrong with it.
pub fn problems(p: *const Play, ui: Ui.View, t: *const W.TweakInfo) void {
    if (t.problem.len > 0) ui.with(.{ .key = .from("failed"), .tone = .danger }).text(t.problem.slice());
    if (p.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .tone = .danger }).text(p.problem.get());
}

/// Its description, state and key, then its values.
pub fn build(p: *Play, a: Allocator, ui: Ui.View, t: *const W.TweakInfo) !void {
    const id = try a.dupe(u8, t.id.slice());
    if (t.help.len > 0) ui.with(.{ .key = .from("help"), .tone = .soft }).text(t.help.slice());
    p.problems(ui, t);
    if (t.mode == .live) return p.api.scene().showNamed(ui.with(.{ .key = .from("live"), .spacing = 4 }).column(), &.{W.game_entity}, t.component.slice(), .init(p, tried));
    const in = ui.with(.{ .key = .from("key"), .spacing = 4 }).column();
    room(in, "State").with(.{ .tone = toneOf(t), .grow = 1, .cut = true }).text(stateOf(t));
    if (t.onBy.len > 0) room(in, "Turned on by").with(.{ .grow = 1, .cut = true, .tip = .from("Goes off when that stops") }).text(t.onBy.slice());
    try p.keyRow(a, in, t, id);
    if (t.mode != .once) room(in, "With the game").with(.{ .key = .from("launch"), .tip = .from("Turn it on whenever the game starts") }).toggle("", t.atLaunch, try handlers.toggled(a, setAtLaunch, .{ p, id }));
    const values = t.values.slice();
    if (values.len > 0) {
        const part = head(ui, "values", if (t.kind == .group) "Shared values" else "Values");
        if (Tweaks.isChanged(t)) part.corner().with(.{ .tone = .quiet, .icon = .from("undo-2"), .tip = .from("Reset all") }).button("Reset", try handlers.press(a, reset, .{ p, id, "" }));
        for (values) |*v| try p.valueRow(a, part, id, v);
    }
}

/// A live value was changed, or couldn't be.
fn tried(p: *Play, _: []const u8, problem: []const u8) void {
    p.problem.set(p.a, problem) catch {};
}

/// A part of it, with its tools at the right of its title.
fn head(ui: Ui.View, key: []const u8, label: []const u8) Ui.View {
    const part = ui.with(.{ .key = .from(key), .size = .small, .spacing = 4 }).section(label);
    part.corner().with(.{ .key = .from("space"), .grow = 1 }).text("");
    return part;
}

fn room(ui: Ui.View, label: []const u8) Ui.View {
    return ui.with(.{ .spacing = 4 }).named(label);
}

fn stateOf(t: *const W.TweakInfo) []const u8 {
    return switch (t.state) {
        .off => if (t.mode == .once) "not running" else "off",
        .starting => "starting",
        .running => if (t.mode == .once) "running" else if (t.isPartOn) "active, used by its tweaks" else "on",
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

fn valueRow(p: *Play, a: Allocator, ui: Ui.View, id: []const u8, v: *const W.SettingInfo) !void {
    const name = try a.dupe(u8, v.name.slice());
    const row = ui.with(.{ .key = .from(name), .spacing = 4, .tip = v.help }).named(v.label.slice());
    try value.describe(a, row.with(.{ .key = .from("value"), .grow = 1 }), .empty, v, setValue, .{ p, id, name });
    try value.browse(a, p.a, row, p.api, id, v, value.setTweak, .{ p.api, skry.String.from(id), skry.String.from(name) });
    if (v.isDefault) return;
    row.with(.{ .key = .from("reset") }).reset("Default", try handlers.press(a, reset, .{ p, id, name }));
}

/// What presses it.
fn keyRow(p: *Play, a: Allocator, ui: Ui.View, t: *const W.TweakInfo, id: []const u8) !void {
    const row = room(ui, "Key");
    const key = if (p.asks) try std.fmt.allocPrint(a, "asked {d}", .{p.asked}) else "key";
    row.with(.{ .key = .from(key), .grow = 1, .on = p.asks }).chord("", Tweaks.keyOf(a, p.api.input(), t), try handlers.chorded(a, setKey, .{ p, id }));
    if (!t.isDefaultKey) row.with(.{ .key = .from("reset") }).reset("Default", try handlers.press(a, resetKey, .{ p, id }));
}

pub fn run(p: *Play, id: []const u8) void {
    p.did(id, p.api.tweaks().run(id));
}

pub fn press(p: *Play, id: []const u8) void {
    p.did(id, p.api.tweaks().press(id));
}

/// For a switch, which has turned already.
pub fn turn(p: *Play, id: []const u8, _: bool) void {
    p.press(id);
}

fn setAtLaunch(p: *Play, id: []const u8, on: bool) void {
    p.did(id, p.api.tweaks().setAtLaunch(id, on));
}

fn setValue(p: *Play, id: []const u8, name: []const u8, to: W.SettingValue) void {
    p.did(id, p.api.tweaks().set(id, name, to));
}

/// One of its values, or all for no name.
fn reset(p: *Play, id: []const u8, name: []const u8) void {
    p.did(id, p.api.tweaks().reset(id, name));
}

fn noKey(p: *Play, id: []const u8) void {
    p.did(id, p.api.tweaks().setKey(id, null));
}

fn resetKey(p: *Play, id: []const u8) void {
    p.did(id, p.api.tweaks().resetKey(id));
}

fn setKey(p: *Play, id: []const u8, text: []const u8) void {
    const was_asked = p.asks;
    p.asks = false;
    const name = std.mem.trim(u8, text, " ");
    // It was left empty, so it keeps the old one
    if (name.len == 0) return if (!was_asked) p.noKey(id);
    const to = p.api.input().chord(name);
    if (to == null) return p.problem.set(p.a, "Not a valid key. Try something like Ctrl+F8.") catch {};
    p.did(id, p.api.tweaks().setKey(id, to));
}
