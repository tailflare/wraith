//! What each actor is attached to: a face to its body, a weapon to its holder, a shot to its shooter. The game sets it after making the actor and can change it. The joint is worked out from positions.

const std = @import("std");
const wraith = @import("wraith");
const memory = @import("memory.zig");
const Places = @import("Places.zig");
const Skeletons = @import("Skeletons.zig");
const Relink = @import("granblue_relink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4 = @import("wraith_math").Wraith.Math.Mat4;
const Actor = Relink.Actor;
const Node = Relink.Node;

const Parents = @This();

scene: W.Scene = .none,
table: *?*Relink.ActorTable = undefined,
face: *Relink.ActorClass = undefined,
weapon: *Relink.ActorClass = undefined,
shot: *Relink.ActorClass = undefined,
map: Skry.Owned = .none,
ticking: Skry.Owned = .none,

/// For `all`, which changes during the game's update and is read after it.
lock: std.Io.Mutex = .init,

/// Actors that could be attached to another.
all: std.ArrayList(One) = .empty,

/// Changes to report after unlocking, as that calls back into this.
moved: std.ArrayList(Moved) = .empty,

const Moved = struct { entity: W.EntityId, is_new: bool = false, parent: bool = false, bones: bool = false };

/// How far a joint can be from the one it's on or copies.
pub const same = 1e-3;

/// How many times a face is checked for joints it copies, before assuming there are none.
const most_tries = 120;

const io = std.Io.Threaded.global_single_threaded.io();

const One = struct {
    actor: *Actor,

    /// False until it has a behavior, which says whether it can be attached.
    known: bool = false,

    /// What it was last seen under.
    over: ?*Actor = null,

    /// The joint it's attached to.
    joint: ?u32 = null,

    /// Which joint each of its own copies, or `none`, and the model this was computed for.
    copies: []u32 = &.{},
    of: ?[2][*]const Node = null,
    tries: u8 = 0,

    fn forget(x: *One) void {
        memory.allocator.free(x.copies);
        x.copies = &.{};
        x.of = null;
        x.tries = 0;
        x.joint = null;
    }
};

pub const none = std.math.maxInt(u32);

/// If anything it needs is missing, nothing is attached, and the log says why.
pub fn start(p: *Parents, given: W.Api) void {
    p.scene = given.scene();
    p.table = Relink.actorTable_find() orelse return;
    p.face = Relink.faceClass_find() orelse return;
    p.weapon = Relink.weaponClass_find() orelse return;
    p.shot = Relink.shotClass_find() orelse return;
    p.map = p.scene.components(W.Parent).map(.init(p, read), .none);
    p.ticking = given.phases().after(W.Update, .init(p, look));
}

/// Call once no more are made or freed.
pub fn stop(p: *Parents) void {
    for ([_]Skry.Owned{ p.ticking, p.map }) |x| if (x.table != null) x.drop();
    for (p.all.items) |*x| x.forget();
    p.all.deinit(memory.allocator);
    p.moved.deinit(memory.allocator);
    p.* = .{};
}

/// `actor` is in the scene.
pub fn add(p: *Parents, actor: *Actor) void {
    if (p.ticking.table == null) return;
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.all.append(memory.allocator, .{ .actor = actor }) catch {};
}

/// It's about to be freed.
pub fn remove(p: *Parents, actor: *Actor) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    var i: usize = 0;
    while (i < p.all.items.len) {
        const x = &p.all.items[i];
        // Its joints are gone
        if (x.over == actor) {
            x.forget();
            x.over = null;
        }
        if (x.actor == actor) {
            x.forget();
            _ = p.all.swapRemove(i);
        } else i += 1;
    }
}

/// Reports the ones that were attached, detached or moved to another bone.
fn look(p: *Parents) void {
    p.moved.clearRetainingCapacity();
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        p.lookAtAll() catch {};
    }
    const parents = p.scene.components(W.Parent);
    for (p.moved.items) |x| {
        if (x.is_new) _ = parents.add(x.entity, .{});
        if (x.parent) parents.reread(x.entity);
        if (x.bones) p.scene.components(W.Skeleton).reread(x.entity);
    }
}

fn lookAtAll(p: *Parents) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < p.all.items.len) {
        const x = &p.all.items[i];
        if (!x.known) {
            if (x.actor.behavior == null) {
                i += 1;
                continue;
            }
            if (p.linkOf(x.actor) == null) {
                _ = p.all.swapRemove(i);
                continue;
            }
        }
        i += 1;
        var moved: Moved = .{ .entity = p.entityOf(x.actor), .is_new = !x.known };
        const over = p.overOf(x.actor);
        if (over != x.over) {
            x.forget();
            x.over = over;
            moved.parent = true;
        }
        const was = x.joint;
        if (over) |to| if (isOf(x.actor, p.face)) {
            moved.bones = try copyOf(x, to);
        } else if (isOf(x.actor, p.weapon)) hold(x, to);
        if (x.joint != was) moved.parent = true;
        if (moved.is_new or moved.parent or moved.bones) try p.moved.append(memory.allocator, moved);
        x.known = true;
    }
}

/// Finds which joints a face copies, once it and its body have their models. True if that changed.
fn copyOf(x: *One, over: *Actor) error{OutOfMemory}!bool {
    const its = Skeletons.jointsOf(x.actor);
    const theirs = Skeletons.jointsOf(over);
    if (its.len == 0 or theirs.len == 0) return false;
    if (x.of) |of| if (of[0] == its.ptr and of[1] == theirs.ptr and x.copies.len == its.len) {
        if (x.joint != null or x.tries == most_tries) return false;
    } else x.forget();
    x.of = .{ its.ptr, theirs.ptr };
    x.tries += 1;
    if (x.copies.len != its.len) x.copies = try memory.allocator.alloc(u32, its.len);
    x.joint = copy(x.copies, its, theirs);
    return x.joint != null;
}

/// Finds which of `theirs` each of `its` copies. Returns the one most of the others are attached to.
fn copy(copies: []u32, its: []const Node, theirs: []const Node) ?u32 {
    for (copies, its) |*to, *joint| to.* = for (theirs, 0..) |*x, i| {
        if (numberOf(x) == numberOf(joint) and x.world.approxEql(joint.world, same)) break @intCast(i);
    } else none;
    var best: ?u32 = null;
    var most: usize = 0;
    for (copies) |one| {
        if (one == none or one == best) continue;
        var count: usize = 0;
        for (copies, its) |to, *joint| if (to == none) if (Skeletons.parentOf(its, joint)) |on| {
            if (copies[on] == one) count += 1;
        };
        if (count <= most) continue;
        most = count;
        best = one;
    }
    return best;
}

/// Its file names only use the low bits.
pub fn numberOf(joint: *const Node) u12 {
    return @truncate(@as(u16, @bitCast(joint.number)));
}

/// On whichever of `over`'s joints it's whole on. One on its way from one to another stays on the last.
fn hold(x: *One, over: *Actor) void {
    const at = (Places.nodeOf(x.actor) orelse return).world;
    const theirs = Skeletons.jointsOf(over);
    if (x.joint) |i| if (i < theirs.len and theirs[i].world.approxEql(at, same)) return;
    x.joint = wholeOn(at, theirs) orelse x.joint;
}

fn wholeOn(at: Mat4, theirs: []const Node) ?u32 {
    for (theirs, 0..) |*joint, i| if (joint.world.approxEql(at, same)) return @intCast(i);
    return null;
}

/// What `actor`'s joints copy, for as long as `lock` is held. Null for one that copies none.
pub fn copiesOf(p: *const Parents, actor: *const Actor, joints: []const Node) ?struct { over: *Actor, copies: []const u32 } {
    for (p.all.items) |*x| if (x.actor == actor) {
        const of = x.of orelse return null;
        if (x.joint == null or of[0] != joints.ptr or x.copies.len != joints.len) return null;
        return .{ .over = x.over orelse return null, .copies = x.copies };
    };
    return null;
}

fn entityOf(p: *const Parents, actor: *Actor) W.EntityId {
    return p.scene.fromHandle(.of(.{ .pointer = actor }));
}

fn read(p: *Parents, entity: W.EntityId, into: *W.Parent) bool {
    const handle = p.scene.fromId(entity).get() orelse return false;
    const actor: *Actor = switch (handle.get() orelse return false) {
        .pointer => |x| @ptrCast(@alignCast(x)),
        else => return false,
    };
    const over = p.overOf(actor) orelse return false;
    into.* = .{ .entity = p.entityOf(over) };
    const number = number: {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        const x = for (p.all.items) |*x| {
            if (x.actor == actor) break x;
        } else break :number null;
        const theirs = Skeletons.jointsOf(over);
        const i = x.joint orelse break :number null;
        break :number if (x.over == over and i < theirs.len) theirs[i].number else null;
    };
    const id = p.scene.components(W.Skeleton).addPart(into.entity, .of(.{ .number = @as(u16, @bitCast(number orelse return true)) }));
    // It may not be in the scene yet
    if (@backingInt(id) != 0) into.bone = .from(id);
    return true;
}

/// Null if it isn't attached, or the other is gone.
fn overOf(p: *const Parents, actor: *Actor) ?*Actor {
    const link = p.linkOf(actor) orelse return null;
    const table = p.table.* orelse return null;
    const over = actorIn(table, link) orelse return null;
    return if (over == actor) null else over;
}

fn isOf(actor: *const Actor, kind: *Relink.ActorClass) bool {
    const classed: *Relink.Classed = @ptrCast(@alignCast(actor.behavior orelse return false));
    var class: ?*Relink.ActorClass = classed.class();
    while (class) |x| : (class = x.base) if (x == kind) return true;
    return false;
}

/// Where it stores what it's attached to, or null if its kind never is.
fn linkOf(p: *const Parents, actor: *const Actor) ?*const Relink.ActorHandle {
    const behavior = actor.behavior orelse return null;
    const classed: *Relink.Classed = @ptrCast(@alignCast(behavior));
    var class: ?*Relink.ActorClass = classed.class();
    while (class) |x| : (class = x.base) {
        if (x == p.face) return &@as(*const Relink.Face, @ptrCast(@alignCast(behavior))).of;
        if (x == p.weapon) return &@as(*const Relink.Weapon, @ptrCast(@alignCast(behavior))).holder;
        if (x == p.shot) return &@as(*const Relink.Shot, @ptrCast(@alignCast(behavior))).shooter;
    }
    return null;
}

/// Checks like the game does: a freed one has a different stamp.
fn actorIn(table: *const Relink.ActorTable, handle: *const Relink.ActorHandle) ?*Actor {
    if (handle.index == 0) return null;
    const i = handle.index - 1;
    const actors: [*]const ?*Actor = @ptrCast(table.actors);
    const stamps: [*]const u64 = @ptrCast(table.stamps);
    return if (stamps[i] == handle.stamp and actors[i] == handle.actor) handle.actor else null;
}

test actorIn {
    var actor: Actor = undefined;
    var actors = [_]?*Actor{ null, &actor };
    var stamps = [_]u64{ 0, 7 };
    var table: Relink.ActorTable = undefined;
    table.actors = @ptrCast(&actors);
    table.stamps = @ptrCast(&stamps);
    var handle: Relink.ActorHandle = .{ .index = 2, .actor = &actor, .stamp = 7 };
    try std.testing.expectEqual(&actor, actorIn(&table, &handle).?);
    handle.stamp = 6;
    try std.testing.expectEqual(null, actorIn(&table, &handle));
    handle.index = 0;
    try std.testing.expectEqual(null, actorIn(&table, &handle));
}

test copy {
    const testing = std.testing;
    const at = struct {
        fn at(x: f32) Mat4 {
            return .translation(.init(x, 0, 0));
        }
    }.at;
    // A root, a neck and a head
    var theirs: [3]Node = @splat(std.mem.zeroes(Node));
    for (&theirs, 0..) |*x, i| {
        x.number = @intCast(i);
        x.world = at(@floatFromInt(i));
    }
    // All of them copied, then a jaw and two eyes on the head's, and one that only has the root's number
    var its: [7]Node = @splat(std.mem.zeroes(Node));
    for (&its, [_]i16{ 0, 1, 2, 50, 51, 52, 0 }, [_]f32{ 0, 1, 2, 2, 2, 2, 9 }) |*x, number, where| {
        x.number = number;
        x.world = at(where);
    }
    for ([_]usize{ 3, 4, 5 }) |i| its[i].parent = &its[2];
    its[6].parent = &its[0];
    var copies: [7]u32 = undefined;
    try testing.expectEqual(2, copy(&copies, &its, &theirs));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, none, none, none, none }, &copies);
    try testing.expectEqual(1, wholeOn(at(1), &theirs));
    try testing.expectEqual(null, wholeOn(at(1.5), &theirs));
}
