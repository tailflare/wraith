//! The game's animations on the selected: what plays, with its time, and the clips to play. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const pose = @import("pose.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Animations = @This();

a: std.mem.Allocator,
api: W.Api,
picker: W.Picker,
steps: *Steps,

/// Holds what the last build showed.
arena: std.heap.ArenaAllocator,

const Row = struct { of: *Animations, entity: W.EntityId, clip: W.PartId };

pub fn init(a: std.mem.Allocator, api: W.Api, picker: W.Picker, steps: *Steps) Animations {
    return .{ .a = a, .api = api, .picker = picker, .steps = steps, .arena = .init(a) };
}

pub fn deinit(x: *Animations) void {
    x.arena.deinit();
}

/// Each frame, as its time moves.
pub fn build(x: *Animations, in: Ui.View) void {
    x.describe(in) catch |err| std.log.warn("can't show the animations: {t}", .{err});
}

fn describe(x: *Animations, in: Ui.View) !void {
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const ui = in.with(.{ .spacing = 6 }).column();
    const scene = x.api.scene();
    switch (scene.components(W.AnimationOverride).applied()) {
        .yes => {},
        .unneeded => return ui.with(.{ .tone = .quiet }).text(.from("This game has no animations to play.")),
        else => return ui.with(.{ .tone = .quiet }).text(.from("Playing animations isn't supported in this game.")),
    }
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var tops: std.ArrayList(W.EntityId) = .empty;
    for (x.picker.all().slice()) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, tops.items, top) == null) try tops.append(a, top);
    }
    var any = false;
    for (v.having(.from("Wraith.AnimationClips")).slice()) |entity| {
        if (std.mem.findScalar(W.EntityId, tops.items, pose.topOf(scene, v, entity)) == null) continue;
        const clips = (scene.components(W.AnimationClips).read(v, entity) orelse continue).clips.slice();
        if (clips.len == 0) continue;
        any = true;
        try x.shown(ui.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{@backingInt(entity)})), .spacing = 6 }).column(), entity, clips, playOf(scene, v, entity));
    }
    if (!any) ui.with(.{ .tone = .quiet }).text(.from(if (tops.items.len == 0) "Nothing selected." else "No animations."));
}

/// The clip to play, then what plays.
fn shown(x: *Animations, ui: Ui.View, of: W.EntityId, clips: []const W.AnimationClip, playing: ?W.AnimationPlay) !void {
    const a = x.arena.allocator();
    const row = try a.create(Row);
    row.* = .{ .of = x, .entity = of, .clip = if (playing) |p| p.clip else @fromBackingInt(0) };
    // By index, as that's what the list shows beside each
    const choices = try a.alloc(Ui.Choice, clips.len);
    var at: i64 = -1;
    for (choices, clips, 0..) |*c, clip, i| {
        c.* = .{ .value = @intCast(i), .label = clip.name };
        if (playing) |p| if (p.clip == clip.id) {
            at = @intCast(i);
        };
    }
    ui.with(.{ .key = .from("clip"), .tip = .from("What to play, in place of the game's") }).pick(.from("Clip"), .from(@as([]const Ui.Choice, choices)), at, .init(row, pickClip));
    const p = playing orelse return;
    const clip = find(clips, p.clip) orelse return;
    const runs = p.since.get() != null;
    const now = ui.with(.{ .key = .from("now"), .spacing = 4 }).named(.from("Playing"));
    now.with(.{ .key = .from("play"), .icon = .from(if (runs) "pause" else "play"), .tip = .from(if (runs) "Pause" else "Play") }).button(.empty, .init(row, toggle));
    now.with(.{ .key = .from("stop"), .icon = .from("square"), .tip = .from("Back to the game's") }).button(.empty, .init(row, stop));
    ui.with(.{ .key = .from("time") }).slider(.from("Time"), x.api.scene().played(of, p), .{ .min = 0, .max = clip.length, .step = 0.01, .unit = .from(" s") }, .init(row, seek));
    ui.with(.{ .key = .from("rate") }).slider(.from("Speed"), p.rate, .{ .min = 0, .max = 4, .step = 0.05, .unit = .from("x") }, .init(row, setRate));
    ui.with(.{ .key = .from("loops") }).toggle(.from("Loop"), p.loops, .init(row, setLoops));
    ui.with(.{ .key = .from("real"), .tip = .from("Play on while the game is paused or slowed") }).toggle(.from("Real time"), p.source == .real, .init(row, setReal));
}

/// Studio plays one, on the whole body.
fn playOf(scene: W.Scene, v: W.SceneView, entity: W.EntityId) ?W.AnimationPlay {
    const o = scene.components(W.AnimationOverride).read(v, entity) orelse return null;
    const plays = o.plays.slice();
    return if (plays.len > 0) plays[0] else null;
}

fn find(clips: []const W.AnimationClip, id: W.PartId) ?W.AnimationClip {
    for (clips) |c| if (c.id == id) return c;
    return null;
}

/// From its start, by the entity's own time.
fn pickClip(r: *Row, index: i64) void {
    const x = r.of;
    const clip = clip: {
        const scene = x.api.scene();
        const v = scene.view();
        if (v.table == null) return;
        defer v.drop();
        const clips = (scene.components(W.AnimationClips).read(v, r.entity) orelse return).clips.slice();
        if (index < 0 or index >= clips.len) return;
        break :clip clips[@intCast(index)];
    };
    const source: W.TimeSource = if (x.playOfNow(r.entity)) |p| p.source else .simulation;
    x.put(r.entity, .{ .clip = clip.id, .loops = clip.loops, .since = .from(x.api.time().now(r.entity, source)), .source = source }, "Play animation");
}

fn toggle(r: *Row) void {
    const x = r.of;
    var p = x.playOfNow(r.entity) orelse return;
    if (p.since.get() == null) {
        p.since = .from(x.api.time().now(r.entity, p.source));
    } else {
        p.at = x.api.scene().played(r.entity, p);
        p.since = .none;
    }
    x.put(r.entity, p, if (p.since.get() == null) "Pause animation" else "Play animation");
}

fn stop(r: *Row) void {
    const x = r.of;
    x.api.scene().components(W.AnimationOverride).remove(r.entity).check() catch |err| if (err != error.NotFound) std.log.warn("can't stop the animation: {t}", .{err});
    x.steps.did("Stop animation");
}

fn seek(r: *Row, to: f64) void {
    const x = r.of;
    var p = x.playOfNow(r.entity) orelse return;
    p.at = to;
    if (p.since.get() != null) p.since = .from(x.api.time().now(r.entity, p.source));
    x.put(r.entity, p, "Animation time");
}

fn setRate(r: *Row, to: f64) void {
    const x = r.of;
    var p = x.playOfNow(r.entity) orelse return;
    p.at = x.api.scene().played(r.entity, p);
    if (p.since.get() != null) p.since = .from(x.api.time().now(r.entity, p.source));
    p.rate = to;
    x.put(r.entity, p, "Animation speed");
}

fn setLoops(r: *Row, on: bool) void {
    const x = r.of;
    var p = x.playOfNow(r.entity) orelse return;
    p.at = x.api.scene().played(r.entity, p);
    if (p.since.get() != null) p.since = .from(x.api.time().now(r.entity, p.source));
    p.loops = on;
    x.put(r.entity, p, "Animation loop");
}

fn setReal(r: *Row, on: bool) void {
    const x = r.of;
    var p = x.playOfNow(r.entity) orelse return;
    p.at = x.api.scene().played(r.entity, p);
    p.source = if (on) .real else .simulation;
    if (p.since.get() != null) p.since = .from(x.api.time().now(r.entity, p.source));
    x.put(r.entity, p, "Animation clock");
}

fn playOfNow(x: *Animations, entity: W.EntityId) ?W.AnimationPlay {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return null;
    defer v.drop();
    return playOf(scene, v, entity);
}

/// Plays only `p`, as an undo step.
fn put(x: *Animations, entity: W.EntityId, p: W.AnimationPlay, title: []const u8) void {
    const plays = [_]W.AnimationPlay{p};
    x.api.scene().components(W.AnimationOverride).set(entity, .{ .plays = .from(@as([]const W.AnimationPlay, &plays)) }).check() catch |err| std.log.warn("can't play the animation: {t}", .{err});
    x.steps.did(title);
}
