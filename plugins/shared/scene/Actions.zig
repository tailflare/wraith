//! What can be done to all of what's selected, with the top of Details, which has it as buttons. Tool's thread only.

const std = @import("std");
const wraith = @import("wraith");
const Changes = @import("Changes.zig");
const Steps = @import("../Steps.zig");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Actions = @This();

a: std.mem.Allocator,
api: W.Api,
steps: *Steps,
speeds: W.Components(W.Speed),
ranges: W.Components(W.SpeedRange),

/// The last answer.
now: Now = .{},

/// Who the picks are of, each once. Reused, so looking doesn't allocate.
tops: std.ArrayList(W.EntityId) = .empty,

pub const Now = struct {
    can_freeze: bool = false,
    frozen: bool = false,

    /// Whether anything on or under it is edited.
    edited: bool = false,

    /// Some bone of it has a rest pose.
    can_rest: bool = false,

    /// Any of it is on something else.
    above: bool = false,
};

pub fn init(a: std.mem.Allocator, api: W.Api, steps: *Steps) Actions {
    const scene = api.scene();
    return .{ .a = a, .api = api, .steps = steps, .speeds = scene.components(W.Speed), .ranges = scene.components(W.SpeedRange) };
}

pub fn deinit(x: *Actions) void {
    x.tops.deinit(x.a);
}

fn picks(x: *const Actions) []const W.Pick {
    return x.api.scene().selection().all();
}

/// Reads it again.
pub fn look(x: *Actions) void {
    x.now = x.read() catch .{};
}

fn read(x: *Actions) !Now {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    var now: Now = .{};
    const all = x.picks();
    for (all) |pick| if (above(scene, v, pick) != null) {
        now.above = true;
    };
    const tops = try x.topsOf(scene, v, all);
    x.readFrozen(v, tops, &now);
    for (v.edits()) |one| if (isUnder(scene, v, one.entity, tops)) {
        now.edited = true;
        break;
    };
    if (scene.components(W.SkeletonOverride).applied() == .yes) for (v.having(W.Skeleton)) |one| {
        if (std.mem.findScalar(W.EntityId, tops, pose.topOf(scene, v, one)) == null) continue;
        for (pose.bonesOf(scene, v, one)) |b| if (b.parent.get() != null and b.rest.get() != null) {
            now.can_rest = true;
            break;
        };
    };
    return now;
}

/// Whether any can be frozen, and whether all that can are.
fn readFrozen(x: *const Actions, v: W.SceneView, tops: []const W.EntityId, now: *Now) void {
    if (x.speeds.applied() != .yes) return;
    var is = true;
    for (tops) |one| {
        const range = x.ranges.read(v, one) orelse continue;
        if (!range.pauses) continue;
        now.can_freeze = true;
        is = is and if (x.speeds.undriven(one)) |speed| speed.paused else false;
    }
    now.frozen = now.can_freeze and is;
}

/// Who they're of, each once, in `tops`, till the next call.
pub fn topsOf(x: *Actions, scene: W.Scene, v: W.SceneView, all: []const W.Pick) error{OutOfMemory}![]const W.EntityId {
    x.tops.clearRetainingCapacity();
    for (all) |pick| {
        // Everything's under it, and what's on it has its own controls
        if (pick.entity == W.game_entity) continue;
        const whole = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, x.tops.items, whole) == null) try x.tops.append(x.a, whole);
    }
    return x.tops.items;
}

/// Whether it's one of `tops`, or on one.
fn isUnder(scene: W.Scene, v: W.SceneView, entity: W.EntityId, tops: []const W.EntityId) bool {
    var at = entity;
    // A game can have two under each other
    for (0..256) |_| {
        if (std.mem.findScalar(W.EntityId, tops, at) != null) return true;
        const parent = scene.components(W.Parent).read(v, at) orelse return false;
        if (parent.entity == at) return false;
        at = parent.entity;
    }
    return false;
}

pub const Top = struct {
    name: []const u8,
    kind: []const u8,

    /// Nothing's selected.
    is_none: bool = false,

    /// What only makes sense for something that's somewhere.
    has_place: bool,

    /// Cameras are reset another way.
    can_reset: bool = true,
};

/// Its two lines, for more buttons. `deselect` goes last on the second.
pub const Lines = struct { name: Ui.View, kind: Ui.View };

/// The name of what's selected, then its kind, each with what can be done to it.
pub fn top(x: *Actions, ui: Ui.View, of: Top) Lines {
    const now = x.now;
    const tone: Ui.Tone = if (of.is_none) .quiet else .plain;
    const name = ui.with(.{ .key = .from("who"), .tone = tone }).subject(of.name);
    if (of.has_place) name.with(.{ .key = .from("freeze"), .enabled = now.can_freeze, .on = now.frozen, .icon = .from("snowflake"), .tip = .from(if (now.frozen) "Unfreeze" else "Freeze in place") }).button("", .init(x, freeze));
    if (of.can_reset) name.with(.{ .key = .from("all back"), .enabled = now.edited, .icon = .from("rotate-ccw"), .tip = .from("Reset everything on it") }).button("", .init(x, reset));
    if (of.has_place) name.with(.{ .key = .from("rest"), .enabled = now.can_rest, .icon = .from("person-standing"), .tip = .from("Rest pose") }).button("", .init(x, restPose));
    const kind = ui.with(.{ .key = .from("what"), .size = .small, .tone = tone }).subject(of.kind);
    if (of.has_place) kind.with(.{ .key = .from("parent"), .enabled = now.above, .icon = .from("corner-left-up"), .tip = .from("Select parent") }).button("", .init(x, pickParents));
    return .{ .name = name, .kind = kind };
}

/// A button that does, for the end of `kind`.
pub fn deselect(x: *Actions, kind: Ui.View, enabled: bool) void {
    kind.with(.{ .key = .from("clear"), .enabled = enabled, .icon = .from("x"), .tip = .from("Deselect") }).button("", .init(x, clear));
}

pub fn freeze(x: *Actions) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const on = !x.now.frozen;
    for (x.topsOf(scene, v, x.picks()) catch return) |one| {
        const range = x.ranges.read(v, one) orelse continue;
        if (!range.pauses) continue;
        var to: W.Speed = x.speeds.undriven(one) orelse .{};
        to.paused = on;
        x.speeds.set(one, to) catch |err| std.log.warn("can't freeze {d}: {t}", .{ @backingInt(one), err });
    }
    x.steps.did(if (on) "Freeze" else "Unfreeze");
}

/// Undoes every edit to the selected and what's under them, as one step.
pub fn reset(x: *Actions) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picks()) catch return;
    for (v.edits()) |one| if (isUnder(scene, v, one.entity, tops)) Changes.resetOf(scene, &.{one});
    x.steps.did("Reset");
}

/// Each bone of the selected where it rests, but for roots, which stay where they are.
pub fn restPose(x: *Actions) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picks()) catch return;
    var edits: std.ArrayList(W.BoneOverride) = .empty;
    defer edits.deinit(x.a);
    for (v.having(W.Skeleton)) |one| {
        if (std.mem.findScalar(W.EntityId, tops, pose.topOf(scene, v, one)) == null) continue;
        edits.clearRetainingCapacity();
        for (pose.bonesOf(scene, v, one)) |b| {
            if (b.parent.get() == null) continue;
            const t = pose.transformOf(b.rest.get() orelse continue);
            edits.append(x.a, .{ .bone = b.id, .mode = .pinned, .position = .from(t.position), .rotation = .from(t.rotation), .scale = .from(t.scale) }) catch return;
        }
        if (edits.items.len == 0) continue;
        pose.set(scene, one, edits.items, pose.chainsOf(scene, v, one)) catch |err| std.log.warn("can't pose it: {t}", .{err});
    }
    x.steps.did("Rest pose");
}

pub fn clear(x: *Actions) void {
    x.api.scene().selection().set(&.{});
}

/// The parent of `pick`: another bone, its own entity, or what that's attached to.
fn above(scene: W.Scene, v: W.SceneView, pick: W.Pick) ?W.Pick {
    if (pick.part.get()) |id| {
        const on = pose.parentOf(pose.bonesOf(scene, v, pick.entity), id) orelse return .{ .entity = pick.entity };
        return .{ .entity = pick.entity, .part = .from(on) };
    }
    const parent = scene.components(W.Parent).read(v, pick.entity) orelse return null;
    if (parent.entity == pick.entity or parent.entity == W.game_entity) return null;
    return .{ .entity = parent.entity, .part = parent.bone };
}

/// Ones without a parent stay.
pub fn pickParents(x: *Actions) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var out: std.ArrayList(W.Pick) = .empty;
    defer out.deinit(x.a);
    for (x.picks()) |pick| {
        const to = above(scene, v, pick) orelse pick;
        const is_in = for (out.items) |one| {
            if (pose.isSame(one, to)) break true;
        } else false;
        if (!is_in) out.append(x.a, to) catch return;
    }
    scene.selection().set(@as([]const W.Pick, out.items));
}
