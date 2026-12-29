//! Who has the game's camera, over whichever one that is. The newest control drives its place and lens before each update.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Flight = @import("Flight.zig");
const FlyingInput = @import("FlyingInput.zig");
const PluginScene = @import("PluginScene.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Allocator = std.mem.Allocator;

const CameraControls = @This();

a: Allocator,
api: W.Api = .none,
places: W.Components(W.Transform) = .none,
cameras: W.Components(W.Camera) = .none,
active_cameras: W.Components(W.ActiveCamera) = .none,
overrides: W.Components(W.ActiveCameraOverride) = .none,
hands: FlyingInput,
ticks: Skry.Owned = .none,

/// For the controls and flights. Never held while a plugin's code runs.
lock: os.sync.Mutex = .{},

/// The newest last.
all: std.ArrayList(*Control) = .empty,

// The game's thread's

/// Who had the camera last, with a reference.
top: ?*Control = null,

camera: ?W.EntityId = null,
place: W.Drive(W.Transform) = .none,
lens: W.Drive(W.Camera) = .none,

/// The camera's, which moving it leaves alone.
scale: math.Vec3d = .one,

stepped: f64 = 0,

const Steer = @typeInfo(@TypeOf(W.CameraFlight.steer)).@"fn".param_types[1].?;

/// What moves a flight instead of the player's input.
const Steering = struct {
    a: Allocator,
    refs: os.atomic.Value(u32) = .init(1),
    by: Things.Callback(Steer),

    fn unref(s: *Steering) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) s.a.destroy(s);
    }

    /// Null leaves the camera there.
    fn ask(s: *Steering, input: W.FlightInput) ?W.CameraView {
        if (!s.by.enter()) return null;
        var out: ?W.CameraView = null;
        const C = struct { of: *Steering, input: W.FlightInput, out: *?W.CameraView };
        s.by.things.tasks.runInGame(C{ .of = s, .input = input, .out = &out }, struct {
            fn run(c: C) void {
                c.out.* = c.of.by.invoke(.{c.input});
                c.of.by.leave();
            }
        }.run);
        return out;
    }

    /// Waits out a call to it.
    fn end(s: *Steering) void {
        s.by.end();
        s.unref();
    }
};

/// A `Wraith.CameraControl`.
const Control = struct {
    thing: Things.Thing,
    of: *CameraControls,
    title: []const u8,

    // Under the lock

    /// Null for whichever is active.
    chosen: ?W.EntityId = null,

    /// It starts again from where its camera is.
    is_moved: bool = false,

    at: ?W.CameraView = null,

    /// Where it's to be put.
    put: ?W.CameraView = null,

    shown: ?W.DrawnCamera = null,
    moving: ?W.EntityId = null,

    /// With a reference.
    flight: ?*Flown = null,

    pub fn isActive(x: *Control) bool {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.of.all.getLastOrNull() == x;
    }

    pub fn camera(x: *Control) ?W.EntityId {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.moving;
    }

    pub fn view(x: *Control) ?W.CameraView {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.put orelse x.at;
    }

    pub fn set(x: *Control, to: W.CameraView) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.put = to;
    }

    pub fn drawn(x: *Control) ?W.DrawnCamera {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.shown;
    }

    pub fn fly(x: *Control, from: W.FlyFrom) W.CameraFlight {
        const f = Flown.create(x, from) catch |err| {
            if (err == error.OutOfMemory) x.thing.things.say("out of memory to fly the camera", .{});
            return .none;
        };
        return .from(f);
    }

    pub fn choose(x: *Control, to: ?W.EntityId) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (x.chosen == to) return;
        x.chosen = to;
        x.is_moved = true;
        x.at = null;
        x.put = null;
        x.shown = null;
        if (x.flight) |f| f.now = null;
    }

    pub fn drop(x: *Control) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Control);
        const flight = taken: {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            _ = x.of.all.orderedRemove(std.mem.findScalar(*Control, x.of.all.items, x).?);
            break :taken x.takeFlight();
        };
        if (flight) |f| f.thing.unref();
        t.unref();
    }

    /// Its reference is the caller's. Under the lock.
    fn takeFlight(x: *Control) ?*Flown {
        const f = x.flight orelse return null;
        x.flight = null;
        f.control = null;
        return f;
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Control);
        const a = x.of.a;
        a.free(x.title);
        a.destroy(x);
    }
};

/// A `Wraith.CameraFlight`.
const Flown = struct {
    thing: Things.Thing,
    of: *CameraControls,
    from: W.FlyFrom,

    // Under the lock

    /// Null once either's dropped.
    control: ?*Control,

    /// Null until it has a camera, and as it starts over.
    now: ?Flight = null,

    wanted: ?W.CameraView = null,
    notches: f64 = 0,
    steering: ?*Steering = null,

    fn create(control: *Control, from: W.FlyFrom) error{ OutOfMemory, Closing }!*Flown {
        const c = control.of;
        const f = try c.a.create(Flown);
        errdefer c.a.destroy(f);
        // Its holder's reference, and the control's
        f.* = .{ .thing = .{ .things = control.thing.things, .end = end, .destroy = destroy, .refs = .init(2) }, .of = c, .from = from, .control = control };
        const before = placed: {
            c.lock.lock();
            defer c.lock.unlock();
            // It may have ended on another thread
            if (std.mem.findScalar(*Control, c.all.items, control) == null) return error.Closing;
            try f.thing.things.add(&f.thing);
            const before = control.takeFlight();
            control.flight = f;
            break :placed before;
        };
        if (before) |x| x.thing.unref();
        return f;
    }

    pub fn target(f: *Flown) ?W.CameraView {
        f.of.lock.lock();
        defer f.of.lock.unlock();
        if (f.wanted) |x| return x;
        return (f.now orelse return null).to.view();
    }

    pub fn goTo(f: *Flown, to: W.CameraView) void {
        f.of.lock.lock();
        defer f.of.lock.unlock();
        f.wanted = to;
    }

    pub fn mouse(f: *Flown, x: f64, y: f64, wheel: f64) void {
        {
            f.of.lock.lock();
            defer f.of.lock.unlock();
            const control = f.control orelse return;
            if (f.from != .tools or f.of.all.getLastOrNull() != control) return;
        }
        f.of.hands.moveMouse(x, y, wheel);
    }

    pub fn closer(f: *Flown, notches: f64) void {
        f.of.lock.lock();
        defer f.of.lock.unlock();
        f.notches += notches;
    }

    pub fn steer(f: *Flown, by: Steer) void {
        const c = f.of;
        const made: ?*Steering = if (by.table == null) null else c.a.create(Steering) catch {
            by.drop();
            return f.thing.things.say("out of memory to steer the camera", .{});
        };
        if (made) |x| x.* = .{ .a = c.a, .by = .init(f.thing.things, by) };
        const before = swapped: {
            c.lock.lock();
            defer c.lock.unlock();
            // Nothing's there to end it
            if (f.control == null) break :swapped made;
            const before = f.steering;
            f.steering = made;
            break :swapped before;
        };
        if (before) |x| x.end();
    }

    pub fn drop(f: *Flown) void {
        f.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const f = t.as(Flown);
        const steering, const is_held = taken: {
            f.of.lock.lock();
            defer f.of.lock.unlock();
            const steering = f.steering;
            f.steering = null;
            const control = f.control orelse break :taken .{ steering, false };
            break :taken .{ steering, control.takeFlight() != null };
        };
        if (steering) |x| x.end();
        if (is_held) t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const f = t.as(Flown);
        f.of.a.destroy(f);
    }
};

/// `Wraith.Cameras` for one plugin, which is its scene.
pub const Api = opaque {
    fn scene(p: *Api) *PluginScene {
        return @ptrCast(@alignCast(p));
    }

    fn of(p: *Api) *CameraControls {
        return &p.scene().scene.controls;
    }

    pub fn active(p: *Api) ?W.EntityId {
        return p.of().activeNow();
    }

    pub fn canMove(p: *Api) bool {
        const c = p.of();
        return c.places.canSet(c.activeNow() orelse return false);
    }

    pub fn control(p: *Api, title: []const u8) W.CameraControl {
        const x = p.of().add(p.scene().things, title) catch |err| {
            if (err == error.OutOfMemory) p.scene().say("out of memory to control the camera", .{});
            return .none;
        };
        return .from(x);
    }

    pub fn canShow(p: *Api) bool {
        return p.scene().things.display.graphics.cameras.canShow();
    }

    pub fn drawPictures(p: *Api) W.CameraPictures {
        return p.scene().things.display.graphics.cameras.addDrawer(p.scene().things) catch |err| {
            if (err == error.OutOfMemory) p.scene().say("out of memory to draw cameras", .{});
            return .none;
        };
    }
};

/// On the host's plugin's task.
pub fn start(c: *CameraControls, api: W.Api) void {
    c.api = api;
    const scene = api.scene();
    c.places = scene.components(W.Transform);
    c.cameras = scene.components(W.Camera);
    c.active_cameras = scene.components(W.ActiveCamera);
    c.overrides = scene.components(W.ActiveCameraOverride);
    c.hands.start(api) catch |err| std.log.err("the camera can't be flown: {t}", .{err});
    c.ticks = api.phases().before(W.Update, .init(c, tick));
}

/// On the host's plugin's task, once every plugin's gone.
pub fn stop(c: *CameraControls) void {
    c.ticks.drop();
    c.ticks = .none;
    c.letGo();
    c.hands.stop();
}

pub fn deinit(c: *CameraControls) void {
    std.debug.assert(c.all.items.len == 0);
    c.all.deinit(c.a);
}

fn add(c: *CameraControls, things: *Things, title: []const u8) error{ OutOfMemory, Closing }!*Control {
    const x = try c.a.create(Control);
    errdefer c.a.destroy(x);
    const copy = try c.a.dupe(u8, if (title.len > 0) title else things.id);
    errdefer c.a.free(copy);
    // Its holder's reference, and the list's
    x.* = .{ .thing = .{ .things = things, .end = Control.end, .destroy = Control.destroy, .refs = .init(2) }, .of = c, .title = copy };
    c.lock.lock();
    defer c.lock.unlock();
    try c.all.ensureUnusedCapacity(c.a, 1);
    try things.add(&x.thing);
    c.all.appendAssumeCapacity(x);
    return x;
}

fn activeNow(c: *const CameraControls) ?W.EntityId {
    const v = c.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return c.activeIn(v);
}

fn activeIn(c: *const CameraControls, v: W.SceneView) ?W.EntityId {
    if (c.overrides.read(v, W.game_entity)) |x| if (v.exists(x.camera)) return x.camera;
    return (c.active_cameras.read(v, W.game_entity) orelse return null).camera;
}

// On the game's thread

pub fn tick(c: *CameraControls) void {
    const newest_, const chosen, const is_changed = newest: {
        c.lock.lock();
        defer c.lock.unlock();
        const x = c.all.getLastOrNull() orelse break :newest .{ null, null, false };
        x.thing.ref();
        break :newest .{ x, x.chosen, x.is_moved };
    };
    const top = newest_ orelse return c.letGo();
    defer top.thing.unref();
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const camera = (if (chosen) |x| (if (v.exists(x)) x else null) else c.activeIn(v)) orelse return c.lose();

    const last = .{ c.place, c.lens };
    const is_moved = is_changed or c.top != top or c.camera != camera;
    if (is_moved and !c.board(v, top, camera)) return c.lose();
    // After the new ones are set, so the camera's never the game's between them
    defer if (is_moved) inline for (last) |x| x.drop();

    const now = c.api.time().real();
    const seconds = std.math.clamp(now - c.stepped, 0, 0.1);
    c.stepped = now;
    const view = c.moved(top, seconds) orelse return;
    const there = v.fromWraith(camera, .{ .position = view.position, .rotation = .fromAngles(view.angles) });
    const place: W.Transform = .{ .position = there.position, .rotation = there.rotation.normalize(), .scale = c.scale };
    c.place.set(place);
    var lens = std.mem.zeroes(W.Camera);
    if (c.lens.table != null) if (c.cameras.raw(camera)) |raw| {
        lens = raw;
        lens.fov = view.fov.get() orelse raw.fov;
        c.lens.set(lens);
    };
    c.lock.lock();
    defer c.lock.unlock();
    top.shown = .{ .place = place, .lens = lens };
}

/// Drives `camera` for `top`, from where it's drawn if that's just got it. False if that isn't known yet.
fn board(c: *CameraControls, v: W.SceneView, top: *Control, camera: W.EntityId) bool {
    const at = c.places.raw(camera) orelse return false;
    const lens = c.cameras.raw(camera);
    const fov: ?f64 = if (lens) |x| (if (x.fov > 0) x.fov else null) else null;
    const place = c.places.drive(camera, top.title);
    if (place.table == null) return false;
    c.place = place;
    c.lens = if (fov != null) c.cameras.drive(camera, top.title) else .none;
    c.scale = at.scale;
    c.camera = camera;
    const ours = v.toWraith(camera, at);
    const is_new = c.top != top;
    {
        c.lock.lock();
        defer c.lock.unlock();
        const starts = is_new or top.is_moved;
        top.is_moved = false;
        for (c.all.items) |x| if (x != top) {
            x.moving = null;
        };
        top.moving = camera;
        if (starts) {
            top.at = Flight.Pose.of(ours.position, ours.rotation, fov).view();
            if (top.flight) |f| f.now = null;
        } else if (top.at) |*x| x.fov = .from(if (fov) |its| x.fov.get() orelse its else null);
    }
    if (!is_new) return true;
    top.thing.ref();
    if (c.top) |x| x.thing.unref();
    c.top = top;
    c.stepped = c.api.time().real();
    return true;
}

/// Where `top` has it this frame.
fn moved(c: *CameraControls, top: *Control, seconds: f64) ?W.CameraView {
    const f, const steering, const wanted, const notches, var flight = held: {
        c.lock.lock();
        defer c.lock.unlock();
        if (top.put) |to| {
            top.at = to;
            if (top.flight) |f| f.now = null;
        }
        top.put = null;
        const at = top.at orelse return null;
        const f = top.flight orelse {
            break :held .{ null, null, null, 0, undefined };
        };
        f.thing.ref();
        if (f.steering) |x| _ = x.refs.fetchAdd(1, .monotonic);
        defer f.wanted = null;
        defer f.notches = 0;
        break :held .{ f, f.steering, f.wanted, f.notches, f.now orelse Flight.at(.from(at)) };
    };
    const flown: *Flown = f orelse {
        c.hands.take(null);
        c.lock.lock();
        defer c.lock.unlock();
        return top.at;
    };
    defer flown.thing.unref();
    defer if (steering) |x| x.unref();
    c.hands.take(flown.from);
    var input = c.hands.next(seconds, steering != null);
    input.closer += notches;
    if (wanted) |to| flight.goTo(.from(to));
    if (steering) |x| {
        if (x.ask(input)) |to| flight = .at(.from(to));
    } else flight.step(input);
    c.lock.lock();
    defer c.lock.unlock();
    flown.now = flight;
    top.at = flight.now.view();
    return top.at;
}

/// There's no camera to move right now. Whoever has it goes on from where it was once there is.
fn lose(c: *CameraControls) void {
    c.hands.take(null);
    inline for (.{ &c.place, &c.lens }) |x| {
        x.drop();
        x.* = .none;
    }
    c.camera = null;
    const top = c.top orelse return;
    c.lock.lock();
    defer c.lock.unlock();
    top.moving = null;
}

/// The game has its camera back.
fn letGo(c: *CameraControls) void {
    c.lose();
    const top = c.top orelse return;
    c.top = null;
    top.thing.unref();
}
