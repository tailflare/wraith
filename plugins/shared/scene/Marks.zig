//! Shows the selection over the game and in a tool's picture. Click for the nearest bone, or drag a box.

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

/// The point the tool's camera orbits. Any thread.
circled: ?struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, view: W.SceneView) ?math.Vec3d } = null,

/// Time spent on marks and what's under the mouse.
marking: W.Scope,
hitting: W.Scope,

bones: W.WorldDrawing = .none,
bounds: W.WorldDrawing = .none,

ik: W.WorldDrawing = .none,
places: W.WorldDrawing = .none,

under: W.WorldDrawing = .none,

/// What can be clicked, like `W.ListOptions`.
unsafe: atomic.Value(W.ListUnsafe) = .init(.all),
not_drawn: atomic.Value(bool) = .init(true),

/// One of the tool's pictures. Its toggles also apply over the game. Tool's thread only.
live: W.LivePicture = .none,

on_game: atomic.Value(bool) = .init(false),

/// Bones can also be clicked over the game, which loses its mouse.
clicks_on_game: atomic.Value(bool) = .init(false),

/// Bones are shown, so can be clicked.
has_bones: atomic.Value(bool) = .init(true),

has_ik: atomic.Value(bool) = .init(true),

has_places: atomic.Value(bool) = .init(true),

/// The next click picks an entity.
picking: atomic.Value(bool) = .init(false),

/// Ctrl is down in the tool's window, as the game's input can't tell.
ctrl: atomic.Value(bool) = .init(false),

/// Shows the cursor over the game and takes the mouse and keyboard while picking. Tool's thread only.
mode: W.PushedMode = .none,

/// Guards everything below, as it's drawn and clicked on different threads.
lock: std.Io.Mutex = .init,

/// Gets the next click, until answered.
asker: ?Asker = null,

/// What the mouse asked for. The tool's thread does it.
asked: ?Asked = null,

asked_for: std.ArrayList(W.Pick) = .empty,

asked_pole: bool = false,

/// The selection's `changes` when a pole was clicked, as only the chain's tip is selected. Tool's thread only.
pole_of: ?u64 = null,

lit: ?W.Pick = null,

/// The selection's models and all attached, and the versions they're from.
models: std.ArrayList(W.EntityId) = .empty,

models_of: ?[2]u64 = null,

/// One model's selected bones. Reused by each draw.
parts: std.ArrayList(W.PartId) = .empty,

/// Drawn bones, or entities while picking. `near` indexes those by the mouse. Reused by each draw.
dots: std.ArrayList(Dot) = .empty,

near: std.ArrayList(u32) = .empty,

/// The spot the wheel moved to, until the spots or the mouse change.
stepped: ?struct { to: Spot, among: u64, at: Vec2f } = null,

/// Notches since the last draw, and whether there are spots to cycle through.
wheel: f32 = 0,

overlap: bool = false,

/// Draws in a row without the mouse.
without: u32 = 0,

const Asked = enum { one, toggled, boxed, boxed_too, answered };

/// Gets a click in place of the selection.
pub const Asker = struct {
    ctx: *anyopaque,

    /// Called on the tool's thread.
    answer: *const fn (ctx: *anyopaque, one: W.Pick) void,

    /// Only entities with all these can be clicked. Must last until answered or stopped.
    with: []const skry.String = &.{},
};

/// A bone, the pole of the chain that ends at it, or a `Place`.
const Spot = struct {
    pick: W.Pick,
    pole: bool = false,

    fn isSame(one: Spot, other: Spot) bool {
        return one.pole == other.pole and pose.isSame(one.pick, other.pick);
    }
};

const Dot = struct { spot: Spot, at: Vec2f, away: f32 };

/// From the mouse to a bone for a click, and the least drag for a box.
const reach = 10;

const dragged = 4;

/// More views than a frame draws.
const most_views = 8;

/// Rows by the mouse. With more bones, only the nearest counts and the wheel moves the camera.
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
    m.places = overlay.world(.{ .key = .from("places"), .label = .from("Places"), .icon = .from("map-pin"), .onGame = false }, .init(m, drawPlaces));
    m.under = overlay.world(.{ .key = .from("under"), .onGame = false }, .init(m, drawUnder));
}

pub fn close(m: *Marks) void {
    for ([_]*W.WorldDrawing{ &m.bones, &m.bounds, &m.ik, &m.places, &m.under }) |x| {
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

/// Unless the player turned them off.
pub fn showIn(m: *Marks, live: W.LivePicture) void {
    m.live = live;
    for ([_]W.WorldDrawing{ m.bones, m.bounds, m.ik, m.places, m.under }) |x| if (x.table != null) live.show(x, true);
}

/// Call when `live` closes. `other` is another open picture, or none.
pub fn leave(m: *Marks, live: W.LivePicture, other: W.LivePicture) void {
    if (m.live.self == live.self) m.live = other;
}

pub fn isOnGame(m: *const Marks, x: W.WorldDrawing) bool {
    return m.on_game.load(.acquire) and (m.live.table == null or m.live.isShown(x));
}

/// For a tool without a picture to toggle bones in.
pub fn showBones(m: *Marks, on: bool) void {
    m.has_bones.store(on, .release);
    m.has_ik.store(on, .release);
}

pub fn setPicking(m: *Marks, on: bool) void {
    m.start(on, null);
}

pub fn pickFor(m: *Marks, asker: Asker) void {
    m.start(true, asker);
}

fn start(m: *Marks, on: bool, asker: ?Asker) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asker = asker;
    m.picking.store(on, .release);
}

pub fn isSelecting(m: *Marks) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.picking.load(.acquire) and m.asker == null;
}

pub fn isFor(m: *Marks, ctx: *const anyopaque) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.asker != null and m.asker.?.ctx == ctx;
}

/// Call each frame on the tool's thread. True if a click changed the selection.
pub fn follow(m: *Marks, seen: bool) bool {
    const selected = m.answer() catch |err| blk: {
        std.log.warn("can't select it: {t}", .{err});
        break :blk false;
    };
    if (m.live.table != null) {
        if (m.bones.table != null) m.has_bones.store(m.live.isShown(m.bones), .release);
        if (m.ik.table != null) m.has_ik.store(m.live.isShown(m.ik), .release);
        if (m.places.table != null) m.has_places.store(m.live.isShown(m.places), .release);
    }
    const picking = m.picking.load(.acquire);
    for ([_]struct { W.WorldDrawing, bool }{ .{ m.bones, m.has_bones.load(.acquire) }, .{ m.ik, m.has_ik.load(.acquire) }, .{ m.places, m.has_places.load(.acquire) }, .{ m.bounds, true } }) |x| if (x[0].table != null) x[0].setOnGame(seen and x[1] and m.isOnGame(x[0]));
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

/// The chain whose pole was clicked, if only that's selected. Tool's thread only.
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

/// False if there aren't several spots.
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

/// Thin enough to see through. Selected bones are marked.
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
    for (picks) |one| if (one.part.get()) |id| if (partAt(scene, view, one.entity, id)) |at| world.point(at, 5, colors.accent);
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

/// Names each, with a line from what it's beside. The crosshair can pick any, so then all have a dot.
fn drawPlaces(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.marking.enter();
    defer m.marking.leave(in);
    const view = m.api.scene().view();
    if (view.table == null) return;
    defer view.drop();
    const colors = d.colors();
    const picks = m.selection.all();
    for (picks, 0..) |pick, n| {
        if (isIn(picks[0..n], pick.entity)) continue;
        for (view.places(pick.entity)) |*x| {
            const color = if (has(picks, .{ .entity = pick.entity, .part = .from(x.part) })) colors.accent else colors.second;
            if (view.whereIs(pick.entity, .{ .on = x.place.on, .part = x.place.part })) |base| world.line(base.position, x.at.position, faded(color, 0xA0), 1);
            world.point(x.at.position, 5, color);
            if (world.project(x.at.position)) |at| _ = d.text(.init(at.x + 9, at.y - 8), x.label.slice(), .{ .color = color });
        }
    }
    if (!m.isSelecting()) return;
    for (view.havingPlaces()) |entity| {
        if (isIn(picks, entity) or !m.takesPlacesOf(view, entity)) continue;
        for (view.places(entity)) |*x| world.point(x.at.position, 5, colors.second);
    }
}

/// Whether its places can be picked without selecting it. A character's can't, like its bones.
fn takesPlacesOf(m: *const Marks, view: W.SceneView, entity: W.EntityId) bool {
    return m.api.scene().components(W.Skeleton).read(view, entity) == null and m.takes(view, entity);
}

/// Valid until the next call. Call with `lock` held.
fn partsOf(m: *Marks, entity: W.EntityId, picks: []const W.Pick) []const W.PartId {
    m.parts.clearRetainingCapacity();
    for (picks) |one| if (one.entity == entity) if (one.part.get()) |id| m.parts.append(m.a, id) catch break;
    return m.parts.items;
}

fn faded(color: u32, alpha: u8) u32 {
    return (color & 0xFFFFFF00) | alpha;
}

/// Call with `lock` held.
fn gather(m: *Marks, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) void {
    const now: [2]u64 = .{ view.changes(), m.selection.changes() };
    if (m.models_of) |was| if (std.mem.eql(u64, &was, &now)) return;
    m.models_of = null;
    m.models.clearRetainingCapacity();
    if (picks.len > 0) for (view.having(W.Skeleton)) |one| {
        const top = pose.topOf(scene, view, one);
        for (picks) |x| if (pose.topOf(scene, view, x.entity) == top) break m.models.append(m.a, one) catch return;
    }
    m.models_of = now;
}

/// The last one is active, so it stands out.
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

/// The camera being drawn from can't see itself.
fn isSeenFrom(scene: W.Scene, view: W.SceneView, world: W.WorldDraw, entity: W.EntityId) bool {
    if (!pose.isCamera(view, entity)) return false;
    const at = scene.components(W.Transform).read(view, entity) orelse return true;
    return at.position.sub(world.eye()).length() < 0.25 * @as(f64, view.worldOf(entity).unitsPerMetre);
}

/// Fills `dots` and `near`: characters first, then things with bones. Call with `lock` held.
fn point(m: *Marks, scene: W.Scene, view: W.SceneView, ray: W.Ray, mouse: Vec2f, with: []const skry.String) void {
    const hits = view.hitNamed(ray, with);
    if (with.len == 0) {
        for (hits) |one| if (scene.components(W.Character).read(view, one) != null and m.takes(view, one)) m.pointed(one, mouse);
        for (hits) |one| if (scene.components(W.Skeleton).read(view, one) != null and m.takes(view, one)) m.pointed(one, mouse);
    }
    for (hits) |one| if (m.takes(view, one)) m.pointed(one, mouse);
    if (with.len > 0) return;
    // Picks a bone entity's owner, as Scene doesn't show bones
    for (view.having(W.Skeleton)) |owner| {
        const skeleton = scene.components(W.Skeleton).read(view, owner) orelse continue;
        for (skeleton.bones.slice()) |b| if (b.entity.get()) |bone| {
            for (m.dots.items) |*x| if (x.spot.pick.entity == bone) {
                x.spot.pick.entity = owner;
            }
        }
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

fn takes(m: *const Marks, view: W.SceneView, entity: W.EntityId) bool {
    return view.canList(entity, .{ .unsafe = m.unsafe.load(.acquire), .notDrawn = m.not_drawn.load(.acquire) });
}

/// Earlier calls rank nearer.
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

/// Where a bone or `Place` is.
fn partAt(scene: W.Scene, view: W.SceneView, entity: W.EntityId, id: W.PartId) ?math.Vec3d {
    const i = pose.indexOf(pose.bonesOf(scene, view, entity), id) orelse return (pose.placeOf(view, .{ .entity = entity, .part = .from(id) }) orelse return null).at.position;
    const worlds = pose.worldsOf(scene, view, entity);
    return if (i < worlds.len) worlds[i].getTranslation() else null;
}

fn drawUnder(m: *Marks, d: Ui.Draw, world: W.WorldDraw) void {
    const in = m.hitting.enter();
    defer m.hitting.leave(in);
    const picking = m.picking.load(.acquire);
    const scene = m.api.scene();
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    // Covers the view, so clicks don't reach the game. Smaller grabs come first
    const mouse = d.grabIn(1, .{}, .{ .x = 1e6, .y = 1e6 });
    const picks = m.selection.all();
    if (m.circled) |x| if (x.func(x.ctx, view)) |at| world.point(at, 5, d.colors().second);
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const asker = if (picking) m.asker else null;
    const colors = d.colors();
    if (m.lit) |one| if (one.part.get()) |id| if (partAt(scene, view, one.entity, id)) |at| {
        world.point(at, 6, colors.text);
        if (world.project(at)) |to| m.names(d, world, scene, view, to, &.{.{ .spot = .{ .pick = one }, .at = to, .away = 0 }}, &.{0}, 0);
    }
    if (!mouse.hovered and !mouse.held and !mouse.released) {
        // Views draw in turn and only one has the mouse. The wheel also moves the camera over a handle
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
        if (m.has_places.load(.acquire)) for (picks, 0..) |pick, n| {
            if (!isIn(picks[0..n], pick.entity)) m.projectPlaces(view, world, mouse.at, pick.entity);
        }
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
    if (picking and asker == null and m.has_places.load(.acquire)) for (view.havingPlaces()) |entity| {
        if (!m.takesPlacesOf(view, entity)) continue;
        const first = m.dots.items.len;
        m.projectPlaces(view, world, mouse.at, entity);
        // So they're picked before what's behind them
        for (m.dots.items[first..]) |*x| x.away -= reach;
    }
    m.sort();
    const chosen = m.choose(mouse.at, picking) orelse return;
    const spot = m.dots.items[m.near.items[chosen]].spot;
    const one = spot.pick;
    if (!picking) {
        d.circle(m.dots.items[m.near.items[chosen]].at, 6, colors.text, 0);
        // With too many, only name the nearest
        const named = if (m.overlap) m.near.items else m.near.items[0..1];
        m.names(d, world, scene, view, mouse.at, m.dots.items, named, chosen);
    } else {
        if (one.part.get() != null) d.circle(m.dots.items[m.near.items[chosen]].at, 6, colors.text, 0) else if (!isIn(picks, one.entity)) mark(d, world, scene, view, one.entity, colors.second, 1.5);
        if (m.overlap or one.part.get() != null) m.names(d, world, scene, view, mouse.at, m.dots.items, m.near.items, chosen);
    }
    if (!mouse.released) return;
    m.ask(&.{one}, if (asker != null) .answered else if (more) .toggled else .one);
    m.asked_pole = spot.pole;
    if (picking and (asker != null or !more)) m.picking.store(false, .release);
}

/// Fills `dots` with every bone that can be posed, and `near` with the closest.
fn project(m: *Marks, scene: W.Scene, view: W.SceneView, world: W.WorldDraw, mouse: Vec2f) void {
    for (m.models.items) |entity| {
        const bones = pose.bonesOf(scene, view, entity);
        const worlds = pose.worldsOf(scene, view, entity);
        if (bones.len != worlds.len) continue;
        for (bones, worlds) |*bone, at| {
            // A copying bone can't be posed
            if (bone.copies.get() != null) continue;
            m.dot(world, mouse, .{ .pick = .{ .entity = entity, .part = .from(bone.id) } }, at.getTranslation());
        }
    }
}

/// Adds poles, and targets away from their tips, as they can be clicked.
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

fn projectPlaces(m: *Marks, view: W.SceneView, world: W.WorldDraw, mouse: Vec2f, entity: W.EntityId) void {
    for (view.places(entity)) |*x| m.dot(world, mouse, .{ .pick = .{ .entity = entity, .part = .from(x.part) } }, x.at.position);
}

fn dot(m: *Marks, world: W.WorldDraw, mouse: Vec2f, spot: Spot, at: math.Vec3d) void {
    const to = world.project(at) orelse return;
    const away = std.math.hypot(to.x - mouse.x, to.y - mouse.y);
    if (away <= reach) m.near.append(m.a, @intCast(m.dots.items.len)) catch return;
    m.dots.append(m.a, .{ .spot = spot, .at = to, .away = away }) catch return;
}

fn sort(m: *Marks) void {
    std.mem.sort(u32, m.near.items, m.dots.items, struct {
        fn less(dots: []const Dot, x: u32, y: u32) bool {
            return dots[x].away < dots[y].away;
        }
    }.less);
}

/// The closest, or where the wheel moved to. With `scrolls`, the wheel never moves the camera while several are near.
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
    }
    if (@abs(m.wheel) >= 1) {
        const by: isize = @trunc(m.wheel);
        m.wheel -= @floatFromInt(by);
        at = @intCast(@mod(@as(isize, @intCast(at)) + by, @as(isize, @intCast(near.len))));
        m.stepped = .{ .to = m.dots.items[near[at]].spot, .among = among, .at = mouse };
    }
    return at;
}

/// Selects bones in the dragged box, or characters while `picking`.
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
        }
    } else for (view.having(W.Character)) |entity| {
        const middle = if (scene.components(W.Bounds).read(view, entity)) |box| box.min.add(box.max).scale(0.5) else if (scene.components(W.Transform).read(view, entity)) |x| x.position else continue;
        const to = world.project(middle) orelse continue;
        if (!isInside(to, at, size) or !m.takes(view, entity)) continue;
        if (done) m.asked_for.append(m.a, .{ .entity = entity }) catch return else mark(d, world, scene, view, entity, colors.second, 1.5);
    }
    if (!done) return;
    m.ask(null, if (more) .boxed_too else .boxed);
    if (picking and !more) m.picking.store(false, .release);
}

fn isInside(x: Vec2f, at: Vec2f, size: Vec2f) bool {
    return x.x >= at.x and x.y >= at.y and x.x <= at.x + size.x and x.y <= at.y + size.y;
}

/// Asks the tool's thread to pick `picks`, or `asked_for`.
fn ask(m: *Marks, picks: ?[]const W.Pick, how: Asked) void {
    if (picks) |all| {
        m.asked_for.clearRetainingCapacity();
        m.asked_for.appendSlice(m.a, all) catch return;
    }
    m.asked = how;
}

/// Names some `dots` beside `at`, marking `meant`. Scrolls to it if they don't fit, and says how many there are.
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

/// Goes on the left if there's no room on the right.
fn beside(mouse: Vec2f, size: Vec2f, all: Vec2f) Vec2f {
    const right = mouse.x + 16;
    return .init(if (right + size.x <= all.x) right else @max(mouse.x - 16 - size.x, 0), @max(@min(mouse.y + 12, all.y - size.y), 0));
}

/// Puts `meant` about in the middle.
fn firstShown(count: usize, meant: usize) usize {
    return @min(meant -| most_named / 2, count -| most_named);
}

/// Returns the width, and draws if `at` is set. Says if it's a pole, and who it belongs to if another entity.
fn nameIn(m: *const Marks, d: Ui.Draw, scene: W.Scene, view: W.SceneView, spot: Spot, at: ?Vec2f, color: u32) f32 {
    const one = spot.pick;
    const part = one.part.get() orelse {
        const name = scene.components(W.Name).read(view, one.entity);
        return besideIn(d, scene, view, if (scene.components(W.Parent).read(view, one.entity)) |x| x.entity else null, at, writeIn(d, at, if (name) |x| x.text.slice() else "Unnamed", color));
    };
    const bones = pose.bonesOf(scene, view, one.entity);
    const i = pose.indexOf(bones, part) orelse {
        const place = pose.placeOf(view, one) orelse return 0;
        return besideIn(d, scene, view, one.entity, at, writeIn(d, at, place.label.slice(), color));
    };
    const name = bones[i].name.slice();
    var wide = writeIn(d, at, m.api.aliases().of(W.BoneNames, name) orelse name, color);
    if (spot.pole) wide += writeIn(d, if (at) |to| .init(to.x + wide, to.y) else null, "'s pole", color);
    return besideIn(d, scene, view, if (pose.topOf(scene, view, one.entity) == one.entity) null else one.entity, at, wide);
}

/// Returns the width, and draws if `at` is set.
fn writeIn(d: Ui.Draw, at: ?Vec2f, text: []const u8, color: u32) f32 {
    if (at) |to| _ = d.text(to, text, .{ .color = color });
    return d.measure(text, .{ .color = color }).x;
}

/// Draws the owner's name `wide` past `at`. Returns the total width.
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
        // Another is nearer, but the spots are the same
        m.dots.items[0].away = 0;
        m.sort();
        try testing.expectEqual(2, chosen(&m, .init(1, 0), false));
        // With only one, the wheel moves the camera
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
        // When the spots change, the first is meant again
        m.near.items.len = 24;
        try testing.expectEqual(0, chosen(&m, .init(5, 0), true));
        // With too many, the wheel moves the camera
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
