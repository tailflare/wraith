//! Shows the selection over the game and in a tool's picture of it. Click for the nearest bone, or drag a box.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Vec2f = math.Vec2f;
const mark = @import("shared_builtin").mark;
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Marks = @This();

a: std.mem.Allocator,
api: W.Api,

selection: W.Selection,

/// What a camera of the tool's own circles, if it has one. Any thread.
circled: ?struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, view: W.SceneView) ?math.Vec3d } = null,

/// Times drawing them, and finding what's under the mouse.
marking: W.Scope,
hitting: W.Scope,

bones: W.WorldDrawing = .none,
bounds: W.WorldDrawing = .none,

/// Each chain's target and pole.
ik: W.WorldDrawing = .none,

/// Under the mouse while picking.
under: W.WorldDrawing = .none,

/// One of the tool's pictures, whose toggles also apply over the game. None without one. Tool's thread only.
live: W.LivePicture = .none,

/// It's over the game too.
on_game: atomic.Value(bool) = .init(false),

/// Bones and IK are clicked over the game too, which needs its mouse.
clicks_on_game: atomic.Value(bool) = .init(false),

/// The bones are shown, so they're clicked.
has_bones: atomic.Value(bool) = .init(true),

has_ik: atomic.Value(bool) = .init(true),

/// The next click picks who's there rather than a bone.
picking: atomic.Value(bool) = .init(false),

/// Ctrl's down in the tool's window, which the game's input doesn't hear of.
ctrl: atomic.Value(bool) = .init(false),

/// Shows the cursor over the game and takes the mouse and keyboard while picking. Tool's thread only.
mode: W.PushedMode = .none,

/// Guards everything below, as it's drawn and clicked on different threads.
lock: std.Io.Mutex = .init,

/// Who the next click is for, if it isn't to select. Till it's been answered.
asker: ?Asker = null,

/// What was asked for with the mouse since the last frame, which the tool's thread picks.
asked: ?Asked = null,

asked_for: std.ArrayList(W.Pick) = .empty,

/// It was the pole that was clicked.
asked_pole: bool = false,

/// The `changes` of the selection that's for the pole of the chain ending there. Tool's thread only.
pole_of: ?u64 = null,

/// What the mouse is on in the bones' tree.
lit: ?W.Pick = null,

/// The models of the selection and everything attached, with the scene and selection versions they're from.
models: std.ArrayList(W.EntityId) = .empty,

models_of: ?[2]u64 = null,

/// Bones of one model, for one draw.
parts: std.ArrayList(W.PartId) = .empty,

/// Where the bones are drawn, or the entities under the mouse while picking, for one draw, and which of them are by the mouse.
dots: std.ArrayList(Dot) = .empty,

near: std.ArrayList(u32) = .empty,

/// Which one near the mouse the wheel moved to, as long as they're the same ones or the mouse stays there.
stepped: ?struct { to: Spot, among: u64, at: Vec2f } = null,

/// Wheel notches since the last draw, and whether several things are there to cycle through.
wheel: f32 = 0,

overlap: bool = false,

/// Draws in a row where the mouse wasn't in that view.
without: u32 = 0,

const Asked = enum { one, toggled, boxed, boxed_too, answered };

/// Who a click is for, in place of the selection.
pub const Asker = struct {
    ctx: *anyopaque,

    /// Gets it on the tool's thread.
    answer: *const fn (ctx: *anyopaque, one: W.Pick) void,

    /// Only entities with all these components can be clicked, by name. Used until it's answered or stopped.
    with: []const skry.String = &.{},
};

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

/// More than are drawn in one frame.
const most_views = 8;

/// The rows of the list by the mouse. With more bones than these there, only the nearest is meant, and the wheel is the camera's.
const most_named = 12;

const io = @import("shared_builtin").io;

pub fn init(a: std.mem.Allocator, api: W.Api) Marks {
    return .{ .a = a, .api = api, .selection = api.scene().selection(), .marking = api.scope("Marking"), .hitting = api.scope("Picking") };
}

pub fn open(m: *Marks) void {
    const overlay = m.api.overlay();
    m.bones = overlay.world(.{ .key = .from("bones"), .label = .from("Bones"), .icon = .from("bone"), .onGame = false }, .init(m, drawBones));
    m.bounds = overlay.world(.{ .key = .from("bounds"), .label = .from("Bounds"), .icon = .from("box"), .onGame = false }, .init(m, drawBounds));
    m.ik = overlay.world(.{ .key = .from("ik"), .label = .from("IK"), .icon = .from("waypoints"), .onGame = false }, .init(m, drawIk));
    m.under = overlay.world(.{ .key = .from("under"), .onGame = false }, .init(m, drawUnder));
}

pub fn close(m: *Marks) void {
    for ([_]*W.WorldDrawing{ &m.bones, &m.bounds, &m.ik, &m.under }) |x| {
        x.drop();
        x.* = .none;
    }
    m.mode.drop();
    m.mode = .none;
    m.asked_for.deinit(m.a);
    m.models.deinit(m.a);
    m.parts.deinit(m.a);
    m.dots.deinit(m.a);
    m.near.deinit(m.a);
}

/// In the picture, unless the player's ticked them off.
pub fn showIn(m: *Marks, live: W.LivePicture) void {
    m.live = live;
    for ([_]W.WorldDrawing{ m.bones, m.bounds, m.ik, m.under }) |x| if (x.table != null) live.show(x, true);
}

/// `live` is closing, with `other` still there, or none.
pub fn leave(m: *Marks, live: W.LivePicture, other: W.LivePicture) void {
    if (m.live.self == live.self) m.live = other;
}

/// Whether one of the tool's is shown over the game.
pub fn isOnGame(m: *const Marks, x: W.WorldDrawing) bool {
    return m.on_game.load(.acquire) and (m.live.table == null or m.live.isShown(x));
}

/// For a tool with no picture to choose it in.
pub fn showBones(m: *Marks, on: bool) void {
    m.has_bones.store(on, .release);
    m.has_ik.store(on, .release);
}

/// The next click selects.
pub fn setPicking(m: *Marks, on: bool) void {
    m.start(on, null);
}

/// The next click is for `asker`.
pub fn pickFor(m: *Marks, asker: Asker) void {
    m.start(true, asker);
}

fn start(m: *Marks, on: bool, asker: ?Asker) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asker = asker;
    m.picking.store(on, .release);
}

/// Whether the next click selects.
pub fn isSelecting(m: *Marks) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.picking.load(.acquire) and m.asker == null;
}

/// Whether the next click is for `ctx`.
pub fn isFor(m: *Marks, ctx: *const anyopaque) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.asker != null and m.asker.?.ctx == ctx;
}

/// Each frame, on the tool's thread. None are over the game while it isn't `seen`. True if a click changed the selection.
pub fn follow(m: *Marks, seen: bool) bool {
    const selected = m.answer() catch |err| blk: {
        std.log.warn("can't select it: {t}", .{err});
        break :blk false;
    };
    if (m.live.table != null) {
        if (m.bones.table != null) m.has_bones.store(m.live.isShown(m.bones), .release);
        if (m.ik.table != null) m.has_ik.store(m.live.isShown(m.ik), .release);
    }
    const picking = m.picking.load(.acquire);
    for ([_]struct { W.WorldDrawing, bool }{ .{ m.bones, m.has_bones.load(.acquire) }, .{ m.ik, m.has_ik.load(.acquire) }, .{ m.bounds, true } }) |x| if (x[0].table != null) x[0].setOnGame(seen and x[1] and m.isOnGame(x[0]));
    if (m.under.table != null) m.under.setOnGame(picking or (seen and (m.clicks_on_game.load(.acquire) or (m.on_game.load(.acquire) and m.isLit()))));
    m.takeInput(picking);
    return selected;
}

fn takeInput(m: *Marks, picking: bool) void {
    if (picking == (m.mode.table != null)) return;
    if (picking) {
        m.mode = m.api.input().pushMode(.{ .takes = .{ .mouse = true, .keyboard = true }, .cursor = true }, .init(m, modeChanged), .init(m, pressed));
        return;
    }
    m.mode.drop();
    m.mode = .none;
}

/// Does what was asked for with the mouse. True if that changed the selection.
fn answer(m: *Marks) !bool {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(m.a);
    var is_pole = false;
    var asker: ?Asker = null;
    const asked = blk: {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        const asked = m.asked orelse return false;
        m.asked = null;
        if (asked == .answered) {
            asker = m.asker;
            m.asker = null;
        }
        is_pole = m.asked_pole;
        if (asked == .boxed_too) try picks.appendSlice(m.a, m.selection.all());
        for (m.asked_for.items) |one| if (!has(picks.items, one)) try picks.append(m.a, one);
        break :blk asked;
    };
    if (picks.items.len == 0) return false;
    if (asked == .answered) {
        if (asker) |x| x.answer(x.ctx, picks.items[0]);
        return false;
    }
    if (asked == .toggled) m.selection.toggle(picks.items[0]) else m.selection.set(@as([]const W.Pick, picks.items));
    m.pole_of = if (is_pole and asked == .one) m.selection.changes() else null;
    return true;
}

/// The chain whose pole was clicked, if nothing else is. Tool's thread only.
pub fn poleOf(m: *const Marks, scene: W.Scene, view: W.SceneView) ?struct { entity: W.EntityId, chain: W.IkChain } {
    if (m.pole_of == null or m.pole_of != m.selection.changes()) return null;
    const picks = m.selection.all();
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

fn isLit(m: *Marks) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.lit != null;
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
    switch (e.what.get() orelse return) {
        .press => |x| if (x.get()) |control| if (control == .key and control.key == .escape) m.setPicking(false),
        .axis => |x| if (x.control.get()) |control| if (control == .mouseAxis and control.mouseAxis == .wheelY) {
            _ = m.step(-x.value);
        },
        else => {},
    }
}

pub fn setOnGame(m: *Marks, on: bool) void {
    m.on_game.store(on, .release);
}

/// Draws the bones of the selected entities, thin enough to see through, with selected ones marked.
fn drawBones(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.marking.enter();
    defer m.marking.leave(in);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const colors = d.colors();
    const picks = m.selection.all();
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.gather(scene, view, picks);
        for (m.models.items) |one| world.skeleton(pose.bonesOf(scene, view, one), pose.worldsOf(scene, view, one), .{ .color = faded(colors.text, 0x70), .thickness = 1, .joints = 1.5, .picked = .from(m.partsOf(one, picks)), .pickedColor = faded(colors.accent, 0xB0) });
    }
    for (picks) |one| if (one.part.get()) |id| if (boneOf(scene, view, one.entity, id)) |at| world.point(at, 5, colors.accent);
}

/// Draws each chain's target, with a line from its tip if out of reach, and its pole, with a line from the bend.
fn drawIk(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.marking.enter();
    defer m.marking.leave(in);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const colors = d.colors();
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.gather(scene, view, m.selection.all());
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
            if (world.project(target)) |at| d.circle(at, 8, colors.accent, 1.5);
            if (!hasPole(c)) continue;
            const pole = base.transformPoint(c.pole.get().?);
            if (bones[tip].parent.get()) |middle| world.line(worlds[middle].getTranslation(), pole, faded(colors.second, 0xA0), 1);
            world.point(pole, 5, colors.second);
        }
    }
}

/// The bones of `entity` that are picked, until the next call. With `lock` held.
fn partsOf(m: *Marks, entity: W.EntityId, picks: []const W.Pick) []const W.PartId {
    m.parts.clearRetainingCapacity();
    for (picks) |one| if (one.entity == entity) if (one.part.get()) |id| m.parts.append(m.a, id) catch break;
    return m.parts.items;
}

fn faded(color: u32, alpha: u8) u32 {
    return (color & 0xFFFFFF00) | alpha;
}

/// `models`, with `lock` held.
fn gather(m: *Marks, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) void {
    const now: [2]u64 = .{ view.changes(), m.selection.changes() };
    if (m.models_of) |was| if (std.mem.eql(u64, &was, &now)) return;
    m.models_of = null;
    m.models.clearRetainingCapacity();
    if (picks.len > 0) for (view.having(W.Skeleton)) |one| {
        const top = pose.topOf(scene, view, one);
        for (picks) |x| if (pose.topOf(scene, view, x.entity) == top) break m.models.append(m.a, one) catch return;
    };
    m.models_of = now;
}

/// The last one's the active one, so stands out.
fn drawBounds(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.marking.enter();
    defer m.marking.leave(in);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    const picks = m.selection.all();
    for (picks, 1..) |pick, n| {
        if (isIn(picks[n..], pick.entity) or isSeenFrom(scene, view, world, pick.entity)) continue;
        mark(d, world, scene, view, pick.entity, d.colors().accent, if (n == picks.len) 2 else 1);
    }
}

/// Whether it's the camera this is drawn from, which can't see itself.
fn isSeenFrom(scene: W.Scene, view: W.SceneView, world: W.WorldDraw, entity: W.EntityId) bool {
    if (!pose.isCamera(view, entity)) return false;
    const at = scene.components(W.Transform).read(view, entity) orelse return true;
    return at.position.sub(world.eye()).length() < 0.25 * @as(f64, view.worldOf(entity).unitsPerMetre);
}

/// Puts what's under the mouse into `dots` and `near`: characters, then what has bones, then the rest. With `lock` held.
fn point(m: *Marks, scene: W.Scene, view: W.SceneView, ray: W.Ray, mouse: Vec2f, with: []const skry.String) void {
    const hits = view.hitNamed(ray, with);
    if (with.len == 0) {
        for (hits) |one| if (scene.components(W.Character).read(view, one) != null) m.pointed(one, mouse);
        for (hits) |one| if (scene.components(W.Skeleton).read(view, one) != null) m.pointed(one, mouse);
    }
    for (hits) |one| m.pointed(one, mouse);
    if (with.len > 0) return;
    // A bone that's an entity picks what it's of, as Scene doesn't show those
    for (view.having(W.Skeleton)) |owner| {
        const skeleton = scene.components(W.Skeleton).read(view, owner) orelse continue;
        for (skeleton.bones.slice()) |b| if (b.entity.get()) |bone| {
            for (m.dots.items) |*x| if (x.spot.pick.entity == bone) {
                x.spot.pick.entity = owner;
            };
        };
    }
    var n: usize = 0;
    for (m.dots.items) |x| {
        if (for (m.dots.items[0..n]) |y| {
            if (y.spot.isSame(x.spot)) break true;
        } else false) continue;
        m.dots.items[n] = x;
        n += 1;
    }
    m.dots.items.len = n;
    m.near.items.len = n;
}

/// In the order they're given.
fn pointed(m: *Marks, entity: W.EntityId, mouse: Vec2f) void {
    const i: u32 = @intCast(m.dots.items.len);
    m.dots.ensureUnusedCapacity(m.a, 1) catch return;
    m.near.append(m.a, i) catch return;
    m.dots.appendAssumeCapacity(.{ .spot = .{ .pick = .{ .entity = entity } }, .at = mouse, .away = @floatFromInt(i) });
}

fn isIn(picks: []const W.Pick, entity: W.EntityId) bool {
    for (picks) |x| if (x.entity == entity) return true;
    return false;
}

/// The position of a bone of `entity`.
fn boneOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId, id: W.PartId) ?math.Vec3d {
    const i = pose.indexOf(pose.bonesOf(scene, view, entity), id) orelse return null;
    const worlds = pose.worldsOf(scene, view, entity);
    return if (i < worlds.len) worlds[i].getTranslation() else null;
}

/// Draws what's under the mouse, and what's hovered in the tree.
fn drawUnder(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.hitting.enter();
    defer m.hitting.leave(in);
    const picking = m.picking.load(.acquire);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    // Covers everything, so its parts come first and clicks don't reach the game
    const mouse = d.grabIn(1, .{}, .{ .x = 1e6, .y = 1e6 });
    const picks = m.selection.all();
    if (m.circled) |x| if (x.func(x.ctx, view)) |at| world.point(at, 5, d.colors().second);
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const asker = if (picking) m.asker else null;
    const colors = d.colors();
    if (m.lit) |one| if (one.part.get()) |id| if (boneOf(scene, view, one.entity, id)) |at| {
        world.point(at, 6, colors.text);
        if (world.project(at)) |to| m.names(d, world, scene, view, to, &.{.{ .spot = .{ .pick = one }, .at = to, .away = 0 }}, &.{0}, 0);
    };
    if (!mouse.hovered and !mouse.held and !mouse.released) {
        // Each view draws in turn, and only one of them has the mouse. The wheel's the camera's over a handle too
        m.without +|= 1;
        if (m.without > most_views) m.overlap = false;
        return;
    }
    m.without = 0;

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
    if (asker == null and (mouse.held or mouse.released) and !mouse.pressed and @max(size.x, size.y) > dragged) {
        m.overlap = false;
        m.boxed(d, scene, view, world, low, size, mouse.released, more, picking);
        return;
    }

    if (picking) m.point(scene, view, world.ray(mouse.at), mouse.at, if (asker) |x| x.with else &.{});
    m.sort();
    const chosen = m.choose(mouse.at, picking) orelse return;
    const spot = m.dots.items[m.near.items[chosen]].spot;
    const one = spot.pick;
    if (!picking) {
        d.circle(m.dots.items[m.near.items[chosen]].at, 6, colors.text, 0);
        // Only the nearest's meant among too many
        const named = if (m.overlap) m.near.items else m.near.items[0..1];
        m.names(d, world, scene, view, mouse.at, m.dots.items, named, chosen);
    } else {
        if (!isIn(picks, one.entity)) mark(d, world, scene, view, one.entity, colors.second, 1.5);
        if (m.overlap) m.names(d, world, scene, view, mouse.at, m.dots.items, m.near.items, chosen);
    }
    if (!mouse.released) return;
    m.ask(&.{one}, if (asker != null) .answered else if (more) .toggled else .one);
    m.asked_pole = spot.pole;
    if (picking and (asker != null or !more)) m.picking.store(false, .release);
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
            const from = world.project(worlds[tip].getTranslation());
            const to = world.project(target) orelse continue;
            if (from == null or std.math.hypot(to.x - from.?.x, to.y - from.?.y) > reach) m.dot(world, mouse, .{ .pick = pick }, target);
        }
    }
}

fn dot(m: *Marks, world: W.WorldDraw, mouse: Vec2f, spot: Spot, at: math.Vec3d) void {
    const to = world.project(at) orelse return;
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

/// Which of `near` to use: the closest, or where the wheel moved to. The wheel's never the camera's with several there if `scrolls`.
fn choose(m: *Marks, mouse: Vec2f, scrolls: bool) ?usize {
    const near = m.near.items;
    m.overlap = near.len > 1 and (scrolls or near.len <= most_named);
    if (!m.overlap) {
        m.wheel = 0;
        m.stepped = null;
        return if (near.len > 0) 0 else null;
    }
    var among: u64 = near.len;
    for (near) |i| {
        const spot = m.dots.items[i].spot;
        among +%= std.hash.int(std.hash.int(@backingInt(spot.pick.entity)) ^ (if (spot.pick.part.get()) |id| @backingInt(id) else 0) ^ @intFromBool(spot.pole));
    }
    var at: usize = 0;
    if (m.stepped) |x| if (x.among == among or (x.at.x == mouse.x and x.at.y == mouse.y)) for (near, 0..) |i, n| {
        if (m.dots.items[i].spot.isSame(x.to)) at = n;
    };
    if (@abs(m.wheel) >= 1) {
        const by: isize = @trunc(m.wheel);
        m.wheel -= @floatFromInt(by);
        at = @intCast(@mod(@as(isize, @intCast(at)) + by, @as(isize, @intCast(near.len))));
        m.stepped = .{ .to = m.dots.items[near[at]].spot, .among = among, .at = mouse };
    }
    return at;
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
    } else for (view.having(W.Character)) |entity| {
        const middle = if (scene.components(W.Bounds).read(view, entity)) |box| box.min.add(box.max).scale(0.5) else if (scene.components(W.Transform).read(view, entity)) |x| x.position else continue;
        const to = world.project(middle) orelse continue;
        if (!isInside(to, at, size)) continue;
        if (done) m.asked_for.append(m.a, .{ .entity = entity }) catch return else mark(d, world, scene, view, entity, colors.second, 1.5);
    }
    if (!done) return;
    m.ask(null, if (more) .boxed_too else .boxed);
    if (picking and !more) m.picking.store(false, .release);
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

/// What those of `dots` are called, beside `at`, with which of them is meant. Scrolls to that one, and says how many there are, if they don't all fit.
fn names(m: *const Marks, d: Ui.Draw, world: W.WorldDraw, scene: W.Scene, view: W.SceneView, at: Vec2f, dots: []const Dot, which: []const u32, meant: usize) void {
    const colors = d.colors();
    const line = 18;
    const pad = 6;
    const first = firstShown(which.len, meant);
    const shown = which[first..@min(first + most_named, which.len)];
    var buffer: [48]u8 = undefined;
    const count: []const u8 = if (shown.len < which.len) std.fmt.bufPrint(&buffer, "{d} of {d}", .{ meant + 1, which.len }) catch unreachable else "";
    var wide = d.measure(count, .{}).x;
    for (shown) |i| wide = @max(wide, m.nameIn(d, scene, view, dots[i].spot, null, 0));
    const size = Vec2f.init(wide + 2 * pad, @as(f32, @floatFromInt(shown.len + @intFromBool(count.len > 0))) * line + pad);
    const from = beside(at, size, world.size());
    d.rect(from, size, faded(colors.bg, 0xE0), 4, 0);
    var y = from.y + pad / 2;
    for (shown, first..) |i, n| {
        _ = m.nameIn(d, scene, view, dots[i].spot, .init(from.x + pad, y), if (n == meant) colors.accent else colors.soft);
        y += line;
    }
    if (count.len > 0) _ = d.text(.init(from.x + pad, y), count, .{ .color = colors.dim });
}

/// Where a box of `size` goes by the mouse, inside `all`: on its left if there's no room on its right.
fn beside(mouse: Vec2f, size: Vec2f, all: Vec2f) Vec2f {
    const right = mouse.x + 16;
    return .init(if (right + size.x <= all.x) right else @max(mouse.x - 16 - size.x, 0), @max(@min(mouse.y + 12, all.y - size.y), 0));
}

/// The first row to show so `meant` is about in the middle.
fn firstShown(count: usize, meant: usize) usize {
    return @min(meant -| most_named / 2, count -| most_named);
}

/// Draws the name of the bone, or its alias, or of the entity at `at`, if given, and returns its width. Says if it's the pole, and whose it is if it's on something else.
fn nameIn(m: *const Marks, d: Ui.Draw, scene: W.Scene, view: W.SceneView, spot: Spot, at: ?Vec2f, color: u32) f32 {
    const one = spot.pick;
    const part = one.part.get() orelse {
        const name = scene.components(W.Name).read(view, one.entity);
        return besideIn(d, scene, view, if (scene.components(W.Parent).read(view, one.entity)) |x| x.entity else null, at, writeIn(d, at, if (name) |x| x.text.slice() else "Unnamed", color));
    };
    const bones = pose.bonesOf(scene, view, one.entity);
    const i = pose.indexOf(bones, part) orelse return 0;
    const name = bones[i].name.slice();
    var wide = writeIn(d, at, m.api.aliases().of(W.BoneNames, name) orelse name, color);
    if (spot.pole) wide += writeIn(d, if (at) |to| .init(to.x + wide, to.y) else null, "'s pole", color);
    return besideIn(d, scene, view, if (pose.topOf(scene, view, one.entity) == one.entity) null else one.entity, at, wide);
}

/// Draws `text` at `at`, if given, and returns its width.
fn writeIn(d: Ui.Draw, at: ?Vec2f, text: []const u8, color: u32) f32 {
    if (at) |to| _ = d.text(to, text, .{ .color = color });
    return d.measure(text, .{ .color = color }).x;
}

/// Draws whose it is after its name, `wide` along, if it's anyone's, and returns the width of both.
fn besideIn(d: Ui.Draw, scene: W.Scene, view: W.SceneView, whose: ?W.EntityId, at: ?Vec2f, wide: f32) f32 {
    const of = scene.components(W.Name).read(view, whose orelse return wide) orelse return wide;
    const style: Ui.TextStyle = .{ .color = d.colors().dim };
    if (at) |to| _ = d.text(.init(to.x + wide + 8, to.y), of.text.slice(), style);
    return wide + 8 + d.measure(of.text.slice(), style).x;
}

const tests = struct {
    const testing = std.testing;

    fn chosen(m: *Marks, mouse: Vec2f, scrolls: bool) ?u32 {
        return m.near.items[m.choose(mouse, scrolls) orelse return null];
    }

    test "the nearest bone's meant, till the wheel goes to another by it" {
        var m: Marks = .{ .a = testing.allocator, .api = .none, .selection = .none, .marking = .none, .hitting = .none };
        defer m.dots.deinit(m.a);
        defer m.near.deinit(m.a);
        for ([_]f32{ 5, 1, 3 }, 1..) |away, id| {
            try m.near.append(m.a, @intCast(id - 1));
            try m.dots.append(m.a, .{ .spot = .{ .pick = .{ .entity = @fromBackingInt(1), .part = .from(@as(W.PartId, @fromBackingInt(id))) } }, .at = .zero, .away = away });
        }
        m.sort();
        try testing.expectEqual(1, chosen(&m, .zero, false));
        try testing.expect(m.step(1));
        try testing.expectEqual(2, chosen(&m, .zero, false));
        try testing.expectEqual(2, chosen(&m, .zero, false));
        // Another's nearer now, but they're the same ones
        m.dots.items[0].away = 0;
        m.sort();
        try testing.expectEqual(2, chosen(&m, .init(1, 0), false));
        // The wheel's the camera's with only one there
        m.near.items.len = 1;
        try testing.expectEqual(0, chosen(&m, .zero, false));
        try testing.expect(!m.step(1));
    }

    test "the wheel goes through all that's under the mouse while picking, and it stays there as others come and go" {
        var m: Marks = .{ .a = testing.allocator, .api = .none, .selection = .none, .marking = .none, .hitting = .none };
        defer m.dots.deinit(m.a);
        defer m.near.deinit(m.a);
        for (1..31) |id| m.pointed(@fromBackingInt(@intCast(id)), .zero);
        try testing.expectEqual(0, chosen(&m, .zero, true));
        try testing.expect(m.step(20));
        try testing.expectEqual(20, chosen(&m, .zero, true));
        m.near.items.len = 25;
        try testing.expectEqual(20, chosen(&m, .zero, true));
        // The first's meant again once the mouse moves to where others are
        m.near.items.len = 24;
        try testing.expectEqual(0, chosen(&m, .init(5, 0), true));
        // Too many bones are the camera's
        _ = chosen(&m, .zero, false);
        try testing.expect(!m.step(1));
    }

    test "the list stays inside, beside the mouse" {
        const all: Vec2f = .init(100, 100);
        try testing.expectEqual(Vec2f.init(26, 22), beside(.init(10, 10), .init(30, 40), all));
        try testing.expectEqual(Vec2f.init(44, 60), beside(.init(90, 90), .init(30, 40), all));
    }

    test "the list scrolls to the one that's meant" {
        try testing.expectEqual(0, firstShown(3, 2));
        try testing.expectEqual(0, firstShown(30, 2));
        try testing.expectEqual(9, firstShown(30, 15));
        try testing.expectEqual(18, firstShown(30, 29));
    }
};

test {
    _ = tests;
}
