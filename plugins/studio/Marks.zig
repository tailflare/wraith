//! Shows the selection in Studio's picture, and over the game if turned on: bones, IK, box and name.
//! Click to select the nearest bone, or drag a box. With the crosshair on, it selects characters and objects instead.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Vec2f = math.Vec2f;
const Freecam = @import("Freecam.zig");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Camera = @import("Camera.zig");
const W = wraith.Wraith;

const Marks = @This();

a: std.mem.Allocator,
api: W.Api,

/// Owned by Studio.
picker: W.Picker,

freecam: *Freecam,
bones: W.WorldDrawing = .none,
bounds: W.WorldDrawing = .none,

/// Each chain's target and pole.
ik: W.WorldDrawing = .none,

/// Under the mouse while picking.
under: W.WorldDrawing = .none,

/// Studio's picture, whose toggles also apply over the game. Only used on its thread.
live: W.LivePicture = .none,

/// It's over the game too.
on_game: atomic.Value(bool) = .init(false),

/// The picture shows the bones, so they're clicked there.
has_bones: atomic.Value(bool) = .init(true),

has_ik: atomic.Value(bool) = .init(true),

/// The next click, in the picture or over the game, picks who's there rather than a bone.
picking: atomic.Value(bool) = .init(false),

/// The pick is for the camera to orbit, not to select.
for_orbit: atomic.Value(bool) = .init(false),

/// Ctrl's down in Studio's window, which the game's input doesn't hear of.
ctrl: atomic.Value(bool) = .init(false),

/// Shows the cursor over the game and takes the mouse and keyboard while picking. Studio's thread's.
mode: W.PushedMode = .none,

/// Guards everything below, as it's drawn and clicked on different threads.
lock: std.Io.Mutex = .init,

/// What was asked for with the mouse since the last frame, which Studio's thread picks.
asked: ?Asked = null,

asked_for: std.ArrayList(W.Pick) = .empty,

/// It was the pole that was clicked.
asked_pole: bool = false,

/// The picker `revision` whose selection is for the pole of the chain ending there. Studio's thread only.
pole_of: ?u64 = null,

/// What the mouse is on in the bones' tree.
lit: ?W.Pick = null,

/// The models of the selection and everything attached, with the scene and selection versions they're from.
models: std.ArrayList(W.EntityId) = .empty,

models_of: ?[2]u64 = null,

/// Where the bones are drawn, for one draw, and which of them are by the mouse.
dots: std.ArrayList(Dot) = .empty,

near: std.ArrayList(u32) = .empty,

/// Which one near the mouse the wheel moved to, as long as they're the same ones.
stepped: ?struct { to: Spot, among: u64 } = null,

/// Wheel notches since the last draw, and whether several things are there to cycle through.
wheel: f32 = 0,

overlap: bool = false,

const Asked = enum { one, toggled, boxed, boxed_too, orbited };

/// A bone, or the pole of the chain that ends at it.
const Spot = struct {
    pick: W.Pick,
    pole: bool = false,

    fn isSame(one: Spot, other: Spot) bool {
        return one.pole == other.pole and pose.isSame(one.pick, other.pick);
    }
};

const Dot = struct { spot: Spot, at: Vec2f, away: f32 };

/// How close the mouse must be to click a bone, and how far a drag is before it's a box.
const reach = 10;

const dragged = 4;

/// With more than these by the mouse, only the nearest is meant, and the wheel is the camera's.
const most_named = 12;

const io = @import("shared_builtin").io;

pub fn open(m: *Marks) void {
    const overlay = m.api.overlay();
    m.bones = overlay.world(.{ .key = .from("bones"), .label = .from("Bones"), .icon = .from("bone"), .onGame = false }, .init(m, drawBones));
    m.bounds = overlay.world(.{ .key = .from("bounds"), .label = .from("Bounds"), .icon = .from("box"), .onGame = false }, .init(m, drawBounds));
    m.ik = overlay.world(.{ .key = .from("ik"), .label = .from("IK"), .icon = .from("waypoints"), .onGame = false }, .init(m, drawIk));
    m.under = overlay.world(.{ .key = .from("under"), .onGame = false }, .init(m, drawUnder));
}

pub fn close(m: *Marks) void {
    for ([_]*W.WorldDrawing{ &m.bones, &m.bounds, &m.ik, &m.under }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    if (m.mode.table != null) m.mode.drop();
    m.mode = .none;
    m.asked_for.deinit(m.a);
    m.models.deinit(m.a);
    m.dots.deinit(m.a);
    m.near.deinit(m.a);
}

/// In the picture, unless the player's ticked them off.
pub fn showIn(m: *Marks, live: W.LivePicture) void {
    m.live = live;
    for ([_]W.WorldDrawing{ m.bones, m.bounds, m.ik, m.under }) |x| if (x.table != null) live.show(x, true);
}

/// Whether one of Studio's is shown over the game.
pub fn isOnGame(m: *const Marks, x: W.WorldDrawing) bool {
    return m.on_game.load(.acquire) and (m.live.table == null or m.live.isShown(x));
}

/// The next click sets the orbit point.
pub fn chooseOrbit(m: *Marks) void {
    const is_on = m.picking.load(.acquire) and m.for_orbit.load(.acquire);
    m.for_orbit.store(true, .release);
    m.setPicking(!is_on);
}

pub fn setPicking(m: *Marks, on: bool) void {
    m.picking.store(on, .release);
}

/// Each frame, on Studio's thread.
pub fn follow(m: *Marks) void {
    m.answer() catch |err| std.log.warn("can't select it: {t}", .{err});
    m.has_bones.store(m.live.table == null or m.bones.table == null or m.live.isShown(m.bones), .release);
    m.has_ik.store(m.live.table == null or m.ik.table == null or m.live.isShown(m.ik), .release);
    const picking = m.picking.load(.acquire);
    for ([_]W.WorldDrawing{ m.bones, m.bounds, m.ik }) |x| if (x.table != null) x.setOnGame(m.isOnGame(x));
    if (m.under.table != null) m.under.setOnGame(picking);
    if (picking == (m.mode.table != null)) return;
    if (picking) {
        m.mode = m.api.input().pushMode(.{ .takes = .{ .mouse = true, .keyboard = true }, .cursor = true }, .init(m, modeChanged), .init(m, pressed));
        return;
    }
    m.mode.drop();
    m.mode = .none;
}

/// What was asked for with the mouse.
fn answer(m: *Marks) !void {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(m.a);
    var is_pole = false;
    const asked = blk: {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        const asked = m.asked orelse return;
        m.asked = null;
        is_pole = m.asked_pole;
        if (asked == .boxed_too) try picks.appendSlice(m.a, m.picker.all().slice());
        for (m.asked_for.items) |one| if (!has(picks.items, one)) try picks.append(m.a, one);
        break :blk asked;
    };
    if (picks.items.len == 0) return;
    if (asked == .orbited) return m.freecam.setAround(.{ .one = picks.items[0] });
    if (asked == .toggled) m.picker.toggle(picks.items[0]) else m.picker.set(.from(@as([]const W.Pick, picks.items)));
    m.pole_of = if (is_pole and asked == .one) m.picker.revision() else null;
}

/// The chain whose pole was clicked, if nothing else is. Studio's thread only.
pub fn poleOf(m: *const Marks, scene: W.Scene, view: W.SceneView) ?struct { entity: W.EntityId, chain: W.IkChain } {
    if (m.pole_of == null or m.pole_of != m.picker.revision()) return null;
    const picks = m.picker.all().slice();
    if (picks.len != 1) return null;
    const c = pose.liveChain(pose.chainsOf(scene, view, picks[0].entity), picks[0].part.get() orelse return null) orelse return null;
    return if (hasPole(&c)) .{ .entity = picks[0].entity, .chain = c } else null;
}

fn hasPole(c: *const W.IkChain) bool {
    return c.solver == .twoBone and c.pole.get() != null;
}

fn has(picks: []const W.Pick, one: W.Pick) bool {
    for (picks) |x| if (pose.isSame(x, one)) return true;
    return false;
}

/// Highlights `one` until the next call, or clears it with null. Any thread.
pub fn light(m: *Marks, one: ?W.Pick) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.lit = one;
}

/// The wheel moves to the next one under the mouse. False if there aren't several.
pub fn step(m: *Marks, notches: f32) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    if (!m.overlap) return false;
    m.wheel += notches;
    return true;
}

fn modeChanged(_: *Marks, _: bool) void {}

fn pressed(m: *Marks, e: W.InputEvent) void {
    const what = e.what.get() orelse return;
    if (what != .press) return;
    const control = what.press.get() orelse return;
    if (control == .key and control.key == .escape) m.setPicking(false);
}

pub fn setOnGame(m: *Marks, on: bool) void {
    m.on_game.store(on, .release);
}

/// Draws the bones of the selected entities, thin enough to see through, with selected ones marked.
fn drawBones(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    if (m.picker.table == null) return;
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const colors = d.colors();
    const picks = m.picker.all().slice();
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.gather(scene, view, picks);
        for (m.models.items) |one| world.skeleton(.from(pose.bonesOf(scene, view, one)), .from(pose.worldsOf(scene, view, one)), .{ .color = faded(colors.text, 0x70), .thickness = 1, .joints = 1.5 });
    }
    for (picks) |one| if (one.part.get()) |id| if (boneOf(scene, view, one.entity, id)) |at| world.point(at, 5, colors.accent);
}

/// Draws each chain's target, with a line from its tip if out of reach, and its pole, with a line from the bend.
fn drawIk(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    if (m.picker.table == null) return;
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const colors = d.colors();
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.gather(scene, view, m.picker.all().slice());
    for (m.models.items) |one| {
        const bones = pose.bonesOf(scene, view, one);
        const worlds = pose.worldsOf(scene, view, one);
        if (bones.len != worlds.len) continue;
        for (pose.chainsOf(scene, view, one)) |*c| {
            const tip = pose.indexOf(bones, c.tip) orelse continue;
            if (!c.enabled or c.weight <= 0) continue;
            const base = pose.baseOf(worlds, c.space);
            const target = base.transformPoint(c.target);
            world.line(worlds[tip].getTranslation(), target, faded(colors.accent, 0xA0), 1);
            if (world.project(target).get()) |at| d.circle(at, 8, colors.accent, 1.5);
            if (!hasPole(c)) continue;
            const pole = base.transformPoint(c.pole.get().?);
            if (bones[tip].parent.get()) |middle| world.line(worlds[middle].getTranslation(), pole, faded(colors.second, 0xA0), 1);
            world.point(pole, 5, colors.second);
        }
    }
}

fn faded(color: u32, alpha: u8) u32 {
    return (color & 0xFFFFFF00) | alpha;
}

/// `models`, with `lock` held.
fn gather(m: *Marks, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) void {
    const now: [2]u64 = .{ view.generation(), m.picker.revision() };
    if (m.models_of) |was| if (std.mem.eql(u64, &was, &now)) return;
    m.models_of = null;
    m.models.clearRetainingCapacity();
    if (picks.len > 0) for (view.having(.from("Wraith.Skeleton")).slice()) |one| {
        const top = pose.topOf(scene, view, one);
        for (picks) |x| if (pose.topOf(scene, view, x.entity) == top) break m.models.append(m.a, one) catch return;
    };
    m.models_of = now;
}

fn drawBounds(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    if (m.picker.table == null) return;
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const picks = m.picker.all().slice();
    for (picks, 1..) |pick, n| {
        // Skip the active camera, as it can't see itself
        if (isIn(picks[n..], pick.entity) or Camera.isCamera(view, pick.entity)) continue;
        mark(d, world, scene, view, pick.entity, d.colors().accent, 1.5);
    }
}

/// A bone that's an entity, as Scene doesn't show those, picks what it's of.
fn pickOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) W.Pick {
    for (view.having(.from("Wraith.Skeleton")).slice()) |owner| {
        const skeleton = scene.components(W.Skeleton).read(view, owner) orelse continue;
        for (skeleton.bones.slice()) |b| if (b.entity.get() == entity) return .{ .entity = owner };
    }
    return .{ .entity = entity };
}

fn isIn(picks: []const W.Pick, entity: W.EntityId) bool {
    for (picks) |x| if (x.entity == entity) return true;
    return false;
}

/// The position of a bone of `entity`, or null if it doesn't exist.
fn boneOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId, id: W.PartId) ?math.Vec3d {
    const i = pose.indexOf(pose.bonesOf(scene, view, entity), id) orelse return null;
    const worlds = pose.worldsOf(scene, view, entity);
    return if (i < worlds.len) worlds[i].getTranslation() else null;
}

/// Draws what's under the mouse, and what's hovered in the tree.
fn drawUnder(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    if (m.picker.table == null) return;
    const picking = m.picking.load(.acquire);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    // Covers everything, so its parts come first and clicks don't reach the game
    const mouse = d.grabIn(1, .{}, .{ .x = 1e6, .y = 1e6 });
    const picks = m.picker.all().slice();
    const for_orbit = picking and m.for_orbit.load(.acquire);
    if (m.orbited(view)) |at| world.point(at, 5, d.colors().second);
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const colors = d.colors();
    if (m.lit) |one| if (one.part.get()) |id| if (boneOf(scene, view, one.entity, id)) |at| {
        world.point(at, 6, colors.text);
        if (world.project(at).get()) |to| m.names(d, scene, view, to, &.{.{ .pick = one }}, 0);
    };
    if (!mouse.hovered and !mouse.held and !mouse.released) {
        // The wheel's the camera's over a handle too
        m.overlap = false;
        return;
    }

    m.dots.clearRetainingCapacity();
    m.near.clearRetainingCapacity();
    if (!picking) {
        m.gather(scene, view, picks);
        if (m.has_bones.load(.acquire)) m.project(scene, view, world, mouse.at);
        if (m.has_ik.load(.acquire)) m.projectIk(scene, view, world, mouse.at);
    }
    const more = m.ctrl.load(.acquire) or m.api.input().mods().ctrl;
    const low = Vec2f.init(@min(mouse.from.x, mouse.at.x), @min(mouse.from.y, mouse.at.y));
    const size = Vec2f.init(@abs(mouse.from.x - mouse.at.x), @abs(mouse.from.y - mouse.at.y));
    if (!for_orbit and (mouse.held or mouse.released) and !mouse.pressed and @max(size.x, size.y) > dragged) {
        m.overlap = false;
        m.boxed(d, scene, view, world, low, size, mouse.released, more, picking);
        return;
    }

    m.sort();
    const chosen = m.choose();
    // A character under the mouse wins over bones next to them
    const one: W.Pick = if (chosen) |i| m.dots.items[i].spot.pick else entity: {
        if (!picking) return;
        const ray = world.ray(mouse.at);
        break :entity pickOf(scene, view, view.hit(ray, .from(&[_]wraith.skry.String{.from("Wraith.Character")})).get() orelse view.hit(ray, .empty).get() orelse return);
    };
    if (chosen) |i| {
        const x = &m.dots.items[i];
        d.circle(x.at, 6, colors.text, 0);
        if (m.near.items.len > most_named) m.names(d, scene, view, mouse.at, &.{x.spot}, 0) else {
            var all: [most_named]Spot = undefined;
            var at: usize = 0;
            for (m.near.items, 0..) |k, n| {
                all[n] = m.dots.items[k].spot;
                if (k == i) at = n;
            }
            m.names(d, scene, view, mouse.at, all[0..m.near.items.len], at);
        }
    } else if (!isIn(picks, one.entity)) mark(d, world, scene, view, one.entity, colors.second, 1.5);
    if (!mouse.released) return;
    m.ask(&.{one}, if (for_orbit) .orbited else if (more) .toggled else .one);
    m.asked_pole = if (chosen) |i| m.dots.items[i].spot.pole else false;
    if (picking and (for_orbit or !more)) m.setPicking(false);
}

/// The orbit point, in its world, if only that camera is selected.
pub fn orbited(m: *const Marks, view: W.SceneView) ?math.Vec3d {
    const picks = m.picker.all().slice();
    const c = m.freecam;
    if (picks.len != 1 or !c.orbits.load(.acquire) or c.activeNow(view) != picks[0].entity) return null;
    const pivot = c.pivotNow() orelse return null;
    return view.fromWraith(picks[0].entity, .{ .position = pivot.at, .rotation = .identity }).position;
}

/// Projects every bone that can be posed into `dots`, and the ones near the mouse into `near`.
fn project(m: *Marks, scene: W.Scene, view: W.SceneView, world: W.WorldDraw, mouse: Vec2f) void {
    for (m.models.items) |entity| {
        const bones = pose.bonesOf(scene, view, entity);
        const worlds = pose.worldsOf(scene, view, entity);
        if (bones.len != worlds.len) continue;
        for (bones, worlds) |*bone, at| {
            // What only follows another's isn't its own to pose
            if (bone.copies.get() != null) continue;
            m.dot(world, mouse, .{ .pick = .{ .entity = entity, .part = .from(bone.id) } }, at.getTranslation());
        }
    }
}

/// Projects every pole, and the targets that aren't at their tips, as clicking those works too.
fn projectIk(m: *Marks, scene: W.Scene, view: W.SceneView, world: W.WorldDraw, mouse: Vec2f) void {
    for (m.models.items) |entity| {
        const bones = pose.bonesOf(scene, view, entity);
        const worlds = pose.worldsOf(scene, view, entity);
        if (bones.len != worlds.len) continue;
        for (pose.chainsOf(scene, view, entity)) |*c| {
            if (!c.enabled or c.weight <= 0) continue;
            const tip = pose.indexOf(bones, c.tip) orelse continue;
            const pick: W.Pick = .{ .entity = entity, .part = .from(c.tip) };
            const base = pose.baseOf(worlds, c.space);
            const target = base.transformPoint(c.target);
            if (hasPole(c)) m.dot(world, mouse, .{ .pick = pick, .pole = true }, base.transformPoint(c.pole.get().?));
            const from = world.project(worlds[tip].getTranslation()).get();
            const to = world.project(target).get() orelse continue;
            if (from == null or std.math.hypot(to.x - from.?.x, to.y - from.?.y) > reach) m.dot(world, mouse, .{ .pick = pick }, target);
        }
    }
}

fn dot(m: *Marks, world: W.WorldDraw, mouse: Vec2f, spot: Spot, at: math.Vec3d) void {
    const to = world.project(at).get() orelse return;
    const away = std.math.hypot(to.x - mouse.x, to.y - mouse.y);
    if (away <= reach) m.near.append(m.a, @intCast(m.dots.items.len)) catch return;
    m.dots.append(m.a, .{ .spot = spot, .at = to, .away = away }) catch return;
}

/// Sorts the ones near the mouse, closest first.
fn sort(m: *Marks) void {
    std.mem.sort(u32, m.near.items, m.dots.items, struct {
        fn less(dots: []const Dot, x: u32, y: u32) bool {
            return dots[x].away < dots[y].away;
        }
    }.less);
}

/// The one near the mouse to use: the closest, or where the wheel moved to.
fn choose(m: *Marks) ?u32 {
    const near = m.near.items;
    m.overlap = near.len > 1 and near.len <= most_named;
    if (!m.overlap) {
        m.wheel = 0;
        m.stepped = null;
        return if (near.len > 0) near[0] else null;
    }
    var among: u64 = near.len;
    for (near) |i| among +%= std.hash.int(@backingInt(m.dots.items[i].spot.pick.part.get().?) ^ @intFromBool(m.dots.items[i].spot.pole));
    var at: usize = 0;
    if (m.stepped) |x| if (x.among == among) for (near, 0..) |i, n| {
        if (m.dots.items[i].spot.isSame(x.to)) at = n;
    };
    if (@abs(m.wheel) >= 1) {
        const by: isize = @trunc(m.wheel);
        m.wheel -= @floatFromInt(by);
        at = @intCast(@mod(@as(isize, @intCast(at)) + by, @as(isize, @intCast(near.len))));
        m.stepped = .{ .to = m.dots.items[near[at]].spot, .among = among };
    }
    return near[at];
}

/// A box being dragged. Selects the bones in it, or characters while `picking`.
fn boxed(m: *Marks, d: Ui.Draw, scene: W.Scene, view: W.SceneView, world: W.WorldDraw, at: Vec2f, size: Vec2f, done: bool, more: bool, picking: bool) void {
    const colors = d.colors();
    if (!done) {
        d.rect(at, size, faded(colors.accent, 0x20), 0, 0);
        d.rect(at, size, colors.accent, 0, 1);
    }
    m.asked_for.clearRetainingCapacity();
    if (!picking) {
        for (m.dots.items) |*x| if (!x.spot.pole and isInside(x.at, at, size)) {
            if (done) m.asked_for.append(m.a, x.spot.pick) catch return else d.circle(x.at, 4, colors.accent, 0);
        };
    } else for (view.having(.from("Wraith.Character")).slice()) |entity| {
        const middle = if (scene.components(W.Bounds).read(view, entity)) |box| box.min.add(box.max).scale(0.5) else if (scene.components(W.Transform).read(view, entity)) |x| x.position else continue;
        const to = world.project(middle).get() orelse continue;
        if (!isInside(to, at, size)) continue;
        if (done) m.asked_for.append(m.a, .{ .entity = entity }) catch return else mark(d, world, scene, view, entity, colors.second, 1.5);
    }
    if (!done) return;
    m.ask(null, if (more) .boxed_too else .boxed);
    if (picking and !more) m.setPicking(false);
}

fn isInside(x: Vec2f, at: Vec2f, size: Vec2f) bool {
    return x.x >= at.x and x.y >= at.y and x.x <= at.x + size.x and x.y <= at.y + size.y;
}

/// Sends `picks`, or what's already in `asked_for`.
fn ask(m: *Marks, picks: ?[]const W.Pick, how: Asked) void {
    if (picks) |all| {
        m.asked_for.clearRetainingCapacity();
        m.asked_for.appendSlice(m.a, all) catch return;
    }
    m.asked = how;
}

/// What `spots` are called, beside `at`, with which of them is meant.
fn names(_: *const Marks, d: Ui.Draw, scene: W.Scene, view: W.SceneView, at: Vec2f, spots: []const Spot, meant: usize) void {
    const colors = d.colors();
    const line = 18;
    const pad = 6;
    var wide: f32 = 0;
    for (spots) |one| wide = @max(wide, nameIn(d, scene, view, one, null, 0));
    const from = Vec2f.init(at.x + 16, at.y + 12);
    d.rect(from, .init(wide + 2 * pad, @as(f32, @floatFromInt(spots.len)) * line + pad), faded(colors.bg, 0xE0), 4, 0);
    for (spots, 0..) |one, i| {
        const y = from.y + pad / 2 + @as(f32, @floatFromInt(i)) * line;
        _ = nameIn(d, scene, view, one, .init(from.x + pad, y), if (i == meant) colors.accent else colors.soft);
    }
}

/// Draws the bone's name at `at`, if given, and returns its width. Says if it's the pole, and whose it is if it's on someone else.
fn nameIn(d: Ui.Draw, scene: W.Scene, view: W.SceneView, spot: Spot, at: ?Vec2f, color: u32) f32 {
    const one = spot.pick;
    const bones = pose.bonesOf(scene, view, one.entity);
    const i = pose.indexOf(bones, one.part.get() orelse return 0) orelse return 0;
    const style: Ui.TextStyle = .{ .color = color };
    var wide = d.measure(bones[i].name, style).x;
    if (at) |to| _ = d.text(to, bones[i].name, style);
    if (spot.pole) {
        if (at) |to| _ = d.text(.init(to.x + wide, to.y), .from("'s pole"), style);
        wide += d.measure(.from("'s pole"), style).x;
    }
    if (pose.topOf(scene, view, one.entity) == one.entity) return wide;
    const of = scene.components(W.Name).read(view, one.entity) orelse return wide;
    const beside: Ui.TextStyle = .{ .color = d.colors().dim };
    if (at) |to| _ = d.text(.init(to.x + wide + 8, to.y), of.text, beside);
    return wide + 8 + d.measure(of.text, beside).x;
}

/// Its box, or where it is if it has none, and its name.
fn mark(d: Ui.Draw, world: W.WorldDraw, scene: W.Scene, view: W.SceneView, entity: W.EntityId, color: u32, thickness: f32) void {
    const above: math.Vec3d = if (scene.components(W.Bounds).read(view, entity)) |box| above: {
        world.box(box.min, box.max, color, thickness);
        break :above .init((box.min.x + box.max.x) / 2, box.max.y, (box.min.z + box.max.z) / 2);
    } else if (scene.components(W.Transform).read(view, entity)) |at| above: {
        world.point(at.position, 4, color);
        break :above at.position;
    } else return;
    const to = world.project(above).get() orelse return;
    const name = scene.components(W.Name).read(view, entity) orelse return;
    const style: Ui.TextStyle = .{ .color = color, .glow = 4, .glowColor = 0x000000FF };
    const size = d.measure(name.text, style);
    _ = d.text(.{ .x = to.x - size.x / 2, .y = to.y - size.y - 6 }, name.text, style);
}

const testing = std.testing;

test "the nearest bone's meant, till the wheel goes to another by it" {
    var m: Marks = .{ .a = testing.allocator, .api = .none, .picker = .none, .freecam = undefined };
    defer m.dots.deinit(m.a);
    defer m.near.deinit(m.a);
    for ([_]f32{ 5, 1, 3 }, 1..) |away, id| {
        try m.near.append(m.a, @intCast(id - 1));
        try m.dots.append(m.a, .{ .spot = .{ .pick = .{ .entity = @fromBackingInt(1), .part = .from(@as(W.PartId, @fromBackingInt(id))) } }, .at = .zero, .away = away });
    }
    m.sort();
    try testing.expectEqual(1, m.choose());
    try testing.expect(m.step(1));
    try testing.expectEqual(2, m.choose());
    try testing.expectEqual(2, m.choose());
    // Another's nearer now, but they're the same ones
    m.dots.items[0].away = 0;
    m.sort();
    try testing.expectEqual(2, m.choose());
    // The wheel's the camera's with only one there
    m.near.items.len = 1;
    try testing.expectEqual(0, m.choose());
    try testing.expect(!m.step(1));
}
