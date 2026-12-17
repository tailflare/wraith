//! Each actor's joints, from the game's own array. The hierarchy is worked out once, so later only poses are copied.

const std = @import("std");
const wraith = @import("wraith");
const memory = @import("memory.zig");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Relink = @import("granblue_relink").GranblueRelink;
const Mat4 = @import("wraith_math").Wraith.Math.Mat4;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Actor = Relink.Actor;
const Node = Relink.Node;

const Skeletons = @This();

scene: W.Scene = .none,
places: *const Places = undefined,
posing: *Posing = undefined,
parents: *Parents = undefined,
maps: [2]Skry.Owned = @splat(.none),

/// For `known`, as they're freed in the game's update but can be read on any thread.
lock: std.Io.Mutex = .init,
known: std.hash_map.Auto(*const Actor, *Known) = .empty,

const io = std.Io.Threaded.global_single_threaded.io();

/// An actor's bones, and its old ones, until it's freed.
const Known = struct {
    arena: std.heap.ArenaAllocator,
    joints: []const Node = &.{},
    bones: []const W.Bone = &.{},

    /// Which joint each bone is, empty if they're in the same order.
    order: []const u32 = &.{},

    /// Their transforms in the bones' order, as they're posed, if that's different.
    ordered: []Mat4 = &.{},
};

pub fn start(s: *Skeletons, given: W.Api, places: *const Places, posing: *Posing, parents: *Parents) void {
    s.scene = given.scene();
    s.places = places;
    s.posing = posing;
    s.parents = parents;
    s.maps = .{
        s.scene.components(W.Skeleton).map(.init(s, read), .none),
        s.scene.components(W.Pose).map(.init(s, readPose), .none),
    };
}

/// Call once no more are freed.
pub fn stop(s: *Skeletons) void {
    for (s.maps) |x| if (x.table != null) x.drop();
    var all = s.known.valueIterator();
    while (all.next()) |k| destroy(k.*);
    s.known.deinit(memory.allocator);
    s.* = .{};
}

pub fn add(s: *Skeletons, entity: W.EntityId) void {
    _ = s.scene.components(W.Skeleton).add(entity, .{});
    _ = s.scene.components(W.Pose).add(entity, .{});
}

/// It's about to be freed.
pub fn remove(s: *Skeletons, actor: *const Actor) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.known.fetchRemove(actor)) |x| destroy(x.value);
}

fn destroy(k: *Known) void {
    k.arena.deinit();
    memory.allocator.destroy(k);
}

/// None if it has no model, or one without joints.
pub fn jointsOf(actor: *const Actor) []const Node {
    const model = Places.modelOf(actor) orelse return &.{};
    const n = model.jointCount();
    if (n <= 0) return &.{};
    var first: ?*Node = null;
    _ = model.joint(&first, 0);
    return @as([*]const Node, @ptrCast(first orelse return &.{}))[0..@intCast(n)];
}

fn read(s: *Skeletons, entity: W.EntityId, into: *W.Skeleton) bool {
    const actor = s.places.actorOf(entity) orelse return false;
    const joints = jointsOf(actor);
    if (joints.len == 0) return false;
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const k = s.learn(entity, actor, joints) catch return false;
    into.bones = .from(k.bones);
    return true;
}

fn readPose(s: *Skeletons, entity: W.EntityId, into: *W.Pose) bool {
    const actor = s.places.actorOf(entity) orelse return false;
    const joints = jointsOf(actor);
    if (joints.len == 0) return false;
    {
        // Where they're posed, which the joints aren't
        const posed = s.posing.holdWorlds(actor, joints);
        defer s.posing.letGo(posed);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.known.get(actor)) |k| if (isOf(k, joints)) {
            if (!into.bones.resize(joints.len)) return false;
            const to = into.bones.items().slice();
            if (k.order.len == 0) {
                if (posed.worlds) |x| @memcpy(to, x) else for (to, joints) |*world, *joint| world.* = joint.world;
            } else for (to, k.order) |*world, i| world.* = if (posed.worlds) |x| x[i] else joints[i].world;
            return true;
        };
    }
    // It has its model now, or another
    s.scene.components(W.Skeleton).reread(entity);
    return false;
}

/// Reads its bones again if its model changed.
pub fn check(s: *Skeletons, entity: W.EntityId, actor: *const Actor) void {
    const joints = jointsOf(actor);
    if (joints.len == 0) return;
    {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.known.get(actor)) |k| if (isOf(k, joints)) return;
    }
    s.scene.components(W.Skeleton).reread(entity);
}

/// Puts its override on `worlds`, where its `joints` are. False if that changes nothing.
pub fn pose(s: *Skeletons, entity: W.EntityId, actor: *const Actor, joints: []const Node, worlds: []Mat4) bool {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const k = s.known.get(actor) orelse return false;
    if (!isOf(k, joints)) return false;
    if (k.order.len == 0) return s.scene.pose(entity, .from(worlds));
    for (k.ordered, k.order) |*to, i| to.* = worlds[i];
    if (!s.scene.pose(entity, .from(k.ordered))) return false;
    for (k.ordered, k.order) |world, i| worlds[i] = world;
    return true;
}

fn isOf(k: *const Known, joints: []const Node) bool {
    return k.joints.ptr == joints.ptr and k.joints.len == joints.len;
}

/// Under the lock.
fn learn(s: *Skeletons, entity: W.EntityId, actor: *const Actor, joints: []const Node) error{OutOfMemory}!*Known {
    const at = try s.known.getOrPut(memory.allocator, actor);
    if (!at.found_existing) {
        errdefer _ = s.known.remove(actor);
        const k = try memory.allocator.create(Known);
        k.* = .{ .arena = .init(memory.allocator) };
        at.value_ptr.* = k;
    }
    const k = at.value_ptr.*;
    const a = k.arena.allocator();
    const order = try orderOf(a, joints);
    const ordered = try a.alloc(Mat4, order.len);
    const bones = try a.alloc(W.Bone, joints.len);
    // Where each joint is in `order`
    const places = try a.alloc(u32, joints.len);
    for (0..joints.len) |i| places[if (order.len > 0) order[i] else i] = @intCast(i);
    const skeletons = s.scene.components(W.Skeleton);
    s.parents.lock.lockUncancelable(io);
    defer s.parents.lock.unlock(io);
    const copied = s.parents.copiesOf(actor, joints);
    const theirs = if (copied) |x| jointsOf(x.over) else &.{};
    for (bones, 0..) |*b, i| {
        const joint = &joints[if (order.len > 0) order[i] else i];
        const on = parentOf(joints, joint);
        // One it's not after is one it's on itself, which isn't a skeleton's
        const parent = if (on) |p| if (places[p] < i) places[p] else null else null;
        const number: u16 = @bitCast(joint.number);
        b.* = .{
            .id = skeletons.addPart(entity, .of(.{ .number = number })),
            .name = .from(&names[number % names.len]),
            .parent = if (parent) |p| .from(p) else .none,
        };
        if (copied) |x| {
            const of = x.copies[if (order.len > 0) order[i] else i];
            if (of < theirs.len) {
                const id = skeletons.addPart(s.scene.fromHandle(.of(.{ .pointer = x.over })), .of(.{ .number = @as(u16, @bitCast(theirs[of].number)) }));
                if (@backingInt(id) != 0) b.copies = .from(id);
            }
        }
    }
    // Another model can be missing some of its bones
    for (k.bones) |was| {
        for (bones) |b| {
            if (b.id == was.id) break;
        } else s.scene.removePart(was.id);
    }
    k.joints = joints;
    k.order = order;
    k.ordered = ordered;
    k.bones = bones;
    return k;
}

/// Null if its parent isn't in `joints`.
pub fn parentOf(joints: []const Node, joint: *const Node) ?u32 {
    const parent = @intFromPtr(joint.parent orelse return null);
    const first = @intFromPtr(joints.ptr);
    if (parent < first or parent >= first + joints.len * @sizeOf(Node)) return null;
    return @intCast((parent - first) / @sizeOf(Node));
}

/// Each after the one it's on, empty if they are already.
fn orderOf(a: std.mem.Allocator, joints: []const Node) error{OutOfMemory}![]const u32 {
    for (joints, 0..) |*joint, i| {
        if (parentOf(joints, joint)) |p| if (p >= i) break;
    } else return &.{};
    const order = try a.alloc(u32, joints.len);
    const is_in = try a.alloc(bool, joints.len);
    @memset(is_in, false);
    var n: usize = 0;
    while (n < joints.len) {
        const had = n;
        for (joints, 0..) |*joint, i| {
            if (is_in[i]) continue;
            if (parentOf(joints, joint)) |p| if (!is_in[p]) continue;
            is_in[i] = true;
            order[n] = @intCast(i);
            n += 1;
        }
        if (n > had) continue;
        // Some are on each other
        for (is_in, 0..) |is, i| if (!is) {
            order[n] = @intCast(i);
            n += 1;
        };
    }
    return order;
}

/// What the game's own files call each, by its number.
const names = made: {
    @setEvalBranchQuota(100_000);
    var all: [0x1000][4]u8 = undefined;
    const digits = "0123456789abcdef";
    for (&all, 0..) |*name, i| name.* = .{ '_', digits[i >> 8], digits[(i >> 4) & 15], digits[i & 15] };
    break :made all;
};

test "bones are after those they're on, whichever order the game has them in" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var joints: [4]Node = @splat(std.mem.zeroes(Node));
    for (joints[1..], joints[0..3]) |*joint, *on| joint.parent = on;
    try testing.expectEqual(0, (try orderOf(arena.allocator(), &joints)).len);
    joints[0].parent = &joints[3];
    joints[1].parent = null;
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 0 }, try orderOf(arena.allocator(), &joints));
    // Each on the other
    joints[1].parent = &joints[0];
    try testing.expectEqual(4, (try orderOf(arena.allocator(), &joints)).len);
    try testing.expectEqualStrings("_a3f", &names[0xa3f]);
}
