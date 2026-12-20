//! The tweaks' shortcuts, and the small list of them over the game. The list can be dragged while the bar is open. On the render thread.

const std = @import("std");
const atomic = @import("lib_atomic");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Tweaks = @import("shared_tweaks");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const PlayerTweaks = @This();

const log = std.log.scoped(.tweaks);

a: std.mem.Allocator,
api: W.Api,

/// Whoever calls it: each frame, its list and each key.
refs: atomic.RefCount(u32) = .init(1),
tweaks: Tweaks,
context: W.InputContext = .none,

/// The version of the shortcuts when last bound.
bound: u64 = 0,
drawing: Skry.Owned = .none,

/// Where the list is.
at: Vec2f = .{ .x = 12, .y = 40 },

/// Where it was when pressed.
from: Vec2f = .{},

wants: *const Wants,

/// How the player has them. Any thread.
pub const Wants = struct {
    lists: atomic.Value(bool) = .init(false),

    /// A toast for each key.
    says: atomic.Value(bool) = .init(true),
    opacity: atomic.Value(f32) = .init(0.9),

    /// Of everything over the game.
    scale: atomic.Value(f32) = .init(1),
};

/// Freed with the result, or a little later. `wants` must outlive it.
pub fn start(a: std.mem.Allocator, api: W.Api, wants: *const Wants) !Skry.Owned {
    const p = try a.create(PlayerTweaks);
    p.* = .{ .a = a, .api = api, .tweaks = .init(a, api.tweaks()), .wants = wants };
    const frames = api.phases().on(W.DrawUi, .owned(p, frame, end));
    return if (frames.table != null) frames else error.Closing;
}

fn end(p: *PlayerTweaks) void {
    if (p.drawing.table != null) p.drawing.drop();
    if (p.context.table != null) p.context.drop();
    p.release();
}

fn release(p: *PlayerTweaks) void {
    if (!p.refs.release()) return;
    p.tweaks.deinit();
    p.a.destroy(p);
}

fn frame(p: *PlayerTweaks) void {
    p.tweaks.follow();
    p.bind();
    const wanted = p.wants.lists.load(.monotonic) and any(p.tweaks.all);
    if (wanted == (p.drawing.table != null)) return;
    if (wanted) {
        p.refs.retain();
        p.drawing = p.api.overlay().add(.under, .owned(p, draw, release));
    } else {
        p.drawing.drop();
        p.drawing = .none;
    }
}

// Their keys

const Key = struct {
    of: *PlayerTweaks,
    id: []const u8,
    title: []const u8,
    is_action: bool,

    fn create(p: *PlayerTweaks, t: *const W.TweakInfo) error{OutOfMemory}!*Key {
        const k = try p.a.create(Key);
        errdefer p.a.destroy(k);
        const id = try p.a.dupe(u8, t.id.slice());
        errdefer p.a.free(id);
        k.* = .{ .of = p, .id = id, .title = try p.a.dupe(u8, t.title.slice()), .is_action = t.kind == .action };
        p.refs.retain();
        return k;
    }

    fn drop(k: *Key) void {
        const p = k.of;
        p.a.free(k.id);
        p.a.free(k.title);
        p.a.destroy(k);
        p.release();
    }

    fn pressed(k: *Key, e: W.InputEvent) void {
        if ((e.what.get() orelse return) != .press) return;
        k.press() catch |err| {
            const why = rt.explanation(k.of.api.runtime(), err);
            log.err("{s}: key didn't work: {s}", .{ k.id, if (why.len > 0) why else @errorName(err) });
        };
    }

    fn press(k: *const Key) !void {
        const tweaks = k.of.api.tweaks();
        try tweaks.press(.from(k.id)).check();
        if (!k.of.wants.says.load(.monotonic)) return;
        const on = k.is_action or tweaks.isOn(.from(k.id));
        _ = k.of.api.toasts().push(.{ .kind = if (on) .success else .info, .title = .from(k.title), .text = .from(if (k.is_action) "Done" else if (on) "On" else "Off"), .seconds = 2 });
    }
};

/// The current values, if any changed.
fn bind(p: *PlayerTweaks) void {
    const now = hashOf(p.tweaks.all);
    if (now == p.bound) return;
    p.bound = now;
    if (p.context.table != null) p.context.drop();
    p.context = .none;
    if (now == 0) return;
    p.context = p.api.input().context(false);
    // It's unloading
    if (p.context.table == null) return;
    for (p.tweaks.all) |*t| if (t.key.get()) |chord| {
        p.bindOne(t, chord) catch |err| log.err("can't set the key for {s}: {t}", .{ t.id.slice(), err });
    };
    p.context.enable(true);
}

fn bindOne(p: *PlayerTweaks, t: *const W.TweakInfo, chord: Ui.Chord) !void {
    _ = try p.context.bind(chord, .{}, .owned(try Key.create(p, t), Key.pressed, Key.drop)).get();
}

/// 0 if none has one.
fn hashOf(all: []const W.TweakInfo) u64 {
    var h: std.hash.Wyhash = .init(0);
    var has = false;
    for (all) |*t| if (t.key.get()) |chord| {
        has = true;
        for ([_][]const u8{ t.id.slice(), t.title.slice() }) |text| {
            h.update(text);
            h.update(&.{0});
        }
        std.hash.autoHash(&h, chord.mods);
        std.hash.autoHash(&h, chord.control.get());
    };
    return if (has) h.final() | 1 else 0;
}

// The list

const row_h = 20;
const pad = 10;

/// From a row's left to its title.
const mark_w = 20;

fn isListed(t: *const W.TweakInfo) bool {
    return t.kind != .group and (t.on or t.key.get() != null);
}

fn any(all: []const W.TweakInfo) bool {
    for (all) |*t| if (isListed(t)) return true;
    return false;
}

fn draw(p: *PlayerTweaks, d: Ui.Draw) void {
    const all = p.tweaks.all;
    const input = p.api.input();
    const name: Ui.TextStyle = .{ .size = 14, .color = d.colors().text };
    const small: Ui.TextStyle = .{ .font = .code, .size = 11, .color = d.colors().dim };
    var wide: f32 = 0;
    var n: f32 = 0;
    for (all) |*t| if (isListed(t)) {
        const key = if (t.key.get()) |k| d.measure(input.chordText(k), small).x + 16 else 0;
        wide = @max(wide, d.measure(t.title, name).x + key);
        n += 1;
    };
    if (n == 0) return;
    const size: Vec2f = .{ .x = @ceil(wide) + 2 * pad + mark_w, .y = n * row_h + 2 * pad };
    const opened = p.api.bar().isOpen();
    if (opened) {
        const g = d.grabIn(1, p.at, size);
        if (g.pressed) p.from = p.at;
        if (g.held) p.at = p.from.add(g.at.sub(g.from));
    }
    // Held by its edges, as the screen may be smaller than it was
    if (p.api.graphics().frame().get()) |f| {
        const scale = f.dpiScale * p.wants.scale.load(.monotonic);
        p.at.x = std.math.clamp(p.at.x, 0, @max(@as(f32, @floatFromInt(f.size.width)) / scale - size.x, 0));
        p.at.y = std.math.clamp(p.at.y, 0, @max(@as(f32, @floatFromInt(f.size.height)) / scale - size.y, 0));
    }
    d.rect(p.at, size, fade(d.colors().bg, 0.7 * p.wants.opacity.load(.monotonic)), 0, 0);
    d.rect(p.at, .{ .x = 2, .y = size.y }, fade(d.colors().accent, if (opened) 1 else 0.6), 0, 0);
    var y = p.at.y + pad;
    for (all) |*t| if (isListed(t)) {
        const x = p.at.x + pad;
        mark(d, .{ .x = x + 6, .y = y + row_h / 2 }, t);
        var title = name;
        if (!t.on) title.color = d.colors().dim;
        line(d, .{ .x = x + mark_w, .y = y }, t.title, title);
        if (t.key.get()) |k| {
            const said = input.chordText(k);
            line(d, .{ .x = p.at.x + size.x - pad - d.measure(said, small).x, .y = y }, said, small);
        }
        y += row_h;
    };
}

/// In the middle of a row from `at`.
fn line(d: Ui.Draw, at: Vec2f, said: wraith.skry.String, style: Ui.TextStyle) void {
    _ = d.text(.{ .x = at.x, .y = at.y + @round((row_h - d.measure(said, style).y) / 2) }, said, style);
}

/// How it's doing: filled while it's on, and pointed if it's only run.
fn mark(d: Ui.Draw, at: Vec2f, t: *const W.TweakInfo) void {
    const colors = d.colors();
    const color = if (t.state == .failed) colors.danger else if (!t.on) colors.dim else if (t.state == .running) colors.success else colors.warn;
    if (t.kind == .action) return d.shape(.from(&[_]Vec2f{ .{ .x = at.x - 3, .y = at.y - 4 }, .{ .x = at.x + 4, .y = at.y }, .{ .x = at.x - 3, .y = at.y + 4 } }), color);
    d.circle(at, 4, color, if (t.on or t.state == .failed) 0 else 1.5);
}

fn fade(color: u32, part: f32) u32 {
    const alpha: u32 = @intFromFloat(@as(f32, @floatFromInt(color & 0xFF)) * std.math.clamp(part, 0, 1));
    return (color & 0xFFFFFF00) | alpha;
}

test "fading leaves the colour" {
    try std.testing.expectEqual(0x1234567F, fade(0x123456FF, 0.5));
}
