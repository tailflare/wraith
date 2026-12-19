//! Commands for everything selected in Studio, used by its buttons and right-click menus. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const Keys = @import("shared_settings").Keys;
const Settings = @import("wraith_studio").Wraith.Studio;
const Camera = @import("Camera.zig");
const Freecam = @import("Freecam.zig");
const pose = @import("pose.zig");
const Speed = @import("Speed.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Commands = @This();

a: std.mem.Allocator,
api: W.Api,
picker: W.Picker,
camera: *Camera,
speed: *Speed,
steps: *Steps,

/// The picture's, as the player has them.
keys: Keys(Settings.PictureKeys),

/// The last answer.
now: Now = .{},

/// Who the picks are of, each once, kept between looks so they don't allocate.
tops: std.ArrayList(W.EntityId) = .empty,

pub const Now = struct {
    any: bool = false,

    /// Some of it isn't a camera.
    things: bool = false,

    /// Just the camera the game's seen from.
    active: bool = false,

    can_freeze: bool = false,
    frozen: bool = false,

    /// Whether any bone of its entity is posed.
    posed: bool = false,

    /// Any of it is on something else.
    above: bool = false,
    can_fly: bool = false,
    doing: Freecam.Doing = .off,
    orbits: bool = false,
};

pub fn deinit(x: *Commands) void {
    x.tops.deinit(x.a);
    x.keys.deinit();
}

/// Reads it again. True if it's changed.
pub fn look(x: *Commands) bool {
    const was = x.now;
    x.now = x.read() catch .{};
    return !std.meta.eql(was, x.now);
}

fn read(x: *Commands) !Now {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    const c = x.camera.freecam;
    const picks = x.picker.all().slice();
    const active = c.activeCamera();
    var now: Now = .{ .any = picks.len > 0, .can_fly = active != null and c.isPossible(), .doing = c.doing.load(.acquire), .orbits = c.orbits.load(.acquire) };
    for (picks) |pick| {
        if (scene.components(W.Camera).read(v, pick.entity) == null) now.things = true;
        if (above(scene, v, pick) != null) now.above = true;
    }
    now.active = picks.len == 1 and active == picks[0].entity;
    const tops = try x.topsOf(scene, v, picks);
    const frozen = x.speed.frozen(v, tops);
    now.can_freeze = frozen.can;
    now.frozen = frozen.is;
    for (v.having(.from("Wraith.SkeletonOverride")).slice()) |one| {
        if (pose.isPosed(scene, v, one) and std.mem.findScalar(W.EntityId, tops, pose.topOf(scene, v, one)) != null) now.posed = true;
    }
    return now;
}

/// Adds all of them, for a panel that shows the selection.
pub fn put(x: *Commands, ui: Ui.View) void {
    _ = x.look();
    const now = x.now;
    if (now.active) {
        x.flying(ui);
        ui.line();
    } else {
        ui.with(.{ .key = .from("focus"), .enabled = now.things and now.can_fly, .tip = .from("") }).command(.from("Orbit this"), x.keys.now.orbit, .init(x, focus));
        ui.line();
        ui.with(.{ .key = .from("parent"), .enabled = now.above }).command(.from("Select parent"), .empty, .init(x, pickParents));
    }
    ui.with(.{ .key = .from("clear"), .enabled = now.any }).command(.from("Deselect"), .empty, .init(x, clear));
    if (now.active) return;
    ui.line();
    ui.with(.{ .key = .from("freeze"), .enabled = now.can_freeze, .on = now.frozen, .tip = .from("") }).command(.from("Freeze"), .empty, .init(x, freeze));
}

/// Adds the active camera's.
pub fn flying(x: *Commands, ui: Ui.View) void {
    const c = x.camera.freecam;
    const now = x.now;
    const flies = ui.with(.{ .key = .from("fly"), .enabled = now.can_fly });
    if (now.doing == .flying) flies.command(.from("Park"), .empty, .init(c, Freecam.park)) else flies.command(.from("Fly"), .empty, .init(c, Freecam.fly));
    ui.with(.{ .key = .from("give"), .enabled = now.doing != .off }).command(.from("Give back"), .empty, .init(c, Freecam.giveBack));
    ui.line();
    ui.with(.{ .key = .from("free"), .enabled = now.can_fly, .on = !now.orbits }).command(.from("Free"), .empty, .init(c, Freecam.goFree));
    ui.with(.{ .key = .from("orbit"), .enabled = now.can_fly and (now.orbits or now.things), .on = now.orbits }).command(.from("Orbit"), .empty, .init(c, Freecam.goAround));
    ui.with(.{ .key = .from("level"), .enabled = now.can_fly }).command(.from("Level"), .empty, .init(c, Freecam.level));
}

/// The camera orbits where the selection is now.
pub fn focus(x: *Commands) void {
    const c = x.camera.freecam;
    if (!c.isPossible() or !c.hasPicks()) return;
    c.setAround(.picks);
}

pub fn freeze(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picker.all().slice()) catch return;
    x.speed.freeze(v, tops, !x.now.frozen);
}

pub fn resetPose(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picker.all().slice()) catch return;
    for (v.having(.from("Wraith.SkeletonOverride")).slice()) |one| {
        if (std.mem.findScalar(W.EntityId, tops, pose.topOf(scene, v, one)) == null) continue;
        pose.set(scene, one, &.{}, &.{}) catch |err| std.log.warn("can't restore it: {t}", .{err});
    }
    x.steps.did("Reset pose");
}

/// Who they're of, each once, in `tops`, till the next call.
fn topsOf(x: *Commands, scene: W.Scene, v: W.SceneView, picks: []const W.Pick) ![]const W.EntityId {
    x.tops.clearRetainingCapacity();
    for (picks) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, x.tops.items, top) == null) try x.tops.append(x.a, top);
    }
    return x.tops.items;
}

pub fn clear(x: *Commands) void {
    x.picker.set(.empty);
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
pub fn pickParents(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var out: std.ArrayList(W.Pick) = .empty;
    defer out.deinit(x.a);
    for (x.picker.all().slice()) |pick| {
        const to = above(scene, v, pick) orelse pick;
        const is_in = for (out.items) |one| {
            if (pose.isSame(one, to)) break true;
        } else false;
        if (!is_in) out.append(x.a, to) catch return;
    }
    x.picker.set(.from(@as([]const W.Pick, out.items)));
}
