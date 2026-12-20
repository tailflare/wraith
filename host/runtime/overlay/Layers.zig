//! What plugins draw over the game and in its world.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
pub const Gizmo = @import("Gizmo.zig");
pub const WorldDrawing = @import("WorldDrawing.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = math.Vec2f;
const Vec3f = math.Vec3f;
const Vec3d = math.Vec3d;
const Vec4f = math.Vec4f;

const Layers = @This();

pub const Draw = @typeInfo(@TypeOf(W.Overlay.add)).@"fn".param_types[2].?;

/// Where something's drawn in the world: over the game, or a live picture of it.
pub const Place = struct {
    /// The live picture's address, or 0 for the game.
    id: usize = 0,
    size: Vec2f,
    seen: gpu.Live.Seen,
};

a: std.mem.Allocator,

/// Returns the game's camera, if there's a scene. Called without this lock held.
camera: ?struct { context: *anyopaque, now: *const fn (*anyopaque) ?W.Camera } = null,

lock: os.sync.Mutex = .{},

/// In the order they were added.
drawers: std.ArrayList(*Drawer) = .empty,

/// In the order added, except a gizmo, which moves to the end when shown again.
worlds: std.ArrayList(*WorldDrawing) = .empty,
last: u32 = 0,

/// Once no plugin's left.
pub fn deinit(o: *Layers) void {
    o.drawers.deinit(o.a);
    o.worlds.deinit(o.a);
}

/// Nothing is drawn over the game.
pub fn isEmpty(o: *Layers) bool {
    o.lock.lock();
    defer o.lock.unlock();
    for (o.worlds.items) |x| if (x.shown and x.on_game) return false;
    return o.drawers.items.len == 0;
}

/// The game's current view.
pub fn seen(o: *Layers) ?gpu.Live.Seen {
    const c = o.camera orelse return null;
    const now = c.now(c.context) orelse return null;
    return .{ .view = now.view, .projection = now.projection.mul(now.screen) };
}

/// The drawings in `layer`, for `draw`, in `a`.
pub fn in(o: *Layers, a: std.mem.Allocator, layer: W.OverlayLayer) error{OutOfMemory}![]const u32 {
    o.lock.lock();
    defer o.lock.unlock();
    const out = try a.alloc(u32, o.worlds.items.len + o.drawers.items.len);
    var n: usize = 0;
    if (layer == .under) n = o.worldsIn(out, {}, struct {
        fn shows(_: void, x: *const WorldDrawing) bool {
            return x.on_game;
        }
    }.shows);
    for (o.drawers.items) |x| if (x.layer == layer) {
        out[n] = x.id;
        n += 1;
    };
    return out[0..n];
}

/// Fills `out` with the visible world drawings and the newest gizmo. Returns the count. Under the lock.
pub fn worldsIn(o: *const Layers, out: []u32, ctx: anytype, shows: fn (@TypeOf(ctx), *const WorldDrawing) bool) usize {
    var n: usize = 0;
    var gizmo: ?u32 = null;
    for (o.worlds.items) |x| {
        if (!x.shown or !shows(ctx, x)) continue;
        if (x.is_gizmo) {
            gizmo = x.id;
            continue;
        }
        out[n] = x.id;
        n += 1;
    }
    if (gizmo) |id| {
        out[n] = id;
        n += 1;
    }
    return n;
}

/// Has one draw on `on`, all of the game, which is `size` big. It may have gone since.
pub fn draw(o: *Layers, id: u32, on: Ui.Draw, size: Vec2f) void {
    const x = found: {
        o.lock.lock();
        defer o.lock.unlock();
        for (o.drawers.items) |x| if (x.id == id) {
            x.thing.ref();
            break :found x;
        };
        break :found null;
    };
    if (x) |d| {
        defer d.thing.unref();
        return d.draw.call(.{on});
    }
    o.drawWorld(id, on, .{ .size = size, .seen = o.seen() orelse return });
}

/// Has one in the world draw on `on`, all of `place`. It may have gone since.
pub fn drawWorld(o: *Layers, id: u32, on: Ui.Draw, place: Place) void {
    const x = found: {
        o.lock.lock();
        defer o.lock.unlock();
        for (o.worlds.items) |x| if (x.id == id) {
            x.thing.ref();
            break :found x;
        };
        return;
    };
    defer x.thing.unref();
    var world: World = .init(on, place.size, place.seen);
    x.drawing.lock();
    defer x.drawing.unlock();
    x.paint(x, &world, place);
}

const Drawer = struct {
    thing: Things.Thing,
    host: *Layers,
    id: u32,
    layer: W.OverlayLayer,
    draw: Things.Callback(Draw),

    /// `function` is still the caller's on an error.
    fn create(things: *Things, layer: W.OverlayLayer, function: Draw) error{ OutOfMemory, Closing }!*Drawer {
        const o = &things.display.overlay.layers;
        const x = try o.a.create(Drawer);
        errdefer o.a.destroy(x);
        // Its holder's reference, and the list's
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .host = o, .id = undefined, .layer = layer, .draw = .init(things, function) };
        errdefer x.draw.forget();
        o.lock.lock();
        defer o.lock.unlock();
        try o.drawers.ensureUnusedCapacity(o.a, 1);
        try things.add(&x.thing);
        o.last +%= 1;
        x.id = o.last;
        o.drawers.appendAssumeCapacity(x);
        return x;
    }

    pub fn drop(x: *Drawer) void {
        x.thing.drop();
    }

    fn of(t: *Things.Thing) *Drawer {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const x = of(t);
        {
            x.host.lock.lock();
            defer x.host.lock.unlock();
            _ = x.host.drawers.orderedRemove(std.mem.findScalar(*Drawer, x.host.drawers.items, x).?);
        }
        x.draw.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = of(t);
        x.host.a.destroy(x);
    }
};

pub fn addDrawer(things: *Things, layer: W.OverlayLayer, function: Draw) Skry.Owned {
    return .from(Drawer.create(things, layer, function) catch {
        function.drop();
        return .none;
    });
}

pub fn addWorld(things: *Things, options: W.WorldDrawingOptions, function: WorldDrawing.Draw) W.WorldDrawing {
    return .from(WorldDrawing.Plain.create(things, options, function) catch {
        function.drop();
        return .none;
    });
}

pub fn addGizmo(things: *Things, options: W.GizmoOptions, moved: Gizmo.Moved) W.Gizmo {
    return .from(Gizmo.create(things, options, moved) catch {
        moved.drop();
        return .none;
    });
}

/// A `Wraith.WorldDraw` onto a picture.
pub const World = struct {
    on: Ui.Draw,
    size: Vec2f,
    from: Vec3d,

    /// The camera's right, in the world.
    right: Vec3d,

    /// World to clip space, in f64 for worlds far from their origin.
    through: math.Mat4d,

    /// The smallest clip space `w` that's in front of the camera.
    const front = 1e-3;

    fn init(on: Ui.Draw, size: Vec2f, from: gpu.Live.Seen) World {
        return .{
            .on = on,
            .size = size,
            .from = if (from.view.inverse()) |x| x.getTranslation() else .init(0, 0, 0),
            .right = if (from.view.inverse()) |x| x.row(0).xyz().normalize() else .init(1, 0, 0),
            .through = from.view.mul(from.projection),
        };
    }

    fn clipped(w: *const World, at: Vec3d) Vec4f {
        return w.through.transformVec4(at.withW(1)).cast(f32);
    }

    fn placed(w: *const World, at: Vec4f) Vec2f {
        return .{ .x = (at.x / at.w + 1) / 2 * w.size.x, .y = (1 - at.y / at.w) / 2 * w.size.y };
    }

    pub fn projected(w: *const World, at: Vec3d) ?Vec2f {
        const x = w.clipped(at);
        return if (x.w >= front) w.placed(x) else null;
    }

    pub fn line(w: *World, from: Vec3d, to: Vec3d, color: u32, thickness: f32) void {
        var a = w.clipped(from);
        var b = w.clipped(to);
        if (a.w < front and b.w < front) return;
        if (a.w < front) a = cut(a, b) else if (b.w < front) b = cut(b, a);
        w.on.line(w.placed(a), w.placed(b), color, thickness);
    }

    /// Where the line from `behind` to `ahead` comes in front.
    fn cut(behind: Vec4f, ahead: Vec4f) Vec4f {
        var at = behind.lerp(ahead, (front - behind.w) / (ahead.w - behind.w));
        at.w = front;
        return at;
    }

    pub fn lines(w: *World, points: skry.ConstSlice(Vec3d), color: u32, thickness: f32) void {
        const all = points.slice();
        for (0..all.len / 2) |i| w.line(all[i * 2], all[i * 2 + 1], color, thickness);
    }

    pub fn path(w: *World, points: skry.ConstSlice(Vec3d), color: u32, thickness: f32, closed: bool) void {
        const all = points.slice();
        if (all.len < 2) return;
        for (all[0 .. all.len - 1], all[1..]) |a, b| w.line(a, b, color, thickness);
        if (closed) w.line(all[all.len - 1], all[0], color, thickness);
    }

    pub fn box(w: *World, min: Vec3d, max: Vec3d, color: u32, thickness: f32) void {
        for (0..8) |i| for (0..3) |axis| {
            const bit = @as(usize, 1) << @intCast(axis);
            if (i & bit == 0) w.line(corner(min, max, i), corner(min, max, i | bit), color, thickness);
        };
    }

    /// A bit of `i` for each axis it's at the far end of.
    fn corner(min: Vec3d, max: Vec3d, i: usize) Vec3d {
        return .init(if (i & 1 != 0) max.x else min.x, if (i & 2 != 0) max.y else min.y, if (i & 4 != 0) max.z else min.z);
    }

    pub fn point(w: *World, at: Vec3d, radius: f32, color: u32) void {
        w.on.circle(w.projected(at) orelse return, radius, color, 0);
    }

    pub fn text(w: *World, at: Vec3d, said: skry.String, style: Ui.TextStyle) void {
        _ = w.on.text(w.projected(at) orelse return, said, style);
    }

    pub fn skeleton(w: *World, bones: skry.ConstSlice(W.Bone), pose: skry.ConstSlice(math.Mat4d), style: W.SkeletonStyle) void {
        const n = @min(bones.len, pose.len);
        const places = pose.slice()[0..n];
        for (bones.slice()[0..n], places) |*bone, *at| {
            const joint = at.getTranslation();
            if (style.joints > 0) w.point(joint, style.joints, style.color);
            const on = bone.parent.get() orelse continue;
            if (on >= n) continue;
            switch (style.shape) {
                else => w.line(places[on].getTranslation(), joint, style.color, style.thickness),
            }
        }
    }

    pub fn grab(w: *World, id: u64, at: Vec3d, radius: f32) Ui.Grab {
        return w.on.grab(id, w.projected(at) orelse return std.mem.zeroes(Ui.Grab), radius);
    }

    pub fn project(w: *World, at: Vec3d) skry.Opt(Vec2f) {
        return if (w.projected(at)) |x| .from(x) else .none;
    }

    pub fn eye(w: *World) Vec3d {
        return w.from;
    }

    pub fn ray(w: *World, at: Vec2f) W.Ray {
        // Any depth between near and far is in front, whichever way depth goes
        const ahead: math.Vec4d = .init(at.x / w.size.x * 2 - 1, 1 - at.y / w.size.y * 2, 0.5, 1);
        const back = w.through.inverse() orelse math.Mat4d{};
        const to = back.transformVec4(ahead);
        return .{ .from = w.from, .direction = to.xyz().scale(1 / to.w).sub(w.from).normalize() };
    }
};

test "the world is drawn where it's seen, and not from behind the camera" {
    const testing = std.testing;
    const hand: math.Hand = .right;
    const view: math.Mat4d = .lookAt(.init(0, 0, 10), .init(0, 0, 0), .init(0, 1, 0), hand);
    const w: World = .init(.none, .{ .x = 200, .y = 100 }, .{ .view = view, .projection = .perspective(std.math.pi / 2.0, 2, 0.1, 100, hand) });
    try testing.expect(w.projected(.init(0, 0, 0)).?.approxEql(.{ .x = 100, .y = 50 }, 1e-3));
    // The top of it, moved up as it hides
    try testing.expect(w.projected(.init(0, 10, 0)).?.approxEql(.{ .x = 100, .y = 0 }, 1e-3));
    try testing.expect(w.projected(.init(20, 0, 0)).?.approxEql(.{ .x = 200, .y = 50 }, 1e-3));
    try testing.expectEqual(null, w.projected(.init(0, 0, 11)));
    try testing.expect(w.from.approxEql(.init(0, 0, 10), 1e-4));
    var same = w;
    try testing.expect(same.ray(.{ .x = 100, .y = 0 }).direction.approxEql(Vec3d.init(0, 1, -1).normalize(), 1e-4));
    const at = World.cut(w.clipped(.init(0, 0, 20)), w.clipped(.init(0, 0, 0)));
    try testing.expect(at.w == World.front);
}
