//! Has the camera the game's drawn from be where its `CameraOverride` says, as the game places it.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Relink = @import("granblue_relink").GranblueRelink;
const math = @import("wraith_math").Wraith.Math;
const Places = @import("Places.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;

const Steering = @This();

places: *const Places = undefined,
overrides: W.Components(W.CameraOverride) = .none,
applied: Skry.Owned = .none,
hook: W.Hook = .none,

/// The camera whose field of view we changed. Only used by the hook's caller.
zoomed: ?Zoomed = null,

const Zoomed = struct {
    camera: *Relink.RenderCamera,
    was: f32,
    now: f32,

    /// The game's again, unless it's given it another since.
    fn putBack(x: Zoomed) void {
        if (x.camera.fov == x.now) zoom(x.camera, x.was);
    }
};

/// There before the detour's first call.
var steering: *Steering = undefined;
var original: usize = 0;

/// Without what places it, nothing applies it. Why is in the log.
pub fn start(s: *Steering, given: W.Api, places: *const Places) void {
    if (places.camera == null) return;
    const function = Relink.lookAt_find() orelse return;
    s.places = places;
    s.overrides = given.scene().components(W.CameraOverride);
    steering = s;
    s.hook = given.hooks().add(@intFromPtr(function), @intFromPtr(&placed), .{ .original = &original, .direct = true }).get() catch |err| {
        given.log().write(.err, .from("can't hook the game's camera, so it can't be moved"));
        given.log().write(.err, .from(rt.explanation(given.runtime(), err)));
        return;
    };
    // Read as the camera is placed, so this only has to ask for it
    s.applied = s.overrides.apply(.from(changed));
}

/// Once nothing calls it, so its field of view can go back.
pub fn stop(s: *Steering) void {
    if (s.applied.table != null) s.applied.drop();
    if (s.hook.table != null) s.hook.drop();
    if (s.zoomed) |x| if (s.places.hasCamera(x.camera)) x.putBack();
    s.* = .{};
}

fn changed(_: W.EntityId, _: skry.Opt(W.CameraOverride)) W.SceneError.Error!void {}

/// Leaves the game's own vectors alone, so it continues from where it would have been.
fn placed(link: *Relink.CameraLink, eye: ?*const Vec4, target: ?*const Vec4, up: ?*const Vec4, roll: f32, cull: bool, keep: bool) callconv(.c) void {
    const call: Relink.lookAt_fn = @ptrFromInt(original);
    const s = steering;
    if (link.camera) |camera| if (camera == s.places.cameraNow()) if (eye) |e| if (target) |t| if (up) |u| {
        const to = s.overrides.raw(s.places.camera.?).get();
        s.setFov(camera, if (to) |x| x.fov.get() else null);
        if (to) |x| {
            const view = seen(.{ .eye = e.*, .target = t.*, .up = u.*, .roll = roll }, x);
            return call(link, &view.eye, &view.target, &view.up, view.roll, cull, keep);
        }
    };
    call(link, eye, target, up, roll, cull, keep);
}

fn setFov(s: *Steering, camera: *Relink.RenderCamera, to: ?f32) void {
    if (s.zoomed) |x| if (x.camera != camera or to == null) {
        if (s.places.hasCamera(x.camera)) x.putBack();
        s.zoomed = null;
    };
    const fov = to orelse return;
    const was = if (s.zoomed) |x| (if (camera.fov == x.now) x.was else camera.fov) else camera.fov;
    if (camera.fov != fov) zoom(camera, fov);
    s.zoomed = .{ .camera = camera, .was = was, .now = fov };
}

fn zoom(camera: *Relink.RenderCamera, fov: f32) void {
    camera.fov = fov;
    camera.projectionDirty = true;
}

/// What the game places it with, each aligned to 16 bytes.
const View = struct {
    eye: Vec4 align(16),
    target: Vec4 align(16),
    up: Vec4 align(16),

    /// Tipped by this too, in radians.
    roll: f32,
};

/// `view` with what `to` has in its place. A camera with no turn looks down -Z, with +Y up.
fn seen(view: View, to: W.CameraOverride) View {
    var out = view;
    const eye = to.position.get() orelse view.eye.xyz();
    const ahead = view.target.xyz().sub(view.eye.xyz());
    var away = ahead;
    if (to.rotation.get()) |turn| {
        // At the game's distance, as it may depend on that
        away = turn.rotate(.init(0, 0, -1)).scale(@max(ahead.length(), 0.01));
        out.up = turn.rotate(.init(0, 1, 0)).withW(view.up.w);
        out.roll = 0;
    }
    out.eye = eye.withW(view.eye.w);
    out.target = eye.add(away).withW(view.target.w);
    return out;
}

test "what it's told is in place of what the game has, and the rest is as it was" {
    const view: View = .{ .eye = .init(1, 2, 3, 1), .target = .init(1, 2, -1, 1), .up = .init(0, 1, 0, 0), .roll = 0.5 };
    const moved = seen(view, .{ .position = .from(Vec3.init(10, 0, 0)) });
    try std.testing.expect(moved.eye.approxEql(.init(10, 0, 0, 1), 1e-6) and moved.target.approxEql(.init(10, 0, -4, 1), 1e-6));
    try std.testing.expectEqual(0.5, moved.roll);
    const turned = seen(view, .{ .rotation = .from(math.Quat.fromAxisAngle(.init(0, 1, 0), std.math.pi)) });
    try std.testing.expect(turned.eye.approxEql(view.eye, 1e-6) and turned.target.approxEql(.init(1, 2, 7, 1), 1e-5));
    try std.testing.expectEqual(0, turned.roll);
}
