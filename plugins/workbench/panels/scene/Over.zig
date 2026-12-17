//! Shows Scene's selection in the game and selects by click. Drawn on the render thread and on tools' threads, so shared state is locked.

const std = @import("std");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const fixed = @import("lib_view").keys.fixed;
const math = @import("wraith_math").Wraith.Math;
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const has = @import("lib_view").keys.has;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec3 = math.Vec3;

const Over = @This();

const io = std.Io.Threaded.global_single_threaded.io();

a: std.mem.Allocator,
api: W.Api,
scene: W.Scene,

/// References from its panel and its drawing, which may still be running when the panel closes.
refs: atomic.Value(u32) = .init(1),

/// Draws the selection, its bones, and what's under the mouse while picking. Owned by the workbench.
marks: W.WorldDrawing = .none,
bones: W.WorldDrawing = .none,

/// Input modes for selecting and for the gizmo. Selecting is pushed over the gizmo's, which hides until it's done. Workbench thread only.
picking_mode: W.PushedMode = .none,
gizmo_mode: W.PushedMode = .none,

/// Escape was pressed while picking, from the render thread.
stop: atomic.Value(bool) = .init(false),

/// The gizmo on the selection, while it has a `Transform`. Workbench thread only, except `moved`, which runs on the dragging thread.
gizmo: W.Gizmo = .none,
options: W.GizmoOptions = .{},

/// Where each thing it's on is. The workbench's.
at: std.ArrayList(W.Transform) = .empty,

/// Times drawing over the game, and finding what's under the mouse.
marking: W.Scope,
picking: W.Scope,

lock: std.Io.Mutex = .init,
shared: Both = .{},

/// Only entities with these components, by name, can be picked in the game. Empty for any. Guarded by the lock.
with: std.ArrayList(skry.String) = .empty,

// For `draw`, which is on one thread at a time

/// The selection in this frame.
marked: std.ArrayList(W.EntityId) = .empty,

/// The same, for `drawBones`, which is on one thread at a time too.
boned: std.ArrayList(W.EntityId) = .empty,

pub const Clicked = struct {
    entity: W.EntityId,

    /// Ctrl was held, so it's added or removed.
    more: bool,
};

const Both = struct {
    /// The last is the active one.
    picked: std.ArrayList(W.EntityId) = .empty,

    /// What the gizmo's on, in the order it was placed.
    placed: std.ArrayList(W.EntityId) = .empty,

    /// The next click in the game picks an entity.
    picking: bool = false,
    clicked: ?Clicked = null,

    /// The gizmo's, for what to call a step to undo.
    mode: W.GizmoMode = .move,

    /// The last key pressed over the game while the gizmo's up, from the render thread.
    asked: ?Ui.Chord = null,

    /// Escape was pressed over the game.
    cleared: bool = false,

    /// Draws the bones of the selection.
    bones: bool = true,
};

pub fn create(a: std.mem.Allocator, api: W.Api) error{OutOfMemory}!*Over {
    const x = try a.create(Over);
    x.* = .{ .a = a, .api = api, .scene = api.scene(), .marking = api.scope(.from("Marking")), .picking = api.scope(.from("Picking")) };
    return x;
}

pub fn close(x: *Over) void {
    x.setShown(false);
    x.unref();
}

fn unref(x: *Over) void {
    if (x.refs.fetchSub(1, .acq_rel) != 1) return;
    x.forget();
    x.with.deinit(x.a);
    x.at.deinit(x.a);
    x.marked.deinit(x.a);
    x.boned.deinit(x.a);
    x.shared.picked.deinit(x.a);
    x.shared.placed.deinit(x.a);
    x.a.destroy(x);
}

/// Over the game only while the workbench is open.
pub fn setShown(x: *Over, on: bool) void {
    if (on == (x.marks.table != null)) return;
    if (on) {
        _ = x.refs.fetchAdd(3, .monotonic);
        const overlay = x.api.overlay();
        x.marks = overlay.world(.{ .key = .from("picked"), .label = .from("Selection"), .icon = .from("box") }, .owned(x, draw, unref));
        x.bones = overlay.world(.{ .key = .from("bones"), .label = .from("Bones"), .icon = .from("bone") }, .owned(x, drawBones, unref));
        x.gizmo = overlay.gizmo(x.options, .owned(x, moved, unref));
        return;
    }
    x.setPicking(false);
    x.hold(&x.picking_mode, false, stopping);
    x.hold(&x.gizmo_mode, false, keyed);
    for ([_]*W.WorldDrawing{ &x.marks, &x.bones }) |one| {
        if (one.table != null) one.drop();
        one.* = .none;
    }
    if (x.gizmo.table != null) x.gizmo.drop();
    x.gizmo = .none;
}

pub fn setGizmo(x: *Over, options: W.GizmoOptions) void {
    x.options = options;
    {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        x.shared.mode = options.mode;
    }
    if (x.gizmo.table != null) x.gizmo.set(options);
}

/// Writes each one's new position while dragging, and makes an undo step when released.
fn moved(x: *Over, to: skry.ConstSlice(W.Transform), done: bool) void {
    const mode = blk: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        const placed = x.shared.placed.items;
        if (placed.len != to.len) return;
        for (placed, to.slice()) |one, at| x.scene.components(W.Transform).set(one, at).check() catch {};
        break :blk x.shared.mode;
    };
    if (done) x.api.history().step(.from(switch (mode) {
        .move => "Move",
        .rotate => "Turn",
        .scale => "Scale",
        _ => "Gizmo",
    }));
}

pub fn showsBones(x: *Over) bool {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    return x.shared.bones;
}

pub fn showBones(x: *Over, on: bool) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.shared.bones = on;
}

pub fn isPicking(x: *Over) bool {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    return x.shared.picking;
}

pub fn setPicking(x: *Over, on: bool) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.forget();
    x.shared.picking = on;
}

/// As `setPicking`, for something with every component in `names`.
pub fn pickWith(x: *Over, names: []const skry.String) error{OutOfMemory}!void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.forget();
    errdefer x.forget();
    for (names) |name| {
        const copy = try x.a.dupe(u8, name.slice());
        errdefer x.a.free(copy);
        try x.with.append(x.a, .from(copy));
    }
    x.shared.picking = true;
}

fn forget(x: *Over) void {
    for (x.with.items) |name| x.a.free(name.slice());
    x.with.clearRetainingCapacity();
}

/// Called each frame with the selection and whether all of it can move. Returns what was clicked since the last call.
pub fn follow(x: *Over, picked: []const W.EntityId, moves: bool, keys: *const Settings.SceneKeys) ?Clicked {
    const is_picking, const clicked = blk: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        defer x.shared.clicked = null;
        x.shared.picked.clearRetainingCapacity();
        x.shared.picked.appendSlice(x.a, picked) catch {};
        break :blk .{ x.shared.picking, x.shared.clicked };
    };
    const picking = is_picking and x.marks.table != null;
    const up = x.placeGizmo(picked, moves and !picking);
    x.hold(&x.gizmo_mode, up, keyed);
    x.hold(&x.picking_mode, picking, stopping);
    if (x.stop.swap(false, .acq_rel)) x.setPicking(false);
    x.heedKeys(keys);
    return clicked;
}

fn hold(x: *Over, mode: *W.PushedMode, on: bool, comptime handler: fn (*Over, W.InputEvent) void) void {
    if (on == (mode.table != null)) return;
    if (on) {
        _ = x.refs.fetchAdd(2, .monotonic);
        mode.* = x.api.input().pushMode(.{ .takes = .{ .mouse = true, .keyboard = true }, .cursor = true }, .owned(x, changed, unref), .owned(x, handler, unref));
        return;
    }
    mode.drop();
    mode.* = .none;
}

fn changed(_: *Over, _: bool) void {}

fn keyOf(e: W.InputEvent) ?Ui.Key {
    const what = e.what.get() orelse return null;
    if (what != .press) return null;
    const control = what.press.get() orelse return null;
    return if (control == .key) control.key else null;
}

/// The gizmo's keys, saved for the workbench to handle.
fn keyed(x: *Over, e: W.InputEvent) void {
    const what = e.what.get() orelse return;
    if (what != .press) return;
    const mods = x.api.input().mods();
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.shared.asked = .{ .control = what.press, .mods = mods };
}

fn stopping(x: *Over, e: W.InputEvent) void {
    if (keyOf(e) == .escape) x.stop.store(true, .release);
}

/// What was pressed over the game: one of the gizmo's, or Escape to clear the pick.
fn heedKeys(x: *Over, keys: *const Settings.SceneKeys) void {
    const pressed = blk: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        const asked = x.shared.asked orelse return;
        x.shared.asked = null;
        if (has(fixed("Escape").slice(), asked)) {
            x.shared.cleared = true;
            return;
        }
        break :blk asked;
    };
    var options = x.options;
    if (has(keys.move.slice(), pressed)) options.mode = .move else if (has(keys.rotate.slice(), pressed)) options.mode = .rotate else if (has(keys.scale.slice(), pressed)) options.mode = .scale else if (has(keys.worldAxes.slice(), pressed)) options.axes = toggled(options) else return;
    x.setGizmo(options);
}

/// Switches between the world's axes and the parent's.
pub fn toggled(options: W.GizmoOptions) @FieldType(W.GizmoOptions, "axes") {
    return if (options.axes.get() == null) .from(@FieldType(W.Transform, "rotation").identity) else .none;
}

/// Escape was pressed over the game since this was last asked.
pub fn wasCleared(x: *Over) bool {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    defer x.shared.cleared = false;
    return x.shared.cleared;
}

/// Puts it on the selection, except during a drag, if it should be `shown`. Returns whether it's visible.
fn placeGizmo(x: *Over, picked: []const W.EntityId, shown: bool) bool {
    if (x.gizmo.table == null) return false;
    const view = x.scene.view();
    if (view.table == null) return false;
    defer view.drop();
    if (x.gizmo.isHeld()) {
        // A drag continues on the same things until it's released
        x.gizmo.show(shown);
        return shown;
    }
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    const placed = &x.shared.placed;
    placed.clearRetainingCapacity();
    x.at.clearRetainingCapacity();
    if (shown) for (picked) |one| {
        if (one == W.game_entity or x.isCarried(view, picked, one)) continue;
        const t = x.scene.components(W.Transform).read(view, one) orelse continue;
        placed.ensureUnusedCapacity(x.a, 1) catch continue;
        x.at.append(x.a, t.*) catch continue;
        placed.appendAssumeCapacity(one);
    };
    x.gizmo.show(x.at.items.len > 0);
    if (x.at.items.len == 0) return false;
    const metre = view.worldOf(W.game_entity).unitsPerMetre;
    if (x.options.snapMove != metre / 4) {
        x.options.snapMove = metre / 4;
        x.gizmo.set(x.options);
    }
    x.gizmo.place(.from(x.at.items));
    return true;
}

/// Whether another one in `picked` is its parent, so moves it anyway.
fn isCarried(x: *Over, view: W.SceneView, picked: []const W.EntityId, entity: W.EntityId) bool {
    if (picked.len < 2) return false;
    var at = entity;
    while (x.scene.components(W.Parent).read(view, at)) |parent| {
        at = parent.entity;
        // The game can have one under itself
        if (at == W.game_entity or at == entity) return false;
        if (std.mem.findScalar(W.EntityId, picked, at) != null and x.scene.components(W.Transform).read(view, at) != null) return true;
    }
    return false;
}

fn draw(x: *Over, d: Ui.Draw, world: W.WorldDraw) void {
    const in = x.marking.enter();
    defer x.marking.leave(in);
    const picking = now: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        x.marked.clearRetainingCapacity();
        x.marked.appendSlice(x.a, x.shared.picked.items) catch {};
        break :now x.shared.picking;
    };
    const view = x.scene.view();
    if (view.table == null) return;
    defer view.drop();
    for (x.marked.items, 1..) |one, n| if (one != W.game_entity) {
        // The active one stands out
        x.mark(d, world, view, one, d.colors().accent, if (n == x.marked.items.len) 2 else 1);
    };
    if (!picking) return;
    // All of the game, so a click there isn't the game's
    const mouse = d.grabIn(1, .{}, .{ .x = 1e6, .y = 1e6 });
    if (!mouse.hovered and !mouse.held) return;
    const under = x.nearest(view, world.ray(mouse.at)) orelse return;
    if (std.mem.findScalar(W.EntityId, x.marked.items, under) == null) x.mark(d, world, view, under, d.colors().second, 1.5);
    if (!mouse.pressed) return;
    const more = x.api.input().mods().ctrl;
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    // A gizmo for a value only has one
    x.shared.clicked = .{ .entity = under, .more = more and x.with.items.len == 0 };
    x.shared.picking = x.shared.clicked.?.more;
}

fn drawBones(x: *Over, d: Ui.Draw, world: W.WorldDraw) void {
    const in = x.marking.enter();
    defer x.marking.leave(in);
    {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        if (!x.shared.bones) return;
        x.boned.clearRetainingCapacity();
        x.boned.appendSlice(x.a, x.shared.picked.items) catch {};
    }
    const view = x.scene.view();
    if (view.table == null) return;
    defer view.drop();
    for (x.boned.items) |one| if (one != W.game_entity) x.bonesOf(d, world, view, one);
}

/// Draws its bones, if it has any.
fn bonesOf(x: *Over, d: Ui.Draw, world: W.WorldDraw, view: W.SceneView, entity: W.EntityId) void {
    const skeleton = x.scene.components(W.Skeleton).read(view, entity) orelse return;
    const pose = x.scene.components(W.Pose).read(view, entity) orelse return;
    world.skeleton(skeleton.bones, .from(pose.bones.items().slice()), .{ .color = d.colors().second });
}

/// Its box, or where it is if it has none, and its name.
fn mark(x: *Over, d: Ui.Draw, world: W.WorldDraw, view: W.SceneView, entity: W.EntityId, color: u32, thickness: f32) void {
    const scene = x.scene;
    const box = if (scene.components(W.Bounds).read(view, entity)) |b| b.* else null;
    const at = if (scene.components(W.Transform).read(view, entity)) |t| t.position else if (box) |b| b.min.lerp(b.max, 0.5) else return;
    world.point(at, 3, color);
    var above = at;
    if (box) |b| {
        world.box(b.min, b.max, color, thickness);
        above = .init((b.min.x + b.max.x) / 2, b.max.y, (b.min.z + b.max.z) / 2);
    }
    const to = world.project(above).get() orelse return;
    const name = scene.components(W.Name).read(view, entity) orelse return;
    const style: Ui.TextStyle = .{ .color = color, .glow = 4, .glowColor = 0x000000FF };
    const size = d.measure(name.text, style);
    _ = d.text(.{ .x = to.x - size.x / 2, .y = to.y - size.y - 6 }, name.text, style);
}

/// What a click along `ray` is on.
fn nearest(x: *Over, view: W.SceneView, ray: W.Ray) ?W.EntityId {
    const in = x.picking.enter();
    defer x.picking.leave(in);
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    return view.hit(ray, .from(x.with.items)).get();
}
