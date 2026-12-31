//! Commands for everything selected in Studio, used by its buttons and right-click menus. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const Keys = @import("shared_settings").Keys;
const Pool = @import("lib_memory").Pool;
const Settings = @import("wraith_studio").Wraith.Studio;
const Actions = @import("plugins_shared").Actions;
const CameraViews = @import("plugins_shared").CameraViews;
const Changes = @import("plugins_shared").Changes;
const Flight = @import("plugins_shared").Flight;
const Flights = @import("plugins_shared").Flights;
const pose = @import("plugins_shared").pose;
const Steps = @import("plugins_shared").Steps;
const Strip = @import("plugins_shared").Strip;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Commands = @This();

a: std.mem.Allocator,
api: W.Api,

/// None till Studio's first shown.
tool: W.Tool = .none,

selection: W.Selection,
flights: *Flights,
views: *CameraViews,
steps: *Steps,

/// What the workbench has too.
actions: Actions,

changes: Changes,

/// The views', as the player has them.
keys: Keys(Settings.PictureKeys),

/// The last answer.
now: Now = .{},

/// For the commands that add things.
makings: Pool(Making),

/// An added camera to pick once it's made, by its key.
waiting: ?u32 = null,

/// Moves the view that's to show it. Null for one of its own.
waiting_in: ?*Flight = null,

pub const Now = struct {
    any: bool = false,

    /// Some of it isn't a camera.
    things: bool = false,

    /// Just the camera of the view last used.
    active: bool = false,

    /// Just a camera with a view that isn't the last used.
    can_open: bool = false,

    /// Just a camera the game can be drawn from instead.
    can_draw: bool = false,

    /// Any camera can have a view, not only the game's.
    apart: bool = false,

    /// The game can be drawn from another camera.
    can_switch: bool = false,

    /// Another camera's shown in place of the game's.
    instead: bool = false,

    /// Cameras can be added, and the one picked copied.
    can_add: bool = false,

    /// Which kinds can be made, by their names.
    makes: u64 = 0,

    /// Some of it was made or added, so can be deleted.
    made: bool = false,

    can_fly: bool = false,
};

pub fn deinit(x: *Commands) void {
    x.actions.deinit();
    x.changes.deinit();
    x.keys.deinit();
    x.makings.deinit();
}

/// Reads it again. True if it's changed.
pub fn look(x: *Commands) bool {
    const was, const could = .{ x.now, x.actions.now };
    x.now = x.read() catch .{};
    x.actions.look();
    return !std.meta.eql(was, x.now) or !std.meta.eql(could, x.actions.now);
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
    const c = x.flights.now();
    const picks = x.selection.all();
    const active = c.camera();
    var now: Now = .{ .any = picks.len > 0, .can_fly = active != null and c.isPossible() };
    for (picks) |pick| if (!pose.isCamera(v, pick.entity) and hasPlace(scene, v, pick)) {
        now.things = true;
    };
    now.active = picks.len == 1 and active == picks[0].entity;
    const shows = scene.components(W.ActiveCameraOverride);
    now.instead = shows.read(v, W.game_entity) != null;
    const one_camera = picks.len == 1 and pose.isCamera(v, picks[0].entity);
    now.apart = x.api.cameras().canShow();
    now.can_switch = shows.applied() == .yes;
    const is_games = one_camera and x.api.cameras().active() == picks[0].entity;
    now.can_open = one_camera and !now.active and (now.apart or is_games);
    now.can_draw = one_camera and !is_games and now.can_switch;
    now.can_add = scene.components(W.AddedCameras).applied() == .yes;
    if (x.waiting) |key| x.pickAdded(scene, v, key);
    for (v.types()) |*t| if (t.canMake) {
        now.makes = std.hash.Wyhash.hash(now.makes, t.name.slice());
    };
    for (try x.actions.topsOf(scene, v, picks)) |top| if (scene.components(W.Created).read(v, top) != null or scene.components(W.AddedCamera).read(v, top) != null) {
        now.made = true;
    };
    return now;
}

/// Adds all of them, for a panel that shows the selection.
pub fn put(x: *Commands, ui: Ui.View) void {
    _ = x.look();
    const now = x.now;
    if (now.active) {
        flying(x, x.flights.now(), ui);
        ui.line();
    } else {
        ui.with(.{ .key = .from("focus"), .enabled = now.things and now.can_fly, .tip = .from("") }).command("Orbit this", x.keys.now.orbit.slice(), .init(x, focus));
        ui.with(.{ .key = .from("face"), .enabled = now.things and now.can_fly }).command("Face this", x.keys.now.face.slice(), .init(x, face));
        ui.line();
        ui.with(.{ .key = .from("parent"), .enabled = x.actions.now.above }).command("Select parent", &.{}, .init(&x.actions, Actions.pickParents));
    }
    if (now.can_open) ui.with(.{ .key = .from("open") }).command("Open its view", &.{}, .init(x, openPicked));
    if (now.can_draw) ui.with(.{ .key = .from("draw") }).command("Show in the game", &.{}, .init(x, showInGame));
    if (now.instead) ui.with(.{ .key = .from("unshow") }).command(if (now.apart) "Stop showing in the game" else "Show the game's camera", &.{}, .init(x, showGames));
    ui.line();
    x.adding(ui, "Add ");
    if (now.makes != 0) ui.with(.{ .key = .from("duplicate"), .enabled = now.things }).command("Duplicate", x.keys.now.duplicate.slice(), .init(x, duplicate));
    if (now.makes != 0 or now.can_add) ui.with(.{ .key = .from("delete"), .enabled = now.made }).command("Delete", x.keys.now.delete.slice(), .init(x, delete));
    ui.line();
    ui.with(.{ .key = .from("clear"), .enabled = now.any }).command("Deselect", &.{}, .init(&x.actions, Actions.clear));
    ui.with(.{ .key = .from("reset all"), .enabled = x.hasChanges(), .tip = .from(Changes.reset_tip) }).command("Reset all", &.{}, .init(x, resetAll));
    if (now.active) return;
    ui.line();
    ui.with(.{ .key = .from("freeze"), .enabled = x.actions.now.can_freeze, .on = x.actions.now.frozen, .tip = .from("") }).command("Freeze", &.{}, .init(&x.actions, Actions.freeze));
}

/// Adds a command for each kind that can be added.
pub fn adding(x: *Commands, menu: Ui.View, comptime before: []const u8) void {
    if (x.now.can_add) menu.with(.{ .key = .from("camera"), .icon = .from("video") }).command(if (before.len > 0) before ++ "camera" else "Camera", &.{}, .init(x, addCamera));
    const v = x.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    for (v.types()) |*t| if (t.canMake) {
        const one = Making.create(x, t) catch return;
        const label = std.mem.concat(one.arena.allocator(), u8, &.{ before, one.label }) catch return one.drop();
        if (before.len > 0) label[before.len] = std.ascii.toLower(label[before.len]);
        menu.with(.{ .key = t.name, .icon = t.icon, .tip = t.help }).command(label, &.{}, .owned(one, Making.run, Making.drop));
    };
}

/// A kind to add.
const Making = struct {
    of: *Commands,
    name: []const u8,
    label: []const u8,
    arena: std.heap.ArenaAllocator,

    fn create(x: *Commands, t: *const W.ComponentType) error{OutOfMemory}!*Making {
        const one = try x.makings.take();
        errdefer x.makings.give(one);
        const a = one.arena.allocator();
        one.of = x;
        one.name = try a.dupe(u8, t.name.slice());
        one.label = try a.dupe(u8, t.label.slice());
        return one;
    }

    fn drop(m: *Making) void {
        m.of.makings.give(m);
    }

    fn run(m: *Making) void {
        const x = m.of;
        const scene = x.api.scene();
        const e = scene.createNamed(m.name, x.newPlace()) catch |err| return std.log.warn("can't add {s}: {t}", .{ m.label, err });
        x.selection.set(@as([]const W.Pick, &.{.{ .entity = e }}));
        const title = std.fmt.allocPrint(x.a, "Add {s}", .{m.label}) catch return x.steps.did("Add");
        defer x.a.free(title);
        x.steps.did(title);
    }
};

/// Where the active pick is, or else the first character, or else in front of the camera. Level.
fn newPlace(x: *Commands) W.Transform {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    const picks = x.selection.all();
    if (picks.len > 0) if (levelAt(scene, v, pose.topOf(scene, v, picks[picks.len - 1].entity))) |at| return at;
    for (v.having(W.Character)) |one| if (levelAt(scene, v, one)) |at| return at;
    return x.ahead();
}

/// Null for a camera, as what's in it can't be seen.
fn levelAt(scene: W.Scene, v: W.SceneView, entity: W.EntityId) ?W.Transform {
    if (pose.isCamera(v, entity)) return null;
    const at = scene.components(W.Transform).read(v, entity) orelse return null;
    return v.fromWraith(W.game_entity, .{ .position = v.toWraith(entity, at.*).position });
}

/// In front of the camera of the view last used, level.
fn ahead(x: *Commands) W.Transform {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    const camera = x.flights.now().camera() orelse return .{};
    const from = v.toWraith(camera, (scene.components(W.Transform).read(v, camera) orelse return .{}).*);
    return v.fromWraith(W.game_entity, .{ .position = from.position.add(from.rotation.normalize().rotate(.init(0, 0, metres_ahead))) });
}

/// Far enough to see all of a person.
const metres_ahead = 4;

/// Where they are, and picks the copies.
pub fn duplicate(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.actions.topsOf(scene, v, x.selection.all()) catch return;
    var out: std.ArrayList(W.Pick) = .empty;
    defer out.deinit(x.a);
    out.ensureTotalCapacity(x.a, tops.len) catch return;
    var failed: usize = 0;
    for (tops) |top| {
        if (pose.isCamera(v, top)) continue;
        const at: W.Transform = if (scene.components(W.Transform).read(v, top)) |t| t.* else x.ahead();
        const copy = scene.duplicate(top, at) catch |err| {
            std.log.warn("can't duplicate entity {d}: {t}", .{ @backingInt(top), err });
            failed += 1;
            continue;
        };
        out.appendAssumeCapacity(.{ .entity = copy });
    }
    if (failed > 0) _ = x.api.toasts().push(.{
        .kind = .warning,
        .title = .from("Can't duplicate"),
        .text = .from(if (out.items.len > 0) "Some of these can't be made here." else "This can't be made here."),
    });
    if (out.items.len == 0) return;
    x.selection.set(@as([]const W.Pick, out.items));
    x.steps.did("Duplicate");
}

/// Those that were made, and cameras that were added. The rest stay picked.
pub fn delete(x: *Commands) void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const tops = x.actions.topsOf(scene, v, x.selection.all()) catch return;
    var left: std.ArrayList(W.Pick) = .empty;
    defer left.deinit(x.a);
    var cameras: std.ArrayList(W.EntityId) = .empty;
    defer cameras.deinit(x.a);
    var any = false;
    for (tops) |top| {
        if (scene.components(W.AddedCamera).read(v, top) != null) {
            cameras.append(x.a, top) catch return;
            continue;
        }
        if (scene.components(W.Created).read(v, top) == null) {
            left.append(x.a, .{ .entity = top }) catch return;
            continue;
        }
        scene.delete(top) catch |err| {
            std.log.warn("can't delete it: {t}", .{err});
            continue;
        };
        any = true;
    }
    if (cameras.items.len > 0) any = x.deleteCameras(scene, v, cameras.items) or any;
    if (!any) return;
    x.selection.set(@as([]const W.Pick, left.items));
    x.steps.did("Delete");
}

/// Adds what `c`'s camera does.
pub fn flying(x: *Commands, c: *Flight, ui: Ui.View) void {
    const can = c.isPossible();
    const orbits = c.orbits();
    const flies = ui.with(.{ .key = .from("fly"), .enabled = can });
    if (c.flies()) flies.command("Park", &.{}, .init(c, Flight.park)) else flies.command("Fly", &.{}, .init(c, Flight.fly));
    ui.with(.{ .key = .from("reset"), .enabled = x.flights.canReset(&.{c.camera() orelse W.game_entity}) }).command("Reset", &.{}, .init(c, Strip.reset));
    ui.line();
    ui.with(.{ .key = .from("free"), .enabled = can, .on = !orbits }).command("Free", &.{}, .init(c, Flight.goFree));
    ui.with(.{ .key = .from("orbit"), .enabled = can and (orbits or x.now.things), .on = orbits }).command("Orbit", &.{}, .init(c, Flight.goAround));
    ui.with(.{ .key = .from("level"), .enabled = can }).command("Level", &.{}, .init(c, Flight.level));
}

/// The camera orbits where the selection is now.
pub fn focus(x: *Commands) void {
    x.flights.now().goAround();
}

fn face(x: *Commands) void {
    x.flights.now().face();
}

pub fn hasChanges(x: *const Commands) bool {
    return x.changes.any or x.flights.isMoving();
}

/// The cameras go back to the game too.
pub fn resetAll(x: *Commands) void {
    x.steps.finish();
    x.flights.letGo();
    x.changes.reset();
}

fn openPicked(x: *Commands) void {
    const picks = x.selection.all();
    if (picks.len == 1) x.openView(picks[0].entity);
}

/// The game's drawn from it instead where only that can be shown.
pub fn openView(x: *Commands, camera: W.EntityId) void {
    if (!x.views.show(x.tool, camera)) x.drawFrom(camera);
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
    const picks = x.selection.all();
    if (picks.len == 1) x.drawFrom(picks[0].entity);
}

pub fn showGames(x: *Commands) void {
    x.api.scene().components(W.ActiveCameraOverride).remove(W.game_entity) catch {};
    x.steps.did("Show the game's camera");
}

/// A copy of the picked camera, or of the one of the view last used.
pub fn addCamera(x: *Commands) void {
    const picks = x.selection.all();
    if (picks.len == 1 and x.isCamera(picks[0].entity)) x.add(picks[0].entity) else x.add(x.flights.now().camera());
}

/// A copy of the one `flight` moves, which its view then shows.
pub fn addIn(x: *Commands, flight: *Flight) void {
    x.add(flight.camera());
    x.waiting_in = flight;
}

fn isCamera(x: *Commands, entity: W.EntityId) bool {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return false;
    defer v.drop();
    return pose.isCamera(v, entity);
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
    x.waiting_in = null;
}

/// False if none could be.
fn deleteCameras(x: *Commands, scene: W.Scene, v: W.SceneView, gone: []const W.EntityId) bool {
    const added = scene.components(W.AddedCamera);
    const list = scene.components(W.AddedCameras);
    const now: []const W.NewCamera = if (list.read(v, W.game_entity)) |l| l.cameras.slice() else return false;
    var left: std.ArrayList(W.NewCamera) = .empty;
    defer left.deinit(x.a);
    for (now) |c| {
        const goes = for (gone) |e| {
            if (added.read(v, e)) |one| if (one.key == c.key) break true;
        } else false;
        if (!goes) left.append(x.a, c) catch return false;
    }
    if (left.items.len == 0) list.remove(W.game_entity) catch return false else list.set(W.game_entity, .{ .cameras = .from(@as([]const W.NewCamera, left.items)) }) catch return false;
    const shows = scene.components(W.ActiveCameraOverride);
    if (shows.read(v, W.game_entity)) |s| if (std.mem.indexOfScalar(W.EntityId, gone, s.camera) != null) shows.remove(W.game_entity) catch {};
    return true;
}

/// Picks the camera added for `key` and opens its view, once it's there. One undo step.
fn pickAdded(x: *Commands, scene: W.Scene, v: W.SceneView, key: u32) void {
    const added = scene.components(W.AddedCamera);
    for (v.having(W.AddedCamera)) |e| {
        const one = added.read(v, e) orelse continue;
        if (one.key != key) continue;
        x.waiting = null;
        x.selection.set(@as([]const W.Pick, &.{.{ .entity = e }}));
        if (x.waiting_in) |flight| flight.choose(e) else x.openView(e);
        x.waiting_in = null;
        x.steps.did("Add camera");
        return;
    }
}
