//! Commands for everything selected in Studio, used by its buttons and right-click menus. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const Keys = @import("shared_settings").Keys;
const Settings = @import("wraith_studio").Wraith.Studio;
const Camera = @import("Camera.zig");
const Mover = @import("Mover.zig");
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

/// An added camera to pick once it's made, by its key.
waiting: ?u32 = null,

/// Who the picks are of, each once, kept between looks so they don't allocate.
tops: std.ArrayList(W.EntityId) = .empty,

pub const Now = struct {
    any: bool = false,

    /// Some of it isn't a camera.
    things: bool = false,

    /// Just the camera the game's seen from.
    active: bool = false,

    /// Just a camera that can be shown in place of the active one.
    can_show: bool = false,

    /// Another camera's shown in place of the game's.
    instead: bool = false,

    /// Cameras can be added, and the one picked copied.
    can_add: bool = false,

    /// Just a camera that was added.
    added: bool = false,

    can_freeze: bool = false,
    frozen: bool = false,

    /// Whether anything on or under it is edited.
    edited: bool = false,

    /// Some bone of it has a rest pose.
    can_rest: bool = false,

    /// Any of it is on something else.
    above: bool = false,

    can_fly: bool = false,
    flies: bool = false,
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
    const c = x.camera.mover;
    const picks = x.picker.all();
    const active = c.activeCamera();
    var now: Now = .{ .any = picks.len > 0, .can_fly = active != null and c.isPossible(), .flies = c.flies.load(.acquire), .orbits = c.orbits.load(.acquire) };
    for (picks) |pick| {
        if (!Camera.isCamera(v, pick.entity)) now.things = true;
        if (above(scene, v, pick) != null) now.above = true;
    }
    now.active = picks.len == 1 and active == picks[0].entity;
    const shows = scene.components(W.ActiveCameraOverride);
    now.instead = shows.read(v, W.game_entity) != null;
    const one_camera = picks.len == 1 and Camera.isCamera(v, picks[0].entity);
    now.can_show = one_camera and !now.active and shows.applied() == .yes;
    now.can_add = scene.components(W.AddedCameras).applied() == .yes;
    now.added = picks.len == 1 and scene.components(W.AddedCamera).read(v, picks[0].entity) != null;
    if (x.waiting) |key| x.pickAdded(scene, v, key);
    const tops = try x.topsOf(scene, v, picks);
    const frozen = x.speed.frozen(v, tops);
    now.can_freeze = frozen.can;
    now.frozen = frozen.is;
    for (v.edits()) |one| if (isUnder(scene, v, one.entity, tops)) {
        now.edited = true;
        break;
    };
    if (scene.components(W.SkeletonOverride).applied() == .yes) for (v.having("Wraith.Skeleton")) |one| {
        if (std.mem.findScalar(W.EntityId, tops, pose.topOf(scene, v, one)) == null) continue;
        for (pose.bonesOf(scene, v, one)) |b| if (b.parent.get() != null and b.rest.get() != null) {
            now.can_rest = true;
            break;
        };
    };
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
        ui.with(.{ .key = .from("focus"), .enabled = now.things and now.can_fly, .tip = .from("") }).command("Orbit this", x.keys.now.orbit.slice(), .init(x, focus));
        ui.line();
        ui.with(.{ .key = .from("parent"), .enabled = now.above }).command("Select parent", &.{}, .init(x, pickParents));
    }
    if (!now.active) ui.with(.{ .key = .from("show"), .enabled = now.can_show }).command("Show this camera", &.{}, .init(x, show));
    if (now.instead) ui.with(.{ .key = .from("unshow") }).command("Show the game's camera", &.{}, .init(x, showGames));
    ui.line();
    ui.with(.{ .key = .from("add"), .enabled = now.can_add }).command("Add camera", &.{}, .init(x, addCamera));
    if (now.added) ui.with(.{ .key = .from("unadd") }).command("Remove camera", &.{}, .init(x, removeCamera));
    ui.line();
    ui.with(.{ .key = .from("clear"), .enabled = now.any }).command("Deselect", &.{}, .init(x, clear));
    if (now.active) return;
    ui.line();
    ui.with(.{ .key = .from("freeze"), .enabled = now.can_freeze, .on = now.frozen, .tip = .from("") }).command("Freeze", &.{}, .init(x, freeze));
}

/// Adds the active camera's.
pub fn flying(x: *Commands, ui: Ui.View) void {
    const c = x.camera.mover;
    const now = x.now;
    const flies = ui.with(.{ .key = .from("fly"), .enabled = now.can_fly });
    if (now.flies) flies.command("Park", &.{}, .init(c, Mover.park)) else flies.command("Fly", &.{}, .init(c, Mover.fly));
    ui.with(.{ .key = .from("reset"), .enabled = x.camera.canReset(&.{c.activeCamera() orelse W.game_entity}) }).command("Reset", &.{}, .init(x.camera, Camera.resetActive));
    ui.line();
    ui.with(.{ .key = .from("free"), .enabled = now.can_fly, .on = !now.orbits }).command("Free", &.{}, .init(c, Mover.goFree));
    ui.with(.{ .key = .from("orbit"), .enabled = now.can_fly and (now.orbits or now.things), .on = now.orbits }).command("Orbit", &.{}, .init(c, Mover.goAround));
    ui.with(.{ .key = .from("level"), .enabled = now.can_fly }).command("Level", &.{}, .init(c, Mover.level));
}

/// The camera orbits where the selection is now.
pub fn focus(x: *Commands) void {
    const c = x.camera.mover;
    if (!c.isPossible() or !c.hasPicks()) return;
    c.setAround(.picks);
}

pub fn freeze(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picker.all()) catch return;
    x.speed.freeze(v, tops, !x.now.frozen);
}

/// Undoes every edit to the selected and what's under them, as one step.
pub fn reset(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picker.all()) catch return;
    for (v.edits()) |one| {
        if (!isUnder(scene, v, one.entity, tops)) continue;
        const name = one.component.slice();
        (if (one.kind == .state) scene.remove(one.entity, name) else scene.letGo(one.entity, name)) catch |err| std.log.warn("can't reset {s}: {t}", .{ name, err });
    }
    x.steps.did("Reset");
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

/// Each bone of the selected where it rests, but for roots, which stay where they are.
pub fn restPose(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.topsOf(scene, v, x.picker.all()) catch return;
    var edits: std.ArrayList(W.BoneOverride) = .empty;
    defer edits.deinit(x.a);
    for (v.having("Wraith.Skeleton")) |one| {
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

/// Who they're of, each once, in `tops`, till the next call.
fn topsOf(x: *Commands, scene: W.Scene, v: W.SceneView, picks: []const W.Pick) ![]const W.EntityId {
    x.tops.clearRetainingCapacity();
    for (picks) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, x.tops.items, top) == null) try x.tops.append(x.a, top);
    }
    return x.tops.items;
}

/// In place of the game's.
pub fn show(x: *Commands) void {
    const picks = x.picker.all();
    if (picks.len != 1) return;
    x.api.scene().components(W.ActiveCameraOverride).set(W.game_entity, .{ .camera = picks[0].entity }) catch {};
}

pub fn showGames(x: *Commands) void {
    x.api.scene().components(W.ActiveCameraOverride).remove(W.game_entity) catch {};
}

/// A copy of the picked camera, or of the active one.
pub fn addCamera(x: *Commands) void {
    const picks = x.picker.all();
    x.add(if (picks.len == 1 and x.isCamera(picks[0].entity)) picks[0].entity else null);
}

fn isCamera(x: *Commands, entity: W.EntityId) bool {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return false;
    defer v.drop();
    return Camera.isCamera(v, entity);
}

fn add(x: *Commands, like: ?W.EntityId) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const list = scene.components(W.AddedCameras);
    const now: []const W.NewCamera = if (list.read(v, W.game_entity)) |l| l.cameras.slice() else &.{};
    var key: u32 = 1;
    for (now) |c| key = @max(key, c.key + 1);
    const name = std.fmt.allocPrint(x.a, "Camera {d}", .{key}) catch return;
    defer x.a.free(name);
    const all = x.a.alloc(W.NewCamera, now.len + 1) catch return;
    defer x.a.free(all);
    @memcpy(all[0..now.len], now);
    all[now.len] = .{ .key = key, .name = .from(name), .like = if (like) |e| .from(e) else .none };
    list.set(W.game_entity, .{ .cameras = .from(@as([]const W.NewCamera, all)) }) catch return;
    x.waiting = key;
}

pub fn removeCamera(x: *Commands) void {
    const picks = x.picker.all();
    if (picks.len != 1) return;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const gone = (scene.components(W.AddedCamera).read(v, picks[0].entity) orelse return).key;
    const list = scene.components(W.AddedCameras);
    const now: []const W.NewCamera = if (list.read(v, W.game_entity)) |l| l.cameras.slice() else return;
    var left: std.ArrayList(W.NewCamera) = .empty;
    defer left.deinit(x.a);
    for (now) |c| if (c.key != gone) left.append(x.a, c) catch return;
    if (left.items.len == 0) list.remove(W.game_entity) catch return else list.set(W.game_entity, .{ .cameras = .from(@as([]const W.NewCamera, left.items)) }) catch return;
    const shows = scene.components(W.ActiveCameraOverride);
    if (shows.read(v, W.game_entity)) |s| if (s.camera == picks[0].entity) shows.remove(W.game_entity) catch {};
    x.picker.set(&.{});
    x.steps.did("Remove camera");
}

/// Shows and picks the camera added for `key`, once it's there. One undo step.
fn pickAdded(x: *Commands, scene: W.Scene, v: W.SceneView, key: u32) void {
    const added = scene.components(W.AddedCamera);
    for (v.having("Wraith.AddedCamera")) |e| {
        const one = added.read(v, e) orelse continue;
        if (one.key != key) continue;
        x.waiting = null;
        x.picker.set(@as([]const W.Pick, &.{.{ .entity = e }}));
        const shows = scene.components(W.ActiveCameraOverride);
        if (shows.applied() == .yes) shows.set(W.game_entity, .{ .camera = e }) catch |err| std.log.warn("can't show the new camera: {t}", .{err});
        x.steps.did("Add camera");
        return;
    }
}

pub fn clear(x: *Commands) void {
    x.picker.set(&.{});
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
    for (x.picker.all()) |pick| {
        const to = above(scene, v, pick) orelse pick;
        const is_in = for (out.items) |one| {
            if (pose.isSame(one, to)) break true;
        } else false;
        if (!is_in) out.append(x.a, to) catch return;
    }
    x.picker.set(@as([]const W.Pick, out.items));
}
