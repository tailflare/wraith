//! `Wraith.Gizmo`: handles to move, turn or scale things, over the game and in live pictures. `lock` guards what the plugin sets.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Layers = @import("Layers.zig");
const WorldDrawing = @import("WorldDrawing.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = math.Vec2f;
const Vec3d = math.Vec3d;
const Quatd = math.Quatd;

const Gizmo = @This();

pub const Moved = @typeInfo(@TypeOf(W.Overlay.gizmo)).@"fn".param_types[2].?;

is: WorldDrawing,
moved: Things.Callback(Moved),

lock: os.sync.Mutex = .{},
said: Said = .{},

held: os.atomic.Value(bool) = .init(false),

// Whoever's drawing it

drag: ?Drag = null,

/// Where each thing was last placed, not where the drag started, and where it was dragged to.
starts: std.ArrayList(W.Transform) = .empty,

ends: std.ArrayList(W.Transform) = .empty,

const Said = struct {
    options: W.GizmoOptions = .{},

    /// Each thing it's on, the active one last.
    at: std.ArrayList(W.Transform) = .empty,
};

/// In pixels: an axis, a ring, the ring around the view, and how near the mouse has to be.
const length = 110;

const ring = 92;
const view_ring = 108;
const reach = 8;

const colors = [3]u32{ 0xFF5D6CFF, 0x8BDB5EFF, 0x4C9DFFFF };
const units = [3]Vec3d{ .{ .x = 1 }, .{ .y = 1 }, .{ .z = 1 } };
const names = [3][]const u8{ "X", "Y", "Z" };

/// 0 to 2 are the axes, 3 to 5 the planes across them, and 6 the middle or the view ring.
const middle = 6;

const handles = 7;

/// How long a gizmo stays when its place isn't being drawn, in nanoseconds.
const unseen_for = 250 * std.time.ns_per_ms;

const Drag = struct {
    handle: u8,

    /// Its `Layers.Place`, and when that was last drawn.
    place: usize = 0,

    drawn: u64 = 0,
    mode: W.GizmoMode,
    pivot: W.GizmoPivot,

    /// The gizmo's own, as if it were on one thing.
    start: W.Transform,

    now: W.Transform,

    /// Where the mouse was pressed, and last was.
    from: Vec2f,

    last: Vec2f,

    /// The middle on screen and in the world as it started.
    centre: Vec2f,

    origin: Vec3d,

    /// The axis it's along or turns round, or the plane's normal.
    axis: Vec3d,

    /// Where the mouse's ray met the axis, as a distance along it, or the plane.
    along: f64 = 0,

    hit: Vec3d = .{},

    /// The way on screen that moves it, along an axis to scale or round a ring, and how long that is.
    across: Vec2f = .{},

    pixels: f32 = 1,

    /// For the view ring: which way is forward, and how far it has turned.
    sign: f32 = 1,

    turned: f64 = 0,
    angle: f64 = 0,

    /// From the middle to where a ring was pressed.
    arm: Vec3d = .{},
};

/// What a frame's drawn with.
const Look = struct {
    d: Ui.Draw,
    w: *Layers.World,
    at: W.Transform,

    /// What drawing is relative to, with `project`.
    centre: Vec3d,

    screen: Vec2f,

    /// The world's units in a pixel, there.
    unit: f64,

    axes: [3]Vec3d,

    /// From the middle to the camera.
    toward: Vec3d,

    /// `p` from the centre, on screen.
    fn project(l: *const Look, p: Vec3d) ?Vec2f {
        return l.w.projected(l.centre.add(p));
    }

    /// How much an axis or a plane's normal faces the camera.
    fn facing(l: *const Look, v: Vec3d) f32 {
        return @floatCast(@abs(v.dot(l.toward)));
    }
};

pub fn create(things: *Things, options: W.GizmoOptions, moved: Moved) error{ OutOfMemory, Closing }!*Gizmo {
    const o = &things.display.overlay.layers;
    const g = try o.a.create(Gizmo);
    errdefer o.a.destroy(g);
    // Its holder's reference, and the overlay's
    g.* = .{
        .is = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .host = o, .holder = g, .paint = paint, .is_gizmo = true, .on_game = true, .shown = false },
        .moved = .init(things, moved),
        .said = .{ .options = options },
    };
    errdefer g.moved.forget();
    errdefer g.is.free();
    try g.is.call("gizmo", "Gizmo", "move-3d");
    try g.is.begin();
    return g;
}

pub fn drop(g: *Gizmo) void {
    g.is.thing.drop();
}

pub fn setOnGame(g: *Gizmo, on: bool) void {
    g.is.setOnGame(on);
}

fn of(t: *Things.Thing) *Gizmo {
    const w = t.as(WorldDrawing);
    return @alignCast(@fieldParentPtr("is", w));
}

fn end(t: *Things.Thing) void {
    const g = of(t);
    g.is.leave();
    g.moved.end();
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const g = of(t);
    const a = g.is.host.a;
    g.is.free();
    g.said.at.deinit(a);
    g.starts.deinit(a);
    g.ends.deinit(a);
    a.destroy(g);
}

pub fn place(g: *Gizmo, at: []const W.Transform) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.said.at.clearRetainingCapacity();
    g.said.at.appendSlice(g.is.host.a, at) catch {};
}

pub fn set(g: *Gizmo, options: W.GizmoOptions) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.said.options = options;
}

/// The newest shown is last.
pub fn show(g: *Gizmo, on: bool) void {
    const o = g.is.host;
    o.lock.lock();
    defer o.lock.unlock();
    if (g.is.shown == on) return;
    g.is.shown = on;
    if (!on) return;
    const i = std.mem.findScalar(*WorldDrawing, o.worlds.items, &g.is) orelse return;
    _ = o.worlds.orderedRemove(i);
    o.worlds.appendAssumeCapacity(&g.is);
}

pub fn isHeld(g: *Gizmo) bool {
    return g.held.load(.acquire);
}

/// Each frame it's the newest shown, in each place it is.
fn paint(w: *WorldDrawing, world: *Layers.World, at: Layers.Place) void {
    const g: *Gizmo = @alignCast(@fieldParentPtr("is", w));
    const mods = w.thing.things.display.input.router().mods();
    const options = said: {
        g.lock.lock();
        defer g.lock.unlock();
        const options = g.said.options;
        if (g.drag == null) {
            g.starts.clearRetainingCapacity();
            g.starts.appendSlice(w.host.a, g.said.at.items) catch {};
        }
        break :said options;
    };
    if (g.drag) |x| if (x.mode != options.mode or x.pivot != options.pivot or os.time.nanos() -| x.drawn > unseen_for) g.letGo();
    const is_elsewhere = if (g.drag) |x| x.place != at.id else false;
    const now = if (g.drag) |x| x.now else middleOf(g.starts.items, options.pivot) orelse return;
    const l = look(world.on, world, now, options) orelse return if (!is_elsewhere) g.letGo();
    var grabs: [handles]?Ui.Grab = @splat(null);
    switch (options.mode) {
        .move => g.drawMove(&l, &grabs),
        .rotate => g.drawRotate(&l, &grabs),
        .scale => g.drawScale(&l, &grabs),
        _ => return,
    }
    if (!is_elsewhere) g.follow(&l, &grabs, options, mods, at.id);
}

fn look(d: Ui.Draw, w: *Layers.World, at: W.Transform, options: W.GizmoOptions) ?Look {
    const centre = at.position;
    const screen = w.projected(centre) orelse return null;
    const away = centre.distance(w.from);
    if (away <= 0) return null;
    // The size of a pixel in the world, from how far a step to the camera's right moves on screen
    const step = away * 0.05;
    const beside = w.projected(centre.add(w.right.scale(step))) orelse return null;
    const pixels = beside.distance(screen) / step;
    if (!(pixels > 0)) return null;
    const turned = if (options.mode == .scale) at.rotation else options.axes.get() orelse at.rotation;
    var axes = units;
    for (&axes) |*a| a.* = turned.normalize().rotate(a.*);
    return .{ .d = d, .w = w, .at = at, .centre = centre, .screen = screen, .unit = 1 / pixels, .axes = axes, .toward = w.from.sub(centre).normalize() };
}

// Drawing

fn idOf(g: *const Gizmo, handle: usize) u64 {
    return 0x6712_0000_0000_0000 | (@as(u64, g.is.id) << 8) | handle;
}

/// How highlighted it is, from 0 to 1. Others dim while one is held.
fn lit(g: *const Gizmo, l: *const Look, handle: usize, grab: ?Ui.Grab) struct { f32, f32 } {
    const on = if (g.drag) |x| x.handle == handle else if (grab) |x| x.hovered else false;
    const e = l.d.ease(g.idOf(handle), if (on) 1 else 0, 0.12);
    const dim: f32 = if (g.drag != null and !on) 0.3 else 1;
    return .{ e, dim };
}

/// Hides axes pointing at the camera and planes seen edge on, as they're hard to drag.
fn axisShown(l: *const Look, a: Vec3d) f32 {
    return std.math.clamp((0.985 - l.facing(a)) / 0.08, 0, 1);
}

fn planeShown(l: *const Look, normal: Vec3d) f32 {
    return std.math.clamp((l.facing(normal) - 0.12) / 0.15, 0, 1);
}

fn drawMove(g: *Gizmo, l: *const Look, grabs: *[handles]?Ui.Grab) void {
    const d = l.d;
    const span = length * l.unit;
    for (order(l)) |i| {
        const shown = planeShown(l, l.axes[i]);
        const held = if (g.drag) |x| x.handle == 3 + i else false;
        if (shown <= 0.02 and !held) continue;
        const a = l.axes[(i + 1) % 3];
        const b = l.axes[(i + 2) % 3];
        var corners: [4]Vec2f = undefined;
        for ([4][2]f32{ .{ 0.22, 0.22 }, .{ 0.42, 0.22 }, .{ 0.42, 0.42 }, .{ 0.22, 0.42 } }, &corners) |s, *c| {
            c.* = l.project((a.scale(s[0] * span)).add(b.scale(s[1] * span))) orelse break;
        } else {
            const mid = corners[0].lerp(corners[2], 0.5);
            grabs[3 + i] = d.grab(g.idOf(3 + i), mid, @max(corners[0].distance(corners[2]) / 2, reach));
            const e, const dim = g.lit(l, 3 + i, grabs[3 + i]);
            const f = shown * dim;
            d.shape(&corners, fade(colors[i], (0.22 + 0.4 * e) * f));
            d.path(&corners, fade(mix(colors[i], 0xFFFFFFFF, 0.4 * e), (0.6 + 0.4 * e) * f), 1 + e, true);
        }
    }
    for (order(l)) |i| g.drawAxis(l, grabs, i, span, .arrow);
    grabs[middle] = d.grab(g.idOf(middle), l.screen, 11);
    const e, const dim = g.lit(l, middle, grabs[middle]);
    d.circle(l.screen, 9 + 2 * e, fade(0x000000FF, 0.25 * dim), 0);
    d.circle(l.screen, 9 + 2 * e, fade(mix(0xE8ECF2FF, 0xFFFFFFFF, e), dim), 1.5 + e);
    if (g.drag) |x| {
        if (x.handle < 3) guide(l, x.origin, x.axis, colors[x.handle]);
        l.w.line(x.start.position, x.now.position, 0xFFFFFF70, 1);
        l.w.point(x.start.position, 3, 0xFFFFFF90);
    }
}

const End = enum { arrow, cube };

fn drawAxis(g: *Gizmo, l: *const Look, grabs: *[handles]?Ui.Grab, i: usize, span: f64, tip: End) void {
    const a = l.axes[i];
    const shown = axisShown(l, a);
    const held = if (g.drag) |x| x.handle == i else false;
    if (shown <= 0.02 and !held) return;
    const stretch: f64 = stretch: {
        const x = g.drag orelse break :stretch 1;
        if (!held or x.mode != .scale) break :stretch 1;
        break :stretch part(x.now.scale, i) / @max(@abs(part(x.start.scale, i)), 1e-6);
    };
    const far = a.scale(span * stretch);
    const from = l.project((a.scale(span * 0.12))) orelse return;
    const to = l.project(far) orelse return;
    grabs[i] = l.d.grabAlong(g.idOf(i), &[2]Vec2f{ from, to }, reach);
    const e, const dim = g.lit(l, i, grabs[i]);
    const f = @max(shown, @as(f32, if (held) 1 else 0)) * dim;
    const color = fade(mix(colors[i], 0xFFFFFFFF, 0.35 * e), f);
    stroke(l.d, from, to, color, 2 + 1.5 * e, 3 + 6 * e);
    switch (tip) {
        .arrow => cone(l, far, a, color, e),
        .cube => cube(l, far, color, e),
    }
}

fn drawRotate(g: *Gizmo, l: *const Look, grabs: *[handles]?Ui.Grab) void {
    const d = l.d;
    // The ball the rings are on. Each ring passes behind at its edge
    d.circle(l.screen, ring, 0x0A081447, 0);
    d.circle(l.screen, ring, 0xE8ECF273, 1.5);
    var fronts: [3][65]Vec2f = undefined;
    var counts: [3]usize = @splat(0);
    var looks: [3]struct { f32, f32 } = undefined;
    for (order(l)) |i| {
        const a = l.axes[i];
        const u = across(a);
        const v = a.cross(u);
        const r = ring * l.unit;
        const run = halves(u, v, l.toward);
        const front = &fronts[i];
        var back: [65]Vec2f = undefined;
        var nf: usize = 0;
        var nb: usize = 0;
        const fail = for (0..65) |n| {
            // After a full circle the first point only repeats to close it
            if (n == 64 and run.front < 64) break false;
            const s = l.project((point(u, v, r, run.first + n))) orelse break true;
            if (n < run.front or run.front == 64) {
                front[nf] = s;
                nf += 1;
            } else {
                back[nb] = s;
                nb += 1;
            }
        } else false;
        if (fail) continue;
        if (nf > 1) grabs[i] = d.grabAlong(g.idOf(i), front[0..nf], reach);
        counts[i] = nf;
        looks[i] = g.lit(l, i, grabs[i]);
        _, const dim = looks[i];
        if (nb > 1) d.path(back[0..nb], fade(colors[i], 0.5 * dim), 2, false);
    }
    // Over the backs of them all
    for (order(l)) |i| if (counts[i] > 1) {
        const front = fronts[i][0..counts[i]];
        const e, const dim = looks[i];
        const color = fade(mix(colors[i], 0xFFFFFFFF, 0.35 * e), dim);
        d.path(front, fade(color, 0.35), 6 + 6 * e, false);
        d.path(front, color, 2 + 1.5 * e, false);
    };
    var outer: [65]Vec2f = undefined;
    for (&outer, 0..) |*p, j| {
        const t = @as(f32, @floatFromInt(j)) / 64 * std.math.tau;
        p.* = l.screen.add(.{ .x = @cos(t) * view_ring, .y = @sin(t) * view_ring });
    }
    grabs[middle] = d.grabAlong(g.idOf(middle), &outer, reach);
    const e, const dim = g.lit(l, middle, grabs[middle]);
    d.path(&outer, fade(mix(0xE8ECF2FF, 0xFFFFFFFF, e), (0.7 + 0.3 * e) * dim), 1.5 + 1.5 * e, false);
    if (g.drag) |x| swept(l, x);
}

/// Which of a ring's 64 points face the camera: `front` of them, starting at `first`.
fn halves(u: Vec3d, v: Vec3d, toward: Vec3d) struct { first: usize, front: usize } {
    var is_front: [64]bool = undefined;
    for (&is_front, 0..) |*is, j| is.* = point(u, v, 1, j).dot(toward) >= -1e-3;
    const first = for (0..64) |j| {
        if (is_front[j] and !is_front[(j + 63) % 64]) break j;
    } else return .{ .first = 0, .front = 64 };
    var front: usize = 0;
    while (is_front[(first + front) % 64]) front += 1;
    return .{ .first = first, .front = front };
}

/// The angle turned, as a slice of the ring.
fn swept(l: *const Look, x: Drag) void {
    const turned = x.angle;
    if (@abs(turned) < 1e-4) return;
    const color = if (x.handle < 3) colors[x.handle] else 0xE8ECF2FF;
    const arm = if (x.handle < 3) x.arm.normalize().scale(ring * l.unit) else x.arm;
    var fan: [66]Vec2f = undefined;
    fan[0] = l.screen;
    const steps: usize = 64;
    const shown = std.math.clamp(turned, -std.math.tau, std.math.tau);
    for (0..steps + 1) |j| {
        const t = shown * @as(f32, @floatFromInt(j)) / steps;
        if (x.handle < 3) {
            fan[j + 1] = l.project((Quatd.fromAxisAngle(x.axis, t).rotate(arm))) orelse return;
        } else {
            const r = x.from.sub(x.centre).normalize().scale(view_ring);
            const c: f32 = @floatCast(@cos(t * x.sign));
            const s: f32 = @floatCast(@sin(t * x.sign));
            fan[j + 1] = l.screen.add(.{ .x = r.x * c - r.y * s, .y = r.x * s + r.y * c });
        }
    }
    l.d.shape(&fan, fade(color, 0.22));
    l.d.line(fan[0], fan[1], fade(color, 0.8), 1);
    l.d.line(fan[0], fan[steps + 1], color, 1.5);
}

fn drawScale(g: *Gizmo, l: *const Look, grabs: *[handles]?Ui.Grab) void {
    const span = length * l.unit;
    for (order(l)) |i| g.drawAxis(l, grabs, i, span, .cube);
    grabs[middle] = l.d.grab(g.idOf(middle), l.screen, 11);
    const e, const dim = g.lit(l, middle, grabs[middle]);
    l.d.circle(l.screen, 7 + 2 * e, fade(mix(0xE8ECF2FF, 0xFFFFFFFF, e), dim), 0);
}

/// The axes, furthest first, so the nearest is over them.
fn order(l: *const Look) [3]usize {
    var out = [3]usize{ 0, 1, 2 };
    const Order = struct {
        fn less(look_: *const Look, a: usize, b: usize) bool {
            return look_.axes[a].dot(look_.toward) < look_.axes[b].dot(look_.toward);
        }
    };
    std.mem.sort(usize, &out, l, Order.less);
    return out;
}

fn point(u: Vec3d, v: Vec3d, r: f64, j: usize) Vec3d {
    const t = @as(f64, @floatFromInt(j % 64)) / 64 * std.math.tau;
    return u.scale(@cos(t) * r).add(v.scale(@sin(t) * r));
}

/// A faint line on along an axis, through where it started.
fn guide(l: *const Look, origin: Vec3d, axis: Vec3d, color: u32) void {
    const far = axis.scale(4000 * l.unit);
    l.w.line(origin.sub(far), origin.add(far), fade(color, 0.45), 1);
}

/// A line with a glow.
fn stroke(d: Ui.Draw, from: Vec2f, to: Vec2f, color: u32, thickness: f32, glow: f32) void {
    const dir = to.sub(from).normalize();
    const side = Vec2f.init(-dir.y, dir.x).scale(thickness / 2);
    const quad = [4]Vec2f{ from.add(side), to.add(side), to.sub(side), from.sub(side) };
    d.glow(&quad, fade(color, 0.35), glow);
    d.line(from, to, color, thickness);
}

fn cone(l: *const Look, base: Vec3d, a: Vec3d, color: u32, e: f32) void {
    const long = (17 + 2 * e) * l.unit;
    const wide = (5.5 + 1 * e) * l.unit;
    const u = across(a);
    const v = a.cross(u);
    var points: [13]Vec2f = undefined;
    points[0] = l.project(base.add(a.scale(long))) orelse return;
    for (points[1..], 0..) |*p, j| {
        const t = @as(f64, @floatFromInt(j)) / 12 * std.math.tau;
        p.* = l.project(base.add(u.scale(@cos(t) * wide)).add(v.scale(@sin(t) * wide))) orelse return;
    }
    var out: [32]Vec2f = undefined;
    const shape = hull(&points, &out);
    const from = l.project(base) orelse return;
    l.d.shade(shape, from, points[0], &[2]Ui.ColorStop{ .{ .at = 0, .color = mix(color, 0x000000FF, 0.35) }, .{ .at = 1, .color = mix(color, 0xFFFFFFFF, 0.25) } });
}

fn cube(l: *const Look, at: Vec3d, color: u32, e: f32) void {
    const half = (4.5 + 1.5 * e) * l.unit;
    var points: [8]Vec2f = undefined;
    for (&points, 0..) |*p, j| {
        var c = at;
        for (l.axes, 0..) |a, k| c = c.add(a.scale(if ((j >> @intCast(k)) & 1 != 0) half else -half));
        p.* = l.project(c) orelse return;
    }
    var out: [32]Vec2f = undefined;
    const shape = hull(&points, &out);
    const from = l.project(at.add(l.toward.scale(-half))) orelse return;
    const to = l.project(at.add(l.toward.scale(half)).add(l.w.right.scale(-half))) orelse return;
    l.d.shade(shape, from, to, &[2]Ui.ColorStop{ .{ .at = 0, .color = mix(color, 0x000000FF, 0.3) }, .{ .at = 1, .color = mix(color, 0xFFFFFFFF, 0.25) } });
}

/// Any direction at right angles to `a`.
fn across(a: Vec3d) Vec3d {
    const t: Vec3d = if (@abs(a.x) < 0.9) .{ .x = 1 } else .{ .y = 1 };
    return a.cross(t).normalize();
}

/// The convex hull of up to 15 points, in order.
fn hull(points: []Vec2f, out: *[32]Vec2f) []Vec2f {
    const Sort = struct {
        fn less(_: void, a: Vec2f, b: Vec2f) bool {
            return a.x < b.x or (a.x == b.x and a.y < b.y);
        }
    };
    std.mem.sort(Vec2f, points, {}, Sort.less);
    var n: usize = 0;
    for (points) |p| {
        while (n >= 2 and turn(out[n - 2], out[n - 1], p) <= 0) n -= 1;
        out[n] = p;
        n += 1;
    }
    const lower = n + 1;
    var i = points.len - 1;
    while (i > 0) {
        i -= 1;
        const p = points[i];
        while (n >= lower and turn(out[n - 2], out[n - 1], p) <= 0) n -= 1;
        out[n] = p;
        n += 1;
    }
    return out[0 .. n - 1];
}

fn turn(a: Vec2f, b: Vec2f, c: Vec2f) f32 {
    return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
}

/// `color` with its alpha times `f`.
fn fade(color: u32, f: f32) u32 {
    const alpha: f32 = @floatFromInt(color & 0xFF);
    return (color & 0xFFFFFF00) | @as(u32, @intFromFloat(@round(alpha * std.math.clamp(f, 0, 1))));
}

/// Part of the way from one colour to another, `t` from 0 to 1, keeping `a`'s alpha.
fn mix(a: u32, b: u32, t: f32) u32 {
    var out: u32 = a & 0xFF;
    inline for (.{ 24, 16, 8 }) |shift| {
        const x: f32 = @floatFromInt((a >> shift) & 0xFF);
        const y: f32 = @floatFromInt((b >> shift) & 0xFF);
        out |= @as(u32, @intFromFloat(@round(x + (y - x) * std.math.clamp(t, 0, 1)))) << shift;
    }
    return out;
}

fn part(v: Vec3d, i: usize) f64 {
    return @as(*const [3]f64, @ptrCast(&v))[i];
}

fn partOf(v: *Vec3d, i: usize) *f64 {
    return &@as(*[3]f64, @ptrCast(v))[i];
}

// Dragging

/// Starts, carries on or ends a drag from what the mouse did to the handles.
fn follow(g: *Gizmo, l: *const Look, grabs: *const [handles]?Ui.Grab, options: W.GizmoOptions, mods: Ui.Mods, place_: usize) void {
    if (g.drag == null) {
        for (grabs, 0..) |grab, h| {
            const x = grab orelse continue;
            if (!x.pressed) continue;
            g.drag = begin(l, @intCast(h), x.from, options);
            g.drag.?.place = place_;
            g.held.store(true, .release);
            break;
        }
    }
    const x = &(g.drag orelse return);
    x.drawn = os.time.nanos();
    const grab = grabs[x.handle] orelse return g.letGo();
    if (!grab.held) return g.letGo();
    const was = x.now;
    update(l, x, grab.at, options, mods);
    if (!std.meta.eql(was, x.now)) g.tell(x, false);
    g.label(l, x, grab.at);
}

/// The gizmo's transform: at the last item or the middle of all, aligned to the last.
fn middleOf(all: []const W.Transform, pivot: W.GizmoPivot) ?W.Transform {
    const out = all[(std.math.sub(usize, all.len, 1) catch return null)];
    if (pivot == .active or all.len == 1) return out;
    var sum: Vec3d = .{};
    for (all) |x| sum = sum.add(x.position);
    return .{ .position = sum.scale(1 / @as(f64, @floatFromInt(all.len))), .rotation = out.rotation };
}

/// Where something from `at` ends up after drag `x`.
fn dragged(x: *const Drag, at: W.Transform) W.Transform {
    if (std.meta.eql(x.start, at)) return x.now;
    var out = at;
    const first = x.start.rotation.normalize();
    switch (x.mode) {
        .move => {
            const by = x.now.position.sub(x.start.position);
            out.position = at.position.add(by);
        },
        .rotate => {
            const by = Quatd.fromAxisAngle(x.axis, x.angle);
            out.rotation = at.rotation.mul(by).normalize();
            if (x.pivot != .each) out.position = x.origin.add(by.rotate(at.position.sub(x.origin)));
        },
        .scale => {
            for (0..3) |i| {
                const was = part(x.start.scale, i);
                if (was != 0) partOf(&out.scale, i).* *= part(x.now.scale, i) / was;
            }
            if (x.pivot != .each) {
                var away = first.inverse().rotate(at.position.sub(x.origin));
                for (0..3) |i| {
                    const was = part(x.start.scale, i);
                    if (was != 0) partOf(&away, i).* *= part(x.now.scale, i) / was;
                }
                out.position = x.origin.add(first.rotate(away));
            }
        },
        _ => {},
    }
    return out;
}

fn letGo(g: *Gizmo) void {
    const x = g.drag orelse return;
    g.drag = null;
    g.held.store(false, .release);
    g.tell(&x, true);
}

fn tell(g: *Gizmo, x: *const Drag, done: bool) void {
    g.ends.resize(g.is.host.a, g.starts.items.len) catch return;
    for (g.ends.items, g.starts.items) |*to, at| to.* = dragged(x, at);
    if (!g.moved.enter()) return;
    defer g.moved.leave();
    g.moved.invoke(.{ g.ends.items, done });
}

fn begin(l: *const Look, handle: u8, from: Vec2f, options: W.GizmoOptions) Drag {
    var x: Drag = .{ .handle = handle, .mode = options.mode, .pivot = options.pivot, .start = l.at, .now = l.at, .from = from, .last = from, .centre = l.screen, .origin = l.centre, .axis = if (handle < 3) l.axes[handle] else if (handle < middle) l.axes[handle - 3] else l.toward };
    const ray = l.w.ray(from);
    switch (options.mode) {
        .move => {
            if (handle < 3) {
                x.along = closest(x.origin, x.axis, ray) orelse 0;
            } else {
                x.hit = meet(x.origin, x.axis, ray) orelse x.origin;
            }
        },
        .rotate => if (handle < 3) {
            // Where on the ring it was pressed, and which way round that moves on screen
            const u = across(x.axis);
            const v = x.axis.cross(u);
            const r = ring * l.unit;
            var best = std.math.inf(f32);
            for (0..64) |j| {
                const p = point(u, v, r, j);
                if (p.dot(l.toward) < -1e-3 * r) continue;
                const s = l.project((p)) orelse continue;
                if (s.distance(from) >= best) continue;
                best = s.distance(from);
                x.arm = p;
            }
            const on = l.project((x.arm)) orelse l.screen;
            const ahead = l.project((x.arm).add(x.axis.cross(x.arm).normalize().scale(10 * l.unit))) orelse on;
            x.across = ahead.sub(on).normalize();
            x.pixels = ring;
        } else {
            const p = across(x.axis).scale(view_ring * l.unit);
            const on = l.project((p)) orelse l.screen;
            const ahead = l.project((p).add(x.axis.cross(p).normalize().scale(10 * l.unit))) orelse on;
            x.sign = if (cross2(on.sub(l.screen), ahead.sub(on)) > 0) 1 else -1;
        },
        .scale => if (handle < 3) {
            const to = l.project((x.axis.scale(length * l.unit))) orelse l.screen;
            x.across = to.sub(l.screen).normalize();
            x.pixels = @max(to.distance(l.screen), 1);
        },
        _ => {},
    }
    return x;
}

fn update(l: *const Look, x: *Drag, mouse: Vec2f, options: W.GizmoOptions, mods: Ui.Mods) void {
    const snapping = mods.ctrl != options.snaps;
    switch (x.mode) {
        .move => {
            const ray = l.w.ray(mouse);
            var by: Vec3d = .{};
            if (x.handle < 3) {
                const s = closest(x.origin, x.axis, ray) orelse return;
                by = x.axis.scale(snap(s - x.along, options.snapMove, snapping));
            } else {
                const hit = meet(x.origin, x.axis, ray) orelse return;
                by = hit.sub(x.hit);
                if (snapping and options.snapMove > 0) {
                    if (x.handle < middle) {
                        const a = l.axes[(x.handle - 3 + 1) % 3];
                        const b = l.axes[(x.handle - 3 + 2) % 3];
                        by = a.scale(snap(by.dot(a), options.snapMove, true)).add(b.scale(snap(by.dot(b), options.snapMove, true)));
                    } else {
                        for (0..3) |i| partOf(&by, i).* = snap(part(by, i), options.snapMove, true);
                    }
                }
            }
            x.now.position = x.start.position.add(by);
        },
        .rotate => {
            if (x.handle < 3) {
                x.turned = mouse.sub(x.from).dot(x.across) / x.pixels;
            } else {
                const was = x.last.sub(x.centre);
                const is = mouse.sub(x.centre);
                if (was.length() > 1 and is.length() > 1) x.turned += std.math.atan2(cross2(was, is), was.dot(is)) * x.sign;
                x.last = mouse;
            }
            x.angle = snap(x.turned, std.math.degreesToRadians(options.snapTurn), snapping);
            x.now.rotation = x.start.rotation.mul(Quatd.fromAxisAngle(x.axis, x.angle)).normalize();
        },
        .scale => {
            var factor: f64 = if (x.handle < 3)
                1 + mouse.sub(x.from).dot(x.across) / x.pixels
            else
                1 + ((mouse.x - x.from.x) - (mouse.y - x.from.y)) / 150;
            factor = @max(1 + snap(factor - 1, options.snapScale, snapping), 0.01);
            x.now.scale = x.start.scale;
            if (x.handle < 3) partOf(&x.now.scale, x.handle).* *= factor else x.now.scale = x.start.scale.scale(factor);
        },
        _ => {},
    }
}

/// Shows the change beside the mouse.
fn label(g: *const Gizmo, l: *const Look, x: *const Drag, mouse: Vec2f) void {
    _ = g;
    // Three of the longest numbers there are
    var buffer: [3 * std.fmt.float.bufferSize(.decimal, f64) + 16]u8 = undefined;
    const text = switch (x.mode) {
        .move => moved: {
            const by = x.now.position.sub(x.start.position);
            if (x.handle < 3) break :moved std.fmt.bufPrint(&buffer, "{s} {d:.3}", .{ names[x.handle], by.dot(x.axis) }) catch return;
            break :moved std.fmt.bufPrint(&buffer, "{d:.3}, {d:.3}, {d:.3}", .{ by.x, by.y, by.z }) catch return;
        },
        .rotate => std.fmt.bufPrint(&buffer, "{d:.1}°", .{std.math.radiansToDegrees(x.angle)}) catch return,
        .scale => scaled: {
            const i: usize = if (x.handle < 3) x.handle else 0;
            const was = part(x.start.scale, i);
            break :scaled std.fmt.bufPrint(&buffer, "×{d:.3}", .{if (was != 0) part(x.now.scale, i) / was else 1}) catch return;
        },
        _ => return,
    };
    const style: Ui.TextStyle = .{ .font = .code, .size = 13, .color = 0xFFFFFFFF, .glow = 5, .glowColor = 0x000000D0 };
    _ = l.d.text(mouse.add(.{ .x = 18, .y = 12 }), text, style);
}

fn snap(v: f64, step: f64, on: bool) f64 {
    return if (on and step > 0) @round(v / step) * step else v;
}

fn cross2(a: Vec2f, b: Vec2f) f32 {
    return a.x * b.y - a.y * b.x;
}

/// How far along the line through `origin` the ray comes nearest it. Null if they're near parallel.
fn closest(origin: Vec3d, axis: Vec3d, ray: W.Ray) ?f64 {
    const w0 = origin.sub(ray.from);
    const b = axis.dot(ray.direction);
    const denom = 1 - b * b;
    if (denom < 1e-4) return null;
    return (b * ray.direction.dot(w0) - axis.dot(w0)) / denom;
}

/// Where the ray meets the plane through `origin`. Null if it's near edge on, or behind.
fn meet(origin: Vec3d, normal: Vec3d, ray: W.Ray) ?Vec3d {
    const facing = ray.direction.dot(normal);
    if (@abs(facing) < 1e-4) return null;
    const t = origin.sub(ray.from).dot(normal) / facing;
    return if (t > 0) ray.from.add(ray.direction.scale(t)) else null;
}

const tests = struct {
    const testing = std.testing;

    test "a ray meets an axis where it passes nearest, and a plane where it goes through" {
        const ray: W.Ray = .{ .from = .init(0, 0, -10), .direction = .init(0, 0, 1) };
        try testing.expectApproxEqAbs(2, closest(.init(-2, 0, 0), .init(1, 0, 0), ray).?, 1e-5);
        try testing.expectEqual(null, closest(.init(0, 0, 0), .init(0, 0, 1), ray));
        try testing.expect(meet(.init(0, 0, 3), .init(0, 0, 1), ray).?.approxEql(.init(0, 0, 3), 1e-5));
        try testing.expectEqual(null, meet(.init(0, 0, -20), .init(0, 0, 1), ray));
    }

    test "several things go with the gizmo, round its pivot or each in its place, all the same way" {
        const quarter = Quatd.fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);
        const one: W.Transform = .{ .position = .init(1, 0, 0), .rotation = .{} };
        const other: W.Transform = .{ .position = .init(3, 0, 0), .rotation = quarter };
        const middle_ = middleOf(&.{ other, one }, .middle).?;
        try testing.expect(middle_.position.approxEql(.init(2, 0, 0), 1e-5));
        try testing.expectEqual(quarter, middleOf(&.{ one, other }, .each).?.rotation);
        try testing.expectEqual(quarter, middleOf(&.{other}, .each).?.rotation);
        try testing.expectEqual(null, middleOf(&.{}, .active));

        var x: Drag = .{ .handle = 2, .mode = .rotate, .pivot = .active, .start = one, .now = one, .from = .{}, .last = .{}, .centre = .{}, .origin = one.position, .axis = .init(0, 0, 1), .angle = std.math.pi / 2.0 };
        const round = dragged(&x, other);
        try testing.expect(round.position.approxEql(one.position.add(quarter.rotate(.init(2, 0, 0))), 1e-5));
        x.pivot = .each;
        const turned = dragged(&x, other);
        try testing.expect(turned.position.approxEql(other.position, 1e-5) and turned.rotation.approxEql(quarter.mul(quarter), 1e-5));

        x.mode = .move;
        x.now.position = .init(2, 0, 0);
        try testing.expect(dragged(&x, other).position.approxEql(.init(4, 0, 0), 1e-5));

        x = .{ .handle = 6, .mode = .scale, .pivot = .active, .start = one, .now = one, .from = .{}, .last = .{}, .centre = .{}, .origin = one.position, .axis = .{ .x = 1 } };
        x.now.scale = .splat(2);
        const bigger = dragged(&x, other);
        try testing.expect(bigger.position.approxEql(.init(5, 0, 0), 1e-5) and bigger.scale.approxEql(.splat(2), 1e-5));
    }

    test "a hull goes round the outside, without what's within" {
        var points = [_]Vec2f{ .init(0, 0), .init(2, 0), .init(1, 1), .init(2, 2), .init(0, 2), .init(1, 0.5) };
        var out: [32]Vec2f = undefined;
        const shape = hull(&points, &out);
        try testing.expectEqual(4, shape.len);
        for (shape) |p| try testing.expect(!(p.x == 1));
    }

    test "snapping and colours" {
        try testing.expectEqual(0.5, snap(0.6, 0.25, true));
        try testing.expectEqual(0.6, snap(0.6, 0.25, false));
        try testing.expectEqual(0xFF000080, fade(0xFF0000FF, 0.5));
        try testing.expectEqual(0x808080FF, mix(0x000000FF, 0xFFFFFF00, 0.5016));
    }

    test "a ring's front is one half of it, however it's turned, and all of it seen from straight on" {
        for (0..40) |i| {
            const f: f64 = @floatFromInt(i);
            const axis = Vec3d.init(@sin(f * 1.3), @cos(f * 0.7), @sin(f * 2.1) + 0.1).normalize();
            const toward = Vec3d.init(@cos(f * 0.9), @sin(f * 1.7), 0.4).normalize();
            const u = across(axis);
            const v = axis.cross(u);
            const run = halves(u, v, toward);
            try testing.expect(run.front >= 31 and run.front <= 34);
            for (0..run.front) |n| try testing.expect(point(u, v, 1, run.first + n).dot(toward) > -2e-3);
            // Everything before and after it is behind
            try testing.expect(point(u, v, 1, run.first + run.front).dot(toward) < 0);
            try testing.expect(point(u, v, 1, run.first + 63).dot(toward) < 0);
        }
        const u = across(.unit_z);
        try testing.expectEqual(64, halves(u, Vec3d.unit_z.cross(u), .unit_z).front);
    }
};

test {
    _ = tests;
}
