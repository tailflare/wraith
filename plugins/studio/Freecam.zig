//! Flies the active camera, then parks it or gives it back. Parking is an undo step.
//! Runs on the game's thread before its update, so the game uses this frame's camera.
//! The cursor stays visible while flying. Holding a mouse button on the game locks it to look around.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const posing = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Studio = @import("wraith_studio").Wraith.Studio;
const Controls = @import("Controls.zig");
const Flight = @import("Flight.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Quat = math.Quat;
const Vec3 = math.Vec3;

const Freecam = @This();

const io = @import("shared_builtin").io;

pub const Doing = enum(u8) {
    /// The game has its camera.
    off,

    /// The player controls it, and it gets all input.
    flying,

    /// It stays, and the game has the input.
    parked,
};

/// Held to do something for as long, by the name of its key's setting.
const Held = enum { forward, back, left, right, up, down, faster, slower, turnLeft, turnRight, lookUp, lookDown, rollLeft, rollRight, zoomIn, zoomOut };

api: W.Api,
a: std.mem.Allocator,
active: W.Components(W.ActiveCamera) = .none,
instead: W.Components(W.ActiveCameraOverride) = .none,
cameras: W.Components(W.Camera) = .none,
places: W.Components(W.Transform) = .none,
boxes: W.Components(W.Bounds) = .none,
flying: W.Setting(Studio.Flying) = .none,
bound: W.Setting(Studio.CameraKeys) = .none,

/// What the player wants, done before the next update.
wanted: atomic.Value(Doing) = .init(.off),

doing: atomic.Value(Doing) = .init(.off),

/// The mode it takes the input by counts, as the bar's isn't open over it.
has_input: atomic.Value(bool) = .init(false),

/// The mouse turns it, as its button's held.
looking: atomic.Value(bool) = .init(false),

/// Studio's window turns it, from its picture.
aimed: atomic.Value(bool) = .init(false),

/// What was wanted before that.
before_aim: atomic.Value(Doing) = .init(.off),

/// The button went down on the game, so it starts turning next frame.
wants_look: atomic.Value(bool) = .init(false),

/// The mouse was over the game last frame, not over any UI, and the game was visible.
over: atomic.Value(bool) = .init(false),

drawn: atomic.Value(bool) = .init(false),

/// For `look_mode`, which the render thread pushes. Null while it isn't turning.
look_lock: std.Io.Mutex = .init,

look_mode: ?W.PushedMode = null,

/// For what follows, from any thread.
lock: std.Io.Mutex = .init,

feel: Studio.Flying = .{},
controls: Controls = .{},

/// How many of its keys are down.
held: std.enums.EnumArray(Held, u8) = .initFill(0),

/// How far the mouse has moved since the last step, in pixels, and the wheel in notches.
mouse: [2]f32 = .{ 0, 0 },

wheel: f32 = 0,

/// The wheel over Studio's picture without a button, in notches. Always moves closer.
scrolled: f32 = 0,

levels: bool = false,
goes_back: bool = false,

/// What the panel asks for, in radians.
fov_wanted: ?f32 = null,

/// The position the panel asked for, as in `place`.
place_wanted: ?Vec3 = null,

/// And the rotation, as in `Flight.Pose.angles`.
angles_wanted: ?Vec3 = null,

/// As the last step left it, for the panel.
fov: ?f32 = null,

place: ?Place = null,

/// It's to go around `pivot` rather than fly freely.
orbits: atomic.Value(bool) = .init(false),

/// What to orbit next, and where on the entity. Guarded by `lock`.
around_wanted: ?Around = null,

point_wanted: ?Vec3 = null,
distance_wanted: ?f32 = null,

/// The current or last orbit point, or null if there never was one. Guarded by `lock`.
pivot: ?Pivot = null,

/// Studio's, for the selection.
picker: W.Picker = .none,

// The game's thread's

/// When parked, it moves until this time, to get to where it was asked to be.
moves_till: f64 = 0,

mode: W.PushedMode = .none,
mode_is: W.InputMode = .{},
layer: Skry.Owned = .none,
stepped: f64 = 0,
camera: ?W.EntityId = null,
drive: W.Drive(W.Transform) = .none,
zoom: W.Drive(W.Camera) = .none,

/// The flown camera's, which flying leaves alone.
scale: Vec3 = .{ .x = 1, .y = 1, .z = 1 },

flight: Flight = undefined,

/// From a camera that looks along +Z with +Y up to how the game has one.
axes: Quat = .identity,

/// Where the flight before this one, and this one, started.
before: ?Start = null,

start_: ?Start = null,
parked: std.ArrayList(W.EntityId) = .empty,

// From the host

ticks: Skry.Owned = .none,
hears: Skry.Owned = .none,
frames: Skry.Owned = .none,
of_settings: [2]Skry.Owned = @splat(.none),
keys: W.InputContext = .none,
flying_keys: W.InputContext = .none,

/// The same that are held, in tools' windows too, while it's `aimed`.
window_keys: W.InputContext = .none,

pub const Around = union(enum) {
    picks,
    one: W.Pick,
};

/// A fixed point in Wraith's space, and how far away it is, in metres.
pub const Pivot = struct { at: Vec3, distance: f32 };

/// In its world's own space, where it's told to be.
pub const Place = struct {
    at: Vec3,

    /// As `Flight.Pose.angles`, but within half a turn.
    angles: Vec3,
};

const Start = struct { camera: W.EntityId, pose: Flight.Pose };

const group = "Wraith.Studio.CameraKeys.";

pub fn start(c: *Freecam) !void {
    const scene = c.api.scene();
    c.active = scene.components(W.ActiveCamera);
    c.instead = scene.components(W.ActiveCameraOverride);
    c.cameras = scene.components(W.Camera);
    c.places = scene.components(W.Transform);
    c.boxes = scene.components(W.Bounds);
    c.flying = c.api.settings().of(Studio.Flying);
    c.follow(c.flying.get());
    c.bound = c.api.settings().of(Studio.CameraKeys);
    c.followKeys(c.bound.get());
    c.of_settings = .{ c.flying.changed(.init(c, follow)), c.bound.changed(.init(c, followKeys)) };
    const input = c.api.input();
    c.keys = input.context(false);
    c.flying_keys = input.context(false);
    c.window_keys = input.context(false);
    if (c.of_settings[0].table == null or c.of_settings[1].table == null or c.keys.table == null or c.flying_keys.table == null or c.window_keys.table == null) return error.Closing;
    _ = try c.keys.bindKey(.from(group ++ "fly"), .{ .inTools = false }, .init(c, whenPressed(toggle))).get();
    _ = try c.keys.bindKey(.from(group ++ "reset"), .{ .inTools = false }, .init(c, whenPressed(resetActive))).get();
    inline for (comptime std.enums.values(Held)) |what| {
        _ = try c.flying_keys.bindKey(.from(group ++ @tagName(what)), .{ .inTools = false, .held = true }, .init(c, whileHeld(what))).get();
        _ = try c.window_keys.bindKey(.from(group ++ @tagName(what)), .{ .held = true }, .init(c, whileHeld(what))).get();
    }
    _ = try c.flying_keys.bindKey(.from(group ++ "level"), .{ .inTools = false, .held = true }, .init(c, whenPressed(level))).get();
    _ = try c.flying_keys.bindKey(.from(group ++ "previous"), .{ .inTools = false, .held = true }, .init(c, whenPressed(goBack))).get();
    _ = try c.flying_keys.bindKey(.from(group ++ "orbit"), .{ .inTools = false, .held = true }, .init(c, whenPressed(toggleOrbit))).get();
    _ = try c.flying_keys.bindKey(.from(group ++ "controls"), .{ .inTools = false }, .init(c, whenPressed(toggleControls))).get();
    c.hears = input.observe(.init(c, hear));
    c.ticks = c.api.phases().before(W.Update, .init(c, tick));
    c.frames = c.api.phases().before(W.DrawUi, .init(c, frame));
    if (c.hears.table == null or c.ticks.table == null or c.frames.table == null) return error.Closing;
    c.keys.enable(true);
}

/// The game has its cameras back.
pub fn stop(c: *Freecam) void {
    inline for (.{ &c.keys, &c.flying_keys, &c.window_keys, &c.ticks, &c.frames, &c.hears, &c.of_settings[0], &c.of_settings[1] }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    c.land(false);
    c.giveAllBack();
    c.parked.deinit(c.a);
    c.parked = .empty;
}

// Asked from any thread

pub fn toggle(c: *Freecam) void {
    c.want(if (c.wanted.load(.acquire) == .flying) .parked else .flying);
}

pub fn fly(c: *Freecam) void {
    c.want(.flying);
}

pub fn park(c: *Freecam) void {
    c.want(.parked);
}

/// The game has them back, as their plugin holds them. A flown or parked one stops.
pub fn reset(c: *Freecam, cameras: []const W.EntityId) void {
    const active = c.activeCamera();
    for (cameras) |camera| {
        if (camera == active and c.wanted.load(.acquire) != .off) {
            c.want(.off);
            continue;
        }
        c.places.letGo(camera).check() catch |err| std.log.warn("can't reset the camera: {t}", .{err});
        c.cameras.letGo(camera).check() catch |err| std.log.warn("can't reset the camera: {t}", .{err});
    }
}

fn resetActive(c: *Freecam) void {
    c.reset(&.{c.activeCamera() orelse return});
}

fn want(c: *Freecam, to: Doing) void {
    c.wanted.store(to, .release);
}

/// Studio's window flies the camera while `on`, and sends mouse movement with `dragged`. Parks it after, unless it was already parked.
pub fn aim(c: *Freecam, on: bool) void {
    if (c.aimed.swap(on, .acq_rel) == on) return;
    if (on) {
        {
            c.lock.lockUncancelable(io);
            defer c.lock.unlock(io);
            c.mouse = .{ 0, 0 };
            c.wheel = 0;
            c.scrolled = 0;
        }
        c.before_aim.store(c.wanted.load(.acquire), .release);
        c.flying_keys.enable(false);
        c.letKeysGo();
        c.window_keys.enable(true);
        return c.fly();
    }
    c.window_keys.enable(false);
    c.letKeysGo();
    const before = c.before_aim.load(.acquire);
    // One that never flew hasn't changed
    if (before != .flying) return c.want(if (c.doing.load(.acquire) == .flying) .parked else before);
    c.flying_keys.enable(true);
}

/// A held key's release isn't heard once its context is off.
fn letKeysGo(c: *Freecam) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.held = .initFill(0);
}

/// In pixels, and the wheel in notches.
pub fn dragged(c: *Freecam, x: f32, y: f32, wheel: f32) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.mouse[0] += x;
    c.mouse[1] += y;
    c.wheel += wheel;
}

/// Closer, in notches, while it's `aim`ed.
pub fn scroll(c: *Freecam, notches: f32) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.scrolled += notches;
}

/// How long it takes to get to where it's told to be, in seconds.
pub fn settles(c: *Freecam) f32 {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    return c.feel.smoothing;
}

fn toggleOrbit(c: *Freecam) void {
    if (c.orbits.load(.acquire)) return c.goFree();
    if (c.hasPicks()) return c.goAround();
    _ = c.api.toasts().push(.{ .kind = .info, .title = .from("Nothing to orbit"), .text = .from("Select something to orbit in Studio first.") });
}

pub fn goFree(c: *Freecam) void {
    c.orbits.store(false, .release);
}

/// Orbits the selection, if that isn't only cameras.
pub fn goAround(c: *Freecam) void {
    if (c.hasPicks()) c.setAround(.picks);
}

/// Whether something other than a camera is selected.
pub fn hasPicks(c: *const Freecam) bool {
    if (c.picker.table == null) return false;
    const v = c.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    for (c.picker.all().slice()) |pick| if (pick.entity != W.game_entity and c.cameras.read(v, pick.entity) == null) return true;
    return false;
}

pub fn setAround(c: *Freecam, to: Around) void {
    {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        c.around_wanted = to;
        c.point_wanted = null;
        c.distance_wanted = null;
    }
    c.stay();
}

/// In Wraith's space.
pub fn setPoint(c: *Freecam, to: Vec3) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.point_wanted = to;
    if (c.pivot) |*x| x.at = to;
}

/// In metres.
pub fn setDistance(c: *Freecam, to: f32) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.distance_wanted = to;
    if (c.pivot) |*x| x.distance = to;
}

pub fn pivotNow(c: *Freecam) ?Pivot {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    return c.pivot;
}

/// The game's isn't put anywhere, so it's parked for that.
fn stay(c: *Freecam) void {
    _ = c.wanted.cmpxchgStrong(.off, .parked, .acq_rel, .monotonic);
}

/// Asked to be elsewhere in a way that only a flight can.
fn isAsked(c: *Freecam) bool {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    return c.around_wanted != null or c.point_wanted != null or c.distance_wanted != null or c.angles_wanted != null or c.levels;
}

pub fn level(c: *Freecam) void {
    {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        c.levels = true;
    }
    c.stay();
}

pub fn goBack(c: *Freecam) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.goes_back = true;
}

/// In radians.
pub fn setFov(c: *Freecam, to: f32) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.fov_wanted = to;
}

/// In radians. Null while it isn't flying, or if the game doesn't provide one.
pub fn fovNow(c: *Freecam) ?f32 {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    return c.fov;
}

/// The position, as in `placeNow`.
pub fn setPlace(c: *Freecam, to: Vec3) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.place_wanted = to;
    // So the next drag starts from there
    if (c.place) |*x| x.at = to;
}

/// As `placeNow` has them.
pub fn setAngles(c: *Freecam, to: Vec3) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.angles_wanted = to;
    if (c.place) |*x| x.angles = to;
}

/// How `rotation`, in `camera`'s world, is turned, as `Flight.Pose.angles`.
pub fn anglesOf(v: W.SceneView, camera: W.EntityId, rotation: Quat) Vec3 {
    return axesOf(v, camera).mul(v.toWraith(camera, .{ .position = .zero, .rotation = rotation }).rotation).normalize().angles();
}

/// The other way.
pub fn rotationOf(v: W.SceneView, camera: W.EntityId, angles: Vec3) Quat {
    return v.fromWraith(camera, .{ .position = .zero, .rotation = axesOf(v, camera).inverse().mul(.fromAngles(angles)) }).rotation.normalize();
}

/// Null while it isn't flown.
pub fn placeNow(c: *Freecam) ?Place {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    return c.place;
}

/// The one the game's seen from. Any thread.
pub fn activeCamera(c: *const Freecam) ?W.EntityId {
    const v = c.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return c.activeNow(v);
}

/// Whether anything here can move it.
pub fn isPossible(c: *const Freecam) bool {
    const camera = c.activeCamera() orelse return false;
    return c.places.canSet(camera);
}

fn follow(c: *Freecam, to: Studio.Flying) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.feel = to;
}

fn followKeys(c: *Freecam, to: Studio.CameraKeys) void {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.controls.follow(to);
}

fn toggleControls(c: *Freecam) void {
    var to = to: {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        break :to c.feel;
    };
    to.controls = !to.controls;
    c.flying.set(to);
}

fn whenPressed(comptime function: fn (*Freecam) void) fn (*Freecam, W.InputEvent) void {
    return struct {
        fn heard(c: *Freecam, e: W.InputEvent) void {
            if (e.what.get()) |what| if (what == .press) function(c);
        }
    }.heard;
}

fn whileHeld(comptime what: Held) fn (*Freecam, W.InputEvent) void {
    return struct {
        fn heard(c: *Freecam, e: W.InputEvent) void {
            c.lock.lockUncancelable(io);
            defer c.lock.unlock(io);
            const n = c.held.getPtr(what);
            switch (e.what.get() orelse return) {
                .press => n.* +|= 1,
                // One that was down as it started wasn't counted
                .release => n.* -|= 1,
                else => {},
            }
        }
    }.heard;
}

/// The mouse, whoever is using it.
fn hear(c: *Freecam, e: W.InputEvent) void {
    if (c.doing.load(.acquire) != .flying or e.ours or c.aimed.load(.acquire)) return;
    const always, const button = with: {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        break :with .{ c.feel.look == .always, buttonOf(c.feel.look) };
    };
    const x = switch (e.what.get() orelse return) {
        .press => |control| {
            const pressed = switch (control.get() orelse return) {
                .mouseButton => |b| b,
                else => return,
            };
            if (!always and pressed == button and c.over.load(.acquire)) c.wants_look.store(true, .release);
            return;
        },
        .axis => |x| x,
        else => return,
    };
    const axis = switch (x.control.get() orelse return) {
        .mouseAxis => |axis| axis,
        else => return,
    };
    const turns = c.looking.load(.acquire) or (always and c.has_input.load(.acquire));
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    switch (axis) {
        .moveX => if (turns) {
            c.mouse[0] += x.value;
        },
        .moveY => if (turns) {
            c.mouse[1] += x.value;
        },
        .wheelY => if (turns or c.over.load(.acquire)) {
            c.wheel += x.value;
        },
        else => {},
    }
}

fn buttonOf(look: Studio.LookWith) Ui.MouseButton {
    return switch (look) {
        .middle => .middle,
        .left => .left,
        else => .right,
    };
}

// On the render thread

/// Holds the mouse while its button is down on the game. Pushed above whoever has the mouse, so it works with the bar open.
fn frame(c: *Freecam) void {
    if (!c.drawn.swap(false, .acq_rel)) c.over.store(true, .release);
    const wants = c.wants_look.swap(false, .acq_rel);
    if (!wants and !c.looking.load(.acquire)) return;
    const button = with: {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        break :with buttonOf(c.feel.look);
    };
    const held = c.api.input().isHeld(.of(.{ .mouseButton = button }));
    c.look_lock.lockUncancelable(io);
    defer c.look_lock.unlock(io);
    const mode = c.look_mode orelse return;
    if (!held) return c.stopLooking();
    if (mode.table != null) return;
    c.look_mode = c.api.input().pushMode(.{ .takes = everything, .holdMouse = true }, .from(unheard), .from(ignore));
    c.looking.store(true, .release);
}

/// Under `look_lock`.
fn stopLooking(c: *Freecam) void {
    c.looking.store(false, .release);
    const mode = c.look_mode orelse return;
    if (mode.table != null) mode.drop();
    c.look_mode = .none;
}

fn unheard(_: bool) void {}

fn draw(c: *Freecam, d: Ui.Draw) void {
    c.over.store(d.hovered(), .release);
    c.drawn.store(true, .release);
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    if (c.feel.controls) c.controls.draw(c.api, d, c.feel.look, c.orbits.load(.acquire));
}

// On the game's thread

fn tick(c: *Freecam) void {
    const was = c.doing.load(.acquire);
    var to = c.wanted.load(.acquire);
    if (to == .flying and was != .flying and !c.canFly()) {
        // Unless the player asked for something else in the meantime
        _ = c.wanted.cmpxchgStrong(.flying, was, .acq_rel, .monotonic);
        to = was;
    }
    if (to != was) {
        switch (to) {
            .flying => c.takeOff(),
            .parked => if (was == .flying) c.land(true),
            .off => {
                c.land(false);
                c.giveAllBack();
                c.orbits.store(false, .release);
                c.lock.lockUncancelable(io);
                defer c.lock.unlock(io);
                c.pivot = null;
                c.around_wanted = null;
                c.point_wanted = null;
                c.distance_wanted = null;
                c.angles_wanted = null;
                c.levels = false;
            },
        }
        c.doing.store(to, .release);
    }
    if (to == .flying) c.step(true) else if (to == .parked) c.tend();
}

/// While parked, moves it to where it was asked to be.
fn tend(c: *Freecam) void {
    const now = c.api.time().real();
    if (c.isAsked()) c.moves_till = now + 3 * c.settles() + 0.1;
    if (now < c.moves_till) return c.step(false);
    if (c.camera != null) c.alight(true);
}

/// Says why not, as it'd have all the input and nothing to show for it.
fn canFly(c: *Freecam) bool {
    const why = if (!c.isPossible()) "No plugin can move this game's camera." else blk: {
        const v = c.api.scene().view();
        if (v.table == null) return false;
        defer v.drop();
        if (c.activeNow(v) != null) return true;
        break :blk "The game has no camera right now.";
    };
    _ = c.api.toasts().push(.{ .kind = .warning, .title = .from("Can't fly the camera"), .text = .from(why) });
    return false;
}

fn takeOff(c: *Freecam) void {
    c.before = c.start_ orelse c.before;
    c.start_ = null;
    {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        // Anything Studio's window asked for since then is for this flight
        if (!c.aimed.load(.acquire)) {
            c.held = .initFill(0);
            c.mouse = .{ 0, 0 };
            c.wheel = 0;
            c.scrolled = 0;
        }
        c.levels = false;
        c.goes_back = false;
        c.fov_wanted = null;
        c.place_wanted = null;
        c.angles_wanted = null;
    }
    c.stepped = c.api.time().real();
    c.mode_is = c.modeNow();
    c.mode = c.api.input().pushMode(c.mode_is, .init(c, inputChanged), .from(ignore));
    c.layer = c.api.overlay().add(.under, .init(c, draw));
    c.wants_look.store(false, .release);
    {
        c.look_lock.lockUncancelable(io);
        defer c.look_lock.unlock(io);
        c.look_mode = .none;
    }
    if (!c.aimed.load(.acquire)) c.flying_keys.enable(true);
}

const everything: W.InputDevices = .{ .keyboard = true, .mouse = true, .pads = true };

/// Shows the cursor, unless moving the mouse turns the camera by itself.
fn modeNow(c: *Freecam) W.InputMode {
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    const always = c.feel.look == .always and !c.aimed.load(.acquire);
    return .{ .takes = everything, .cursor = !always, .holdMouse = always };
}

fn inputChanged(c: *Freecam, has: bool) void {
    c.has_input.store(has, .release);
}

/// What it takes is heard by `hear` and its keys.
fn ignore(_: W.InputEvent) void {}

/// The input's the game's again. The camera's left where it is if it's `to_stay`.
fn land(c: *Freecam, to_stay: bool) void {
    if (c.flying_keys.table != null) c.flying_keys.enable(false);
    {
        c.look_lock.lockUncancelable(io);
        defer c.look_lock.unlock(io);
        c.stopLooking();
        c.look_mode = null;
    }
    if (c.layer.table != null) c.layer.drop();
    c.layer = .none;
    if (c.mode.table != null) c.mode.drop();
    c.mode = .none;
    c.has_input.store(false, .release);
    c.alight(to_stay);
}

/// `leave`, with nothing left to show of where it's flown to.
fn alight(c: *Freecam, to_stay: bool) void {
    c.leave(to_stay);
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    c.fov = null;
    c.place = null;
}

/// Done with the camera it's had.
fn leave(c: *Freecam, to_stay: bool) void {
    const camera = c.camera orelse return;
    c.camera = null;
    if (to_stay) stay: {
        c.parked.ensureUnusedCapacity(c.a, 1) catch {
            std.log.err("out of memory, the camera goes back to the game", .{});
            break :stay;
        };
        const v = c.api.scene().view();
        if (v.table == null) break :stay;
        defer v.drop();
        // Set while still driven, so the step starts from where the game had it
        c.places.set(camera, c.placeIn(v, camera)).check() catch break :stay;
        c.places.hold(camera, .from(.pinned)).check() catch {};
        if (c.lensOf(camera)) |lens| {
            c.cameras.set(camera, lens).check() catch {};
            c.cameras.hold(camera, .from(.pinned)).check() catch {};
        }
        if (std.mem.findScalar(W.EntityId, c.parked.items, camera) == null) c.parked.appendAssumeCapacity(camera);
    }
    c.drive.drop();
    c.drive = .none;
    if (c.zoom.table != null) c.zoom.drop();
    c.zoom = .none;
}

fn giveAllBack(c: *Freecam) void {
    // Null if it's gone, or the player took it over
    for (c.parked.items) |camera| {
        c.places.letGo(camera).check() catch {};
        c.cameras.letGo(camera).check() catch {};
    }
    c.parked.clearRetainingCapacity();
}

/// The one the game's seen from.
pub fn activeNow(c: *const Freecam, v: W.SceneView) ?W.EntityId {
    if (c.instead.read(v, W.game_entity)) |x| return x.camera;
    return (c.active.read(v, W.game_entity) orelse return null).camera;
}

/// `flown` by the player, not only on its way.
fn step(c: *Freecam, flown: bool) void {
    if (flown) {
        const mode = c.modeNow();
        if (c.mode.table != null and !std.meta.eql(mode, c.mode_is)) c.mode.set(mode);
        c.mode_is = mode;
    }
    const now = c.api.time().real();
    if (c.camera == null) c.stepped = now;
    const dt: f32 = @floatCast(std.math.clamp(now - c.stepped, 0, 0.1));
    c.stepped = now;
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const camera = c.activeNow(v) orelse return c.leave(false);
    // The game cut to another camera, so continue from there
    if (c.camera != camera) {
        c.leave(!flown);
        if (!c.board(v, camera)) return;
    }
    c.circle(v);
    c.putWhereAsked(v, camera);
    const asked, const feel, const speed, const turned = c.take(dt, flown);
    // So the panel shows it, and changing another setting leaves it
    if (turned) c.flying.set(feel);
    c.flight.step(asked, speed, feel.smoothing, dt);
    {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        c.fov = c.flight.now.fov;
        if (c.flight.around) |x| if (c.point_wanted == null and c.distance_wanted == null) {
            c.pivot = .{ .at = x.centre.add(x.to_offset), .distance = x.to_distance };
        };
        // Keep a newer request for the next one
        if (c.place_wanted == null and c.angles_wanted == null) c.place = .{
            .at = v.fromWraith(camera, .{ .position = c.flight.to.position, .rotation = .identity }).position,
            .angles = Flight.within(c.flight.to.angles),
        };
    }
    c.drive.set(.from(c.placeIn(v, camera)));
    if (c.zoom.table != null) if (c.lensOf(camera)) |lens| c.zoom.set(.from(lens));
}

/// Starts and stops going around something, which is where that is then.
fn circle(c: *Freecam, v: W.SceneView) void {
    const wanted = wanted: {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        defer c.around_wanted = null;
        break :wanted c.around_wanted;
    };
    if (wanted) |to| c.begin(v, to);
    if (!c.orbits.load(.acquire)) {
        if (c.flight.around != null) c.flight.leave();
        return;
    }
    const pivot = c.pivotNow() orelse return c.orbits.store(false, .release);
    if (c.flight.around == null) c.flight.orbit(pivot.at);
}

fn begin(c: *Freecam, v: W.SceneView, wanted: Around) void {
    c.flight.orbit(switch (wanted) {
        .picks => c.middleOfPicks(v),
        .one => |one| c.middleOf(v, one),
    } orelse return);
    {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        const around = &c.flight.around.?;
        c.pivot = .{ .at = around.centre.add(around.to_offset), .distance = around.to_distance };
    }
    c.orbits.store(true, .release);
}

/// Where it's asked to be from Studio's window.
fn putWhereAsked(c: *Freecam, v: W.SceneView, camera: W.EntityId) void {
    const to, const angles = asked: {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        defer c.place_wanted = null;
        defer c.angles_wanted = null;
        if (c.flight.around) |*x| {
            if (c.point_wanted) |at| x.to_offset = at.sub(x.centre);
            if (c.distance_wanted) |far| x.to_distance = Flight.allowed(far);
        }
        c.point_wanted = null;
        c.distance_wanted = null;
        // While orbiting, the target sets its position
        break :asked .{ if (c.flight.around != null) null else c.place_wanted, c.angles_wanted };
    };
    if (angles) |x| c.flight.turnTo(x);
    const place = to orelse return;
    c.flight.to.position = v.toWraith(camera, .{ .position = place, .rotation = .identity }).position;
}

/// The middle of everything selected, in Wraith's space: bones by position, the rest by their box.
fn middleOfPicks(c: *const Freecam, v: W.SceneView) ?Vec3 {
    if (c.picker.table == null) return null;
    var sum: Vec3 = .zero;
    var count: f32 = 0;
    for (c.picker.all().slice()) |pick| {
        sum = sum.add(c.middleOf(v, pick) orelse continue);
        count += 1;
    }
    return if (count > 0) sum.scale(1 / count) else null;
}

fn middleOf(c: *const Freecam, v: W.SceneView, pick: W.Pick) ?Vec3 {
    // It can't go around itself
    if (pick.entity == W.game_entity or c.cameras.raw(pick.entity).get() != null) return null;
    const at: Vec3 = if (pick.part.get()) |id| bone: {
        const scene = c.api.scene();
        const i = posing.indexOf(posing.bonesOf(scene, v, pick.entity), id) orelse return null;
        const worlds = posing.worldsOf(scene, v, pick.entity);
        break :bone if (i < worlds.len) worlds[i].getTranslation() else return null;
    } else if (c.boxes.raw(pick.entity).get()) |box| box.min.lerp(box.max, 0.5) else (c.places.raw(pick.entity).get() orelse return null).position;
    return v.toWraith(pick.entity, .{ .position = at, .rotation = .identity }).position;
}

/// Starts from where `camera` is now. False if that isn't known yet.
fn board(c: *Freecam, v: W.SceneView, camera: W.EntityId) bool {
    const at = c.places.raw(camera).get() orelse return false;
    const drive = c.places.drive(camera);
    if (drive.table == null) return false;
    c.axes = axesOf(v, camera);
    c.scale = at.scale;
    const ours = v.toWraith(camera, at);
    const fov: ?f32 = if (c.cameras.raw(camera).get()) |x| (if (x.fov > 0) x.fov else null) else null;
    c.flight = .at(.of(ours.position, c.axes.mul(ours.rotation), fov));
    c.drive = drive;
    if (fov != null) c.zoom = c.cameras.drive(camera);
    c.camera = camera;
    if (c.start_ == null) c.start_ = .{ .camera = camera, .pose = c.flight.now };
    return true;
}

/// The camera's axes in Wraith's space. Unrotated, it looks along +Z in a left-handed world and -Z in a right-handed one, with +Y up.
fn axesOf(v: W.SceneView, camera: W.EntityId) Quat {
    const z: f32 = if (v.worldOf(camera).leftHanded) 1 else -1;
    const ahead = v.toWraith(camera, .{ .position = .init(0, 0, z), .rotation = .identity }).position.normalize();
    const up = v.toWraith(camera, .{ .position = .init(0, 1, 0), .rotation = .identity }).position.normalize();
    return .fromAxes(up.cross(ahead), up, ahead);
}

/// Where it's flown to, in its world.
fn placeIn(c: *const Freecam, v: W.SceneView, camera: W.EntityId) W.Transform {
    const pose = c.flight.now;
    const there = v.fromWraith(camera, .{ .position = pose.position, .rotation = c.axes.inverse().mul(pose.rotation()) });
    return .{ .position = there.position, .rotation = there.rotation.normalize(), .scale = c.scale };
}

/// The game's camera with the flight's field of view, or null if it has none.
fn lensOf(c: *const Freecam, camera: W.EntityId) ?W.Camera {
    const fov = c.flight.now.fov orelse return null;
    var lens = c.cameras.raw(camera).get() orelse return null;
    lens.fov = fov;
    return lens;
}

/// Takes the input since the last step, the flight settings and speed, and whether the wheel changed it.
fn take(c: *Freecam, dt: f32, flown: bool) struct { Flight.Asked, Studio.Flying, f32, bool } {
    const radians = std.math.pi / 180.0;
    const input = c.api.input();
    const pads: W.PadAxes = if (!input.gameHas(.pad)) input.padAxes(.none).get() orelse std.mem.zeroes(W.PadAxes) else std.mem.zeroes(W.PadAxes);
    c.lock.lockUncancelable(io);
    defer c.lock.unlock(io);
    const is_around = c.flight.around != null;
    const closer = c.scrolled + if (is_around) c.wheel else 0;
    c.scrolled = 0;
    if (is_around) c.wheel = 0;
    const turned = c.wheel != 0;
    if (turned) c.feel.speed = std.math.clamp(c.feel.speed * std.math.pow(f32, 1.2, c.wheel), 0.1, 100);
    c.wheel = 0;
    if (c.levels) c.flight.level();
    c.levels = false;
    if (c.goes_back) if (c.before) |x| if (x.camera == c.camera.?) {
        c.flight.leave();
        c.orbits.store(false, .release);
        c.flight.goTo(x.pose);
    };
    c.goes_back = false;
    if (c.fov_wanted) |x| if (c.flight.to.fov != null) Flight.setFov(&c.flight.to, x);
    c.fov_wanted = null;

    const feel = c.feel;
    if (!flown) return .{ .{}, feel, feel.speed, false };
    const turn = feel.turning * radians * dt;
    const up: f32 = if (feel.inverted) -1 else 1;
    const asked: Flight.Asked = .{
        .move = .init(
            c.way(.right, .left) + past(pads.leftX),
            c.way(.up, .down) + pads.rightTrigger - pads.leftTrigger,
            c.way(.forward, .back) + past(pads.leftY),
        ),
        .turn = .{
            c.mouse[0] * feel.mouse * radians + (c.way(.turnRight, .turnLeft) + past(pads.rightX)) * turn,
            up * (-c.mouse[1] * feel.mouse * radians + past(pads.rightY) * turn) + c.way(.lookUp, .lookDown) * turn,
        },
        .roll = c.way(.rollLeft, .rollRight) * 45 * radians * dt,
        .zoom = c.way(.zoomIn, .zoomOut) * dt,
        .closer = closer,
    };
    c.mouse = .{ 0, 0 };
    return .{ asked, feel, feel.speed * std.math.pow(f32, 4, c.way(.faster, .slower)), turned };
}

/// 1 while `one` is held, -1 while `other` is, and 0 for both. Under the lock.
fn way(c: *const Freecam, one: Held, other: Held) f32 {
    return @as(f32, @floatFromInt(@intFromBool(c.held.get(one) > 0))) - @as(f32, @floatFromInt(@intFromBool(c.held.get(other) > 0)));
}

/// A stick's past where it rests, from 0 there to 1 at its end.
fn past(x: f32) f32 {
    const rest = 0.2;
    return std.math.sign(x) * @max(@abs(x) - rest, 0) / (1 - rest);
}

test past {
    try std.testing.expectEqual(0, past(0.1));
    try std.testing.expectApproxEqAbs(-1, past(-1), 1e-6);
    try std.testing.expectApproxEqAbs(0.5, past(0.6), 1e-6);
}
