//! Who moves which camera. The newest control to take one drives its place and lens before each update, and the last one flown has the player's input.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Things = @import("../Things.zig");
const CameraPictures = @import("CameraPictures.zig");
const Cameras = @import("Cameras.zig");
const Flight = @import("Flight.zig");
const FlyingInput = @import("FlyingInput.zig");
const Orbit = @import("Orbit.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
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

/// For the live pictures that show what these move.
pictures: ?*CameraPictures = null,

/// Those Wraith made, while the host's plugin runs.
added: ?*Cameras = null,

/// For what follows, taken before `lock`.
grip: os.sync.Mutex = .{},

/// The mouse, while a picture's flown with it.
held: W.HeldMouse = .none,

held_by: ?*Control = null,

/// For the controls. Never held while a plugin's code runs.
lock: os.sync.Mutex = .{},

/// The last to take its camera is last.
all: std.ArrayList(*Control) = .empty,

/// Counts flights, so the last one started has the input.
turns: u64 = 0,

/// Who has the player's input. Only to compare.
pilot: ?*const Control = null,

// The game's thread's

/// This tick's, with references.
now: std.ArrayList(*Control) = .empty,

stepped: f64 = 0,

const Rests = @typeInfo(@TypeOf(W.CameraControl.rests)).@"fn".param_types[1].?;

/// Who hears that a camera's at rest.
const Resting = struct {
    a: Allocator,
    refs: os.atomic.Value(u32) = .init(1),
    by: Things.Callback(Rests),

    fn unref(s: *Resting) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) s.a.destroy(s);
    }

    /// Waits out a call to it.
    fn end(s: *Resting) void {
        s.by.end();
        s.unref();
    }
};

const Drives = struct {
    place: W.Drive(W.Transform) = .none,
    lens: W.Drive(W.Camera) = .none,

    fn drop(d: *Drives) void {
        d.place.drop();
        d.lens.drop();
        d.* = .{};
    }
};

/// What it did with a camera it was told to leave.
const Left = struct { from: ?W.CameraView, to: W.CameraView, has_cut: bool };

/// A `Wraith.CameraControl`.
pub const Control = struct {
    thing: Things.Thing,
    of: *CameraControls,
    title: []const u8,

    // Under the lock

    /// It was dropped, and the next tick takes it out.
    is_over: bool = false,

    /// Null for whichever is active.
    chosen: ?W.EntityId = null,

    left: ?Left = null,

    /// It's moved the camera since it last let go.
    has: bool = false,

    is_active: bool = false,

    /// With the game's input.
    flies: bool = false,

    /// By the mouse on a picture.
    is_held: bool = false,

    /// By the wheel over a picture, until then.
    scrolls_till: ?f64 = null,

    /// Which flight it was, counted by `turns`.
    turn: u64 = 0,

    notches: f64 = 0,

    /// Where it's to be put.
    put: ?W.CameraView = null,

    /// Where it's to go, before it's had a camera.
    wanted: ?W.CameraView = null,

    /// It's on its way until then.
    till: f64 = 0,

    /// Null until it's had a camera.
    flight: ?Flight = null,

    /// It's to turn to this, from where it is.
    faces: ?math.Vec3d = null,

    /// It's to orbit this.
    around: ?W.CameraOrbit = null,

    /// How far away it last orbited.
    far: ?f64 = null,

    /// Null until it's begun.
    circle: ?Orbit = null,

    /// Where the camera was as it was taken.
    began: ?W.CameraView = null,

    /// The game went to another camera since.
    has_cut: bool = false,

    /// With a reference.
    resting: ?*Resting = null,

    // The game's thread's

    camera_: ?W.EntityId = null,
    drives: Drives = .{},

    /// The ones before, dropped once the new ones are set.
    before: Drives = .{},

    /// The camera's, which moving it leaves alone.
    scale: math.Vec3d = .one,

    drawn: ?W.DrawnCamera = null,

    /// The last one it had.
    last: ?W.EntityId = null,

    /// The one to move this tick.
    wants: ?W.EntityId = null,

    /// A newer one has its camera.
    is_beaten: bool = false,

    /// It was over as this tick began.
    goes: bool = false,

    // `Wraith.CameraControl`

    pub fn isActive(x: *Control) bool {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.is_active;
    }

    pub fn camera(x: *Control) ?W.EntityId {
        const chosen = chosen: {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            break :chosen x.chosen orelse return null;
        };
        const v = x.of.api.scene().view();
        if (v.table == null) return null;
        defer v.drop();
        return if (v.exists(chosen)) chosen else null;
    }

    pub fn choose(x: *Control, to: ?W.EntityId) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (x.chosen == to) return;
        x.chosen = to;
        if (x.left == null) if (x.flight) |f| if (x.has) {
            x.left = .{ .from = x.began, .to = f.now.view(), .has_cut = x.has_cut };
        };
        x.startOver();
        x.has = x.flownNow() != null;
    }

    pub fn view(x: *Control) ?W.CameraView {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.put orelse (x.flight orelse return null).now.view();
    }

    pub fn target(x: *Control) ?W.CameraView {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (x.put orelse x.wanted) |to| return to;
        if (x.circle) |o| return o.target();
        return (x.flight orelse return null).to.view();
    }

    pub fn set(x: *Control, to: W.CameraView) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.put = to;
        x.wanted = null;
        x.faces = null;
        x.takes();
    }

    pub fn goTo(x: *Control, to: W.CameraView) void {
        const till = x.of.settledBy();
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.till = till;
        x.faces = null;
        if (x.flight == null or x.put != null or (x.around != null and x.circle == null)) x.wanted = to else x.head(to);
        x.takes();
    }

    pub fn orbit(x: *Control, around: ?W.CameraOrbit) void {
        const till = x.of.settledBy();
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.faces = null;
        const to = around orelse {
            x.circle = null;
            x.around = null;
            x.far = null;
            return;
        };
        x.around = to;
        if (x.circle) |*o| {
            o.lookAt(to.at);
            if (to.distance.get()) |far| o.to_distance = Orbit.allowed(far);
        }
        x.till = till;
        x.takes();
    }

    pub fn face(x: *Control, at: math.Vec3d) void {
        const till = x.of.settledBy();
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.circle = null;
        x.around = null;
        x.far = null;
        x.faces = at;
        x.till = till;
        x.takes();
    }

    pub fn orbiting(x: *Control) ?W.CameraOrbit {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.orbitNow();
    }

    pub fn fly(x: *Control, on: bool) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (on and x.flies) return;
        x.flies = on;
        if (on) x.startFlight() else x.stay();
    }

    pub fn flying(x: *Control) ?W.FlyFrom {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return if (x.flies) .game else x.flownNow();
    }

    pub fn letGo(x: *Control) void {
        x.of.release(x);
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.startOver();
        x.flies = false;
        x.has = false;
    }

    pub fn rests(x: *Control, by: Rests) void {
        const c = x.of;
        const made: ?*Resting = if (by.table == null) null else c.a.create(Resting) catch {
            by.drop();
            return x.thing.things.say("out of memory to hear of the camera", .{});
        };
        if (made) |r| r.* = .{ .a = c.a, .by = .init(x.thing.things, by) };
        const before = swapped: {
            c.lock.lock();
            defer c.lock.unlock();
            // Nothing's there to end it
            if (x.is_over) break :swapped made;
            const before = x.resting;
            x.resting = made;
            break :swapped before;
        };
        if (before) |r| r.end();
    }

    pub fn drop(x: *Control) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Control);
        x.of.release(x);
        const resting = taken: {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            x.is_over = true;
            x.has = false;
            const resting = x.resting;
            x.resting = null;
            break :taken resting;
        };
        if (resting) |r| r.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Control);
        const a = x.of.a;
        a.free(x.title);
        a.destroy(x);
    }

    // Under the lock

    /// All it knows of is that much further.
    fn shift(x: *Control, by: math.Vec3d) void {
        for ([_]*?W.CameraView{ &x.put, &x.wanted, &x.began }) |v| shiftView(v, by);
        if (x.flight) |*f| for ([_]*Flight.Pose{ &f.to, &f.now }) |p| {
            p.position = p.position.add(by);
        };
        if (x.around) |*a| a.at = a.at.add(by);
        if (x.faces) |*at| at.* = at.add(by);
        if (x.circle) |*o| o.centre = o.centre.add(by);
        if (x.left) |*l| {
            shiftView(&l.from, by);
            l.to.position = l.to.position.add(by);
        }
    }

    /// Has the camera, over those that had it before.
    fn takes(x: *Control) void {
        if (x.has or x.is_over) return;
        x.has = true;
        x.of.toTop(x);
    }

    fn startFlight(x: *Control) void {
        if (x.is_over) return;
        x.of.turns += 1;
        x.turn = x.of.turns;
        x.has = true;
        x.of.toTop(x);
    }

    fn flownNow(x: *const Control) ?W.FlyFrom {
        if (x.is_held or x.scrolls_till != null) return .picture;
        return if (x.flies) .game else null;
    }

    fn orbitNow(x: *const Control) ?W.CameraOrbit {
        if (x.circle) |o| return .{ .at = o.point(), .distance = .from(o.to_distance) };
        const a = x.around orelse return null;
        return .{ .at = a.at, .distance = .from(a.distance.get() orelse x.far) };
    }

    /// Goes there from where it is.
    fn head(x: *Control, to: W.CameraView) void {
        if (x.circle) |*o| {
            o.turnTo(to.angles);
            if (to.fov.get()) |fov| o.setFov(fov);
        } else x.flight.?.goTo(.from(to));
    }

    /// Stays where it is, unless it's still flown.
    fn stay(x: *Control) void {
        if (x.flownNow() != null) return;
        x.till = 0;
        x.wanted = null;
        x.faces = null;
        x.leaveOrbit();
        if (x.flight) |*f| f.* = .at(f.now);
    }

    /// It'd begin again, from wherever the camera is then.
    fn leaveOrbit(x: *Control) void {
        const now = x.orbitNow() orelse return;
        if (x.circle == null) return;
        x.around = .{ .at = now.at };
        x.far = now.distance.get();
        x.circle = null;
    }

    /// From where its camera is, whichever that is.
    fn startOver(x: *Control) void {
        x.leaveOrbit();
        x.flight = null;
        x.put = null;
        x.wanted = null;
        x.faces = null;
        x.began = null;
        x.has_cut = false;
        x.till = 0;
        x.notches = 0;
    }

    /// Where it has the camera this frame.
    fn step(x: *Control, input: Flight.Input, now: f64) W.CameraView {
        const f = &x.flight.?;
        if (x.put) |to| {
            x.leaveOrbit();
            f.* = .at(.from(to));
            x.put = null;
        }
        const moves = x.flownNow() != null or now < x.till;
        if (moves) if (x.around) |a| if (x.circle == null) {
            x.circle = .start(f.now.view(), a.at);
            if (a.distance.get()) |far| x.circle.?.to_distance = Orbit.allowed(far);
        };
        if (x.wanted) |to| x.head(to);
        x.wanted = null;
        if (x.faces) |at| {
            var to = f.to.view();
            to.angles = Orbit.facing(to, at) orelse to.angles;
            f.goTo(.from(to));
            x.faces = null;
        }
        if (!moves) return f.now.view();
        if (x.circle) |*o| f.* = .at(.from(o.step(input))) else f.step(input);
        return f.now.view();
    }

    /// Whether whoever hears of it is to be told it's at rest.
    fn isAtRest(x: *const Control, now: f64) bool {
        return x.resting != null and x.has and x.put == null and x.flownNow() == null and now >= x.till;
    }

    /// Whether the game went to another camera as it was only on its way.
    fn isCut(x: *const Control, v: W.SceneView, active: ?W.EntityId) bool {
        if (x.resting == null or !x.has or x.flownNow() != null) return false;
        const to = x.cameraIn(v, active) orelse return false;
        return x.camera_ != null and x.camera_ != to;
    }

    /// The one it's to move. Null for one that isn't there.
    fn cameraIn(x: *const Control, v: W.SceneView, active: ?W.EntityId) ?W.EntityId {
        const chosen = x.chosen orelse return active;
        return if (v.exists(chosen)) chosen else null;
    }

    // On the game's thread

    /// Drives `camera`, from where it's drawn if it's just got it. False if that isn't known yet.
    fn board(x: *Control, v: W.SceneView, camera_now: W.EntityId) bool {
        const c = x.of;
        const at = c.places.raw(camera_now) orelse return false;
        const lens = c.cameras.raw(camera_now);
        const fov: ?f64 = if (lens) |l| (if (l.fov > 0) l.fov else null) else null;
        if (x.camera_ != camera_now) {
            const place = c.places.drive(camera_now, x.title);
            if (place.table == null) return false;
            x.before = x.drives;
            x.drives = .{ .place = place, .lens = if (fov != null) c.cameras.drive(camera_now, x.title) else .none };
            x.scale = at.scale;
            x.camera_ = camera_now;
        }
        const ours = v.toWraith(camera_now, at);
        c.lock.lock();
        defer c.lock.unlock();
        x.is_active = true;
        if (x.flight) |*f| {
            if (x.last != camera_now) {
                x.has_cut = true;
                x.leaveOrbit();
                inline for (.{ &f.to, &f.now }) |p| p.fov = if (fov) |its| p.fov orelse its else null;
            }
        } else {
            x.flight = .at(.of(ours.position, ours.rotation, fov));
            x.began = x.flight.?.now.view();
        }
        x.last = camera_now;
        return true;
    }

    /// Without a camera. It goes on from where it was once there's one, unless it's to start over.
    fn lose(x: *Control) void {
        x.drives.drop();
        x.camera_ = null;
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.is_active = false;
        if (!x.has) return x.startOver();
        if (!x.is_beaten) return;
        // From where the newer one leaves it
        x.leaveOrbit();
        x.flight = null;
        x.began = null;
        x.has_cut = false;
    }

    /// Puts its camera there for this frame.
    fn drive(x: *Control, v: W.SceneView, camera_now: W.EntityId, to: W.CameraView) void {
        const there = v.fromWraith(camera_now, .{ .position = to.position, .rotation = .fromAngles(to.angles) });
        const place: W.Transform = .{ .position = there.position, .rotation = there.rotation.normalize(), .scale = x.scale };
        x.drives.place.set(place);
        var lens = std.mem.zeroes(W.Camera);
        if (x.drives.lens.table != null) if (x.of.cameras.raw(camera_now)) |raw| {
            lens = raw;
            lens.fov = to.fov.get() orelse raw.fov;
            x.drives.lens.set(lens);
        };
        x.drawn = .{ .place = place, .lens = lens };
    }

    /// Says it's at rest where it's drawn, then lets go of it. Not of one that never moved.
    fn rest(x: *Control, did: Left) void {
        const from = did.from orelse return;
        const camera_now = x.camera_ orelse return;
        const drawn = x.drawn orelse return;
        if (!did.has_cut and isSame(from, did.to)) return;
        const r = r: {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            const r = x.resting orelse return;
            _ = r.refs.fetchAdd(1, .monotonic);
            break :r r;
        };
        defer r.unref();
        r.by.call(.{W.CameraRest{ .camera = camera_now, .drawn = drawn, .from = from }});
    }
};

fn shiftView(v: *?W.CameraView, by: math.Vec3d) void {
    if (v.*) |*x| x.position = x.position.add(by);
}

fn isSame(one: W.CameraView, other: W.CameraView) bool {
    const by = 1e-9;
    if (!one.position.approxEql(other.position, by) or !one.angles.approxEql(other.angles, by)) return false;
    return @abs((one.fov.get() orelse 0) - (other.fov.get() orelse 0)) < by;
}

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

    pub fn moved(p: *Api, by: math.Vec3d) void {
        const s = p.scene().scene;
        if (p.of().added) |x| x.moved(by);
        s.moveCameras(by) catch |err| p.scene().say("can't take the cameras along: {t}", .{err});
        p.of().moved(by);
    }
};

/// On the host's plugin's task.
pub fn start(c: *CameraControls, api: W.Api, pictures: *CameraPictures) void {
    c.api = api;
    c.pictures = pictures;
    pictures.controls = c;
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
    if (c.pictures) |p| p.controls = null;
    c.pictures = null;
    for (c.all.items) |x| {
        x.drives.drop();
        x.thing.unref();
    }
    c.all.clearRetainingCapacity();
    c.hands.stop();
}

pub fn deinit(c: *CameraControls) void {
    std.debug.assert(c.all.items.len == 0);
    c.all.deinit(c.a);
    c.now.deinit(c.a);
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

/// The one a plugin has as `of`, with a reference.
pub fn find(c: *CameraControls, of: W.CameraControl) ?*Control {
    c.lock.lock();
    defer c.lock.unlock();
    for (c.all.items) |x| if (@as(?*anyopaque, x) == of.self and !x.is_over) {
        x.thing.ref();
        return x;
    };
    return null;
}

/// Whether any has a camera `things` added.
pub fn haveAnyOf(c: *CameraControls, s: *Scene, things: *const Things) bool {
    if (c.ticks.table == null) return false;
    const active = c.activeNow();
    var i: usize = 0;
    while (c.nth(i)) |x| : (i += 1) {
        defer x.thing.unref();
        const camera = has: {
            c.lock.lock();
            defer c.lock.unlock();
            break :has if (x.has) x.chosen orelse active orelse continue else continue;
        };
        s.lock.lock();
        defer s.lock.unlock();
        if (s.isBy(camera, things)) return true;
    }
    return false;
}

/// The game has every camera back.
pub fn letGoOfAll(c: *CameraControls) void {
    var i: usize = 0;
    while (c.nth(i)) |x| : (i += 1) {
        defer x.thing.unref();
        x.orbit(null);
        x.letGo();
    }
}

/// With a reference, or null past the last.
fn nth(c: *CameraControls, i: usize) ?*Control {
    c.lock.lock();
    defer c.lock.unlock();
    if (i >= c.all.items.len) return null;
    c.all.items[i].thing.ref();
    return c.all.items[i];
}

/// `by` is in the game's axes.
fn moved(c: *CameraControls, by: math.Vec3d) void {
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const from = v.toWraith(W.game_entity, .{ .position = .zero, .rotation = .identity }).position;
    const to = v.toWraith(W.game_entity, .{ .position = by, .rotation = .identity }).position;
    c.lock.lock();
    defer c.lock.unlock();
    for (c.all.items) |x| x.shift(to.sub(from));
}

/// Under the lock.
fn toTop(c: *CameraControls, x: *Control) void {
    const at = std.mem.findScalar(*Control, c.all.items, x) orelse return;
    _ = c.all.orderedRemove(at);
    c.all.appendAssumeCapacity(x);
}

/// When one that's told to go somewhere now is there.
fn settledBy(c: *CameraControls) f64 {
    return c.api.time().real() + 3 * c.hands.smoothing() + 0.1;
}

pub fn activeNow(c: *const CameraControls) ?W.EntityId {
    const v = c.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return c.activeIn(v);
}

fn activeIn(c: *const CameraControls, v: W.SceneView) ?W.EntityId {
    if (c.overrides.read(v, W.game_entity)) |x| if (v.exists(x.camera)) return x.camera;
    return (c.active_cameras.read(v, W.game_entity) orelse return null).camera;
}

// From a live picture

/// Flies `x` with the mouse on a picture of its camera.
pub fn aim(c: *CameraControls, x: *Control, mouse: Ui.Area) void {
    const windows = c.api.windows();
    if (mouse.right or (mouse.over and mouse.wheel != 0)) if (!c.places.canSet(x.camera() orelse c.activeNow() orelse return)) return;
    c.grip.lock();
    defer c.grip.unlock();
    if (c.held_by == x) {
        if (!windows.mouse().buttons.right) return c.releaseLocked();
        const by = c.held.moved();
        return if (c.isPilot(x)) c.hands.moveMouse(@floatFromInt(by.x), @floatFromInt(by.y), -mouse.wheel);
    }
    if (mouse.right and c.held_by == null) {
        c.held = windows.holdMouse();
        if (c.held.table == null) return;
        c.held_by = x;
        c.lock.lock();
        defer c.lock.unlock();
        x.is_held = true;
        x.scrolls_till = null;
        return x.startFlight();
    }
    if (!mouse.over or mouse.wheel == 0) return;
    const till = c.api.time().real() + c.hands.smoothing() + 0.1;
    c.lock.lock();
    defer c.lock.unlock();
    x.notches -= mouse.wheel;
    if (x.scrolls_till == null) x.startFlight();
    x.scrolls_till = till;
}

fn isPilot(c: *CameraControls, x: *const Control) bool {
    c.lock.lock();
    defer c.lock.unlock();
    return c.pilot == x;
}

/// The mouse is free again, if `x` has it.
fn release(c: *CameraControls, x: *const Control) void {
    c.grip.lock();
    defer c.grip.unlock();
    if (c.held_by == x) c.releaseLocked();
}

/// Under `grip`.
fn releaseLocked(c: *CameraControls) void {
    const x = c.held_by orelse return;
    c.held.drop();
    c.held = .none;
    c.held_by = null;
    c.lock.lock();
    defer c.lock.unlock();
    x.is_held = false;
    x.stay();
}

/// The picture may not be drawn any more to see the button go up.
fn keepGrip(c: *CameraControls) void {
    c.grip.lock();
    defer c.grip.unlock();
    if (c.held_by != null and !c.api.windows().mouse().buttons.right) c.releaseLocked();
}

// On the game's thread

pub fn tick(c: *CameraControls) void {
    c.keepGrip();
    const now = c.api.time().real();
    const seconds = std.math.clamp(now - c.stepped, 0, 0.1);
    c.stepped = now;
    if (!c.gather(now)) return c.hands.take(null);
    defer {
        for (c.now.items) |x| x.thing.unref();
        c.now.clearRetainingCapacity();
    }
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const active = c.activeIn(v);
    for (c.now.items) |x| c.tellRest(x, v, active, now);
    for (c.now.items) |x| {
        c.lock.lock();
        defer c.lock.unlock();
        x.wants = if (x.has) x.cameraIn(v, active) else null;
    }
    // The newest first, and each loses its camera only once the next one's drive is set
    var i = c.now.items.len;
    while (i > 0) {
        i -= 1;
        const x = c.now.items[i];
        const camera = x.wants orelse continue;
        x.is_beaten = for (c.now.items[i + 1 ..]) |newer| {
            if (newer.wants == camera) break true;
        } else false;
        const starts = starts: {
            c.lock.lock();
            defer c.lock.unlock();
            break :starts x.flight == null;
        };
        if (x.is_beaten or ((x.camera_ != camera or starts) and !x.board(v, camera))) x.wants = null;
    }
    c.move(v, seconds, now);
    for (c.now.items) |x| {
        x.before.drop();
        if (x.wants == null) x.lose();
    }
    c.takeOut();
}

/// All there are. False with none.
fn gather(c: *CameraControls, now: f64) bool {
    c.lock.lock();
    defer c.lock.unlock();
    c.now.ensureTotalCapacity(c.a, c.all.items.len) catch return false;
    for (c.all.items) |x| {
        if (x.scrolls_till) |till| if (now >= till) {
            x.scrolls_till = null;
            x.stay();
        };
        x.goes = x.is_over;
        x.thing.ref();
        c.now.appendAssumeCapacity(x);
    }
    return c.now.items.len > 0;
}

/// Those that are over, once their cameras are let go.
fn takeOut(c: *CameraControls) void {
    c.lock.lock();
    defer c.lock.unlock();
    var n: usize = 0;
    for (c.all.items) |x| {
        if (x.goes) {
            // `now` has a reference too
            x.thing.unref();
            continue;
        }
        c.all.items[n] = x;
        n += 1;
    }
    c.all.items.len = n;
}

/// Tells whoever asked that `x` left its camera or is at rest, with the camera still there, and lets go of it.
fn tellRest(c: *CameraControls, x: *Control, v: W.SceneView, active: ?W.EntityId, now: f64) void {
    const did = did: {
        c.lock.lock();
        defer c.lock.unlock();
        if (x.chosen) |chosen| if (x.last == chosen and !v.exists(chosen)) {
            x.chosen = null;
            x.left = null;
            x.startOver();
            x.has = x.flownNow() != null;
            return;
        };
        if (x.left) |left| {
            x.left = null;
            break :did left;
        }
        if (!x.isAtRest(now) and !x.isCut(v, active)) return;
        const f = x.flight orelse {
            x.has = false;
            return;
        };
        break :did Left{ .from = x.began, .to = f.now.view(), .has_cut = x.has_cut };
    };
    x.rest(did);
    c.lock.lock();
    defer c.lock.unlock();
    if (!x.isAtRest(now) and !x.isCut(v, active)) return;
    x.startOver();
    x.has = false;
}

/// Moves each that has its camera.
fn move(c: *CameraControls, v: W.SceneView, seconds: f64, now: f64) void {
    const pilot, const from, const orbits = found: {
        c.lock.lock();
        defer c.lock.unlock();
        var best: ?*Control = null;
        for (c.now.items) |x| if (x.wants != null) if (x.flownNow()) |from| {
            const other = best orelse {
                best = x;
                continue;
            };
            const its = other.flownNow().?;
            if (if (from == its) x.turn > other.turn else from == .picture) best = x;
        };
        c.pilot = best;
        const x = best orelse break :found .{ null, null, false };
        break :found .{ x, x.flownNow(), x.around != null };
    };
    c.hands.take(from);
    const idle: Flight.Input = .{ .seconds = seconds, .smoothing = c.hands.smoothing() };
    const flown = if (pilot != null) c.hands.next(seconds, orbits) else idle;
    for (c.now.items) |x| {
        const camera = x.wants orelse continue;
        const view = view: {
            c.lock.lock();
            defer c.lock.unlock();
            var input = if (x == pilot) flown else idle;
            input.closer += x.notches;
            if (x != pilot) input.speed = flown.speed;
            x.notches = 0;
            break :view x.step(input, now);
        };
        x.drive(v, camera, view);
    }
}
