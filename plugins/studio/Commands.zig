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

/// Who the picks are of, each once. Reused, so looking doesn't allocate.
tops: std.ArrayList(W.EntityId) = .empty,

pub const Now = struct {
    any: bool = false,

    /// Some of it isn't a camera.
    things: bool = false,

    /// Just the camera Studio shows.
    active: bool = false,

    /// Just a camera Studio can show instead.
    can_show: bool = false,

    /// Just a camera the game can be drawn from instead, apart from Studio's picture.
    can_draw: bool = false,

    /// Studio's picture is apart from the game's.
    apart: bool = false,

    /// The game can be drawn from another camera.
    can_switch: bool = false,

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

/// Whether it's anywhere to be orbited.
fn hasPlace(scene: W.Scene, v: W.SceneView, pick: W.Pick) bool {
    return pick.part.get() != null or scene.components(W.Transform).read(v, pick.entity) != null or scene.components(W.Bounds).read(v, pick.entity) != null;
}

fn read(x: *Commands) !Now {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    const c = x.camera.mover;
    const picks = x.picker.all();
    const active = c.pictured();
    var now: Now = .{ .any = picks.len > 0, .can_fly = active != null and c.isPossible(), .flies = c.flies(), .orbits = c.orbits() };
    for (picks) |pick| {
        if (!Camera.isCamera(v, pick.entity) and hasPlace(scene, v, pick)) now.things = true;
        if (above(scene, v, pick) != null) now.above = true;
    }
    now.active = picks.len == 1 and active == picks[0].entity;
    const shows = scene.components(W.ActiveCameraOverride);
    now.instead = shows.read(v, W.game_entity) != null;
    const one_camera = picks.len == 1 and Camera.isCamera(v, picks[0].entity);
    now.apart = x.api.cameras().canShow();
    now.can_switch = shows.applied() == .yes;
    const can_draw = one_camera and x.api.cameras().active() != picks[0].entity and shows.applied() == .yes;
    now.can_draw = now.apart and can_draw;
    now.can_show = if (now.apart) one_camera and !now.active else can_draw;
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
    if (scene.components(W.SkeletonOverride).applied() == .yes) for (v.having(W.Skeleton)) |one| {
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
        ui.with(.{ .key = .from("face"), .enabled = now.things and now.can_fly }).command("Face this", x.keys.now.face.slice(), .init(x.camera.mover, Mover.face));
        ui.line();
        ui.with(.{ .key = .from("parent"), .enabled = now.above }).command("Select parent", &.{}, .init(x, pickParents));
    }
    if (!now.active or now.can_show) ui.with(.{ .key = .from("show"), .enabled = now.can_show }).command("Show this camera", &.{}, .init(x, show));
    if (now.can_draw) ui.with(.{ .key = .from("draw") }).command("Show in the game", &.{}, .init(x, showInGame));
    if (now.instead) ui.with(.{ .key = .from("unshow") }).command(if (now.apart) "Stop showing in the game" else "Show the game's camera", &.{}, .init(x, showGames));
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
    ui.with(.{ .key = .from("reset"), .enabled = x.camera.canReset(&.{c.pictured() orelse W.game_entity}) }).command("Reset", &.{}, .init(x.camera, Camera.resetActive));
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
        (if (one.kind == .state) scene.removeNamed(one.entity, name) else scene.letGoNamed(one.entity, name)) catch |err| std.log.warn("can't reset {s}: {t}", .{ name, err });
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

/// Who they're of, each once, in `tops`, till the next call.
fn topsOf(x: *Commands, scene: W.Scene, v: W.SceneView, picks: []const W.Pick) ![]const W.EntityId {
    x.tops.clearRetainingCapacity();
    for (picks) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, x.tops.items, top) == null) try x.tops.append(x.a, top);
    }
    return x.tops.items;
}

/// In Studio's picture.
pub fn show(x: *Commands) void {
    const picks = x.picker.all();
    if (picks.len == 1) x.lookThrough(picks[0].entity);
}

/// The game's own picture is all there is where its plugin can't draw another.
pub fn lookThrough(x: *Commands, camera: W.EntityId) void {
    if (!x.api.cameras().canShow()) return x.drawFrom(camera);
    const scene = x.api.scene();
    // Its own, while it's drawn from that, is the game's picture
    const is_games = scene.components(W.ActiveCameraOverride).undriven(W.game_entity) == null and x.api.cameras().active() == camera;
    x.camera.mover.choose(if (is_games) null else camera);
}

/// Has the game drawn from `camera`.
pub fn drawFrom(x: *Commands, camera: W.EntityId) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const games = scene.components(W.ActiveCamera).read(v, W.game_entity) orelse return;
    if (games.camera == camera) return x.showGames();
    const shows = scene.components(W.ActiveCameraOverride);
    if (shows.applied() != .yes) return;
    shows.set(W.game_entity, .{ .camera = camera }) catch |err| return std.log.warn("can't show the camera: {t}", .{err});
    x.steps.did("Show in the game");
}

/// In place of the game's.
pub fn showInGame(x: *Commands) void {
    const picks = x.picker.all();
    if (picks.len == 1) x.drawFrom(picks[0].entity);
}

pub fn showGames(x: *Commands) void {
    x.api.scene().components(W.ActiveCameraOverride).remove(W.game_entity) catch {};
    x.steps.did("Show the game's camera");
}

/// A copy of the picked camera, or of the one shown.
pub fn addCamera(x: *Commands) void {
    const picks = x.picker.all();
    if (picks.len == 1 and x.isCamera(picks[0].entity)) x.add(picks[0].entity) else x.addShown();
}

pub fn addShown(x: *Commands) void {
    x.add(x.camera.mover.pictured());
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
    for (v.having(W.AddedCamera)) |e| {
        const one = added.read(v, e) orelse continue;
        if (one.key != key) continue;
        x.waiting = null;
        x.picker.set(@as([]const W.Pick, &.{.{ .entity = e }}));
        x.lookThrough(e);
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
