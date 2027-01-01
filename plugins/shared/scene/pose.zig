//! Which bones are selected, and their `SkeletonOverride`s.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

/// A selected thing that can be moved.
pub const Held = struct {
    entity: W.EntityId,

    /// Its one bone, or the bones everything else it holds is attached to. Empty if it isn't attached.
    bones: []const u32,

    /// The whole entity is selected, not one bone.
    is_whole: bool,

    /// It's moved by something else that's selected.
    is_carried: bool,
};

/// Each of `picks` once, in `a`, without ones that don't exist or can't be moved.
pub fn heldOf(a: std.mem.Allocator, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) error{OutOfMemory}![]const Held {
    var out: std.ArrayList(Held) = .empty;
    for (picks, 0..) |pick, n| {
        if (pick.entity == W.game_entity or isIn(picks[0..n], pick.entity, pick.part.get())) continue;
        var one: Held = .{ .entity = pick.entity, .bones = &.{}, .is_whole = pick.part.get() == null, .is_carried = false };
        const bones = bonesOf(scene, view, pick.entity);
        if (pick.part.get()) |id| {
            const i = indexOf(bones, id) orelse continue;
            one.bones = try a.dupe(u32, &.{i});
            one.is_carried = isCarried(scene, view, picks, pick.entity, i);
        } else {
            one.is_carried = isCarried(scene, view, picks, pick.entity, null);
            if (isAttached(scene, view, pick.entity)) one.bones = try topsOf(a, bones);
        }
        try out.append(a, one);
    }
    return out.items;
}

/// The game puts attached ones back on their bone, so move them by their own bones.
pub fn isAttached(scene: W.Scene, view: W.SceneView, entity: W.EntityId) bool {
    const parent = scene.components(W.Parent).read(view, entity) orelse return false;
    return parent.bone.get() != null;
}

/// Its root bones.
fn topsOf(a: std.mem.Allocator, bones: []const W.Bone) error{OutOfMemory}![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (bones, 0..) |*bone, i| {
        if (bone.copies.get() != null) continue;
        const on = bone.parent.get();
        if (on == null or bones[on.?].copies.get() != null) try out.append(a, @intCast(i));
    }
    return out.items;
}

fn isIn(picks: []const W.Pick, entity: W.EntityId, part: ?W.PartId) bool {
    for (picks) |pick| if (pick.entity == entity and std.meta.eql(pick.part.get(), part)) return true;
    return false;
}

/// Whether the parent of `entity`'s bone `at`, or of the whole entity, is selected too.
fn isCarried(scene: W.Scene, view: W.SceneView, picks: []const W.Pick, entity: W.EntityId, at: ?u32) bool {
    if (picks.len < 2) return false;
    var one = entity;
    var bone = at;
    // Never deeper than the number of entities, as a game can attach two to each other
    for (0..4096) |_| {
        if (bone) |i| {
            const bones = bonesOf(scene, view, one);
            if (i < bones.len) if (bones[i].parent.get()) |on| if (on < i) {
                bone = on;
                if (isIn(picks, one, bones[on].id)) return true;
                continue;
            }
            bone = null;
            if (isIn(picks, one, null)) return true;
            continue;
        }
        const parent = scene.components(W.Parent).read(view, one) orelse return false;
        if (parent.entity == one or parent.entity == W.game_entity) return false;
        one = parent.entity;
        if (parent.bone.get()) |id| if (indexOf(bonesOf(scene, view, one), id)) |i| {
            bone = i;
            if (isIn(picks, one, id)) return true;
            continue;
        }
        if (isIn(picks, one, null)) return true;
    }
    return false;
}

pub fn isSame(one: W.Pick, other: W.Pick) bool {
    return one.entity == other.entity and std.meta.eql(one.part.get(), other.part.get());
}

/// Whether it's a camera, also with no value read yet.
pub fn isCamera(view: W.SceneView, entity: W.EntityId) bool {
    return std.mem.findScalar(W.EntityId, view.having(W.Camera), entity) != null;
}

/// The topmost one it's attached to, as long as they all have bones.
pub fn topOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) W.EntityId {
    var at = entity;
    // A game can have two under each other
    for (0..16) |_| {
        const parent = scene.components(W.Parent).read(view, at) orelse break;
        if (parent.entity == at or scene.components(W.Skeleton).read(view, parent.entity) == null) break;
        at = parent.entity;
    }
    return at;
}

/// An entity and its parents, up to the game.
pub const Owners = struct {
    scene: W.Scene,
    view: W.SceneView,
    at: ?W.EntityId,

    // A game can have two under each other
    left: u32 = 64,

    pub fn next(o: *Owners) ?W.EntityId {
        const now = o.at orelse return null;
        if (now == W.game_entity or o.left == 0) return null;
        o.left -= 1;
        const parent = o.scene.components(W.Parent).read(o.view, now);
        o.at = if (parent) |x| (if (x.entity == now) null else x.entity) else null;
        return now;
    }
};

/// What a tool leaves out of what's `NotForPlayers`.
pub const LeftOut = enum(u8) { nothing, not_allowed, all };

/// Whether `which` has it, or something it's under.
pub fn isLeftOut(scene: W.Scene, view: W.SceneView, entity: W.EntityId, which: LeftOut) bool {
    if (which == .nothing) return false;
    var all: Owners = .{ .scene = scene, .view = view, .at = entity };
    while (all.next()) |one| if (scene.components(W.NotForPlayers).read(view, one)) |tag| {
        if (which == .all or !tag.isAllowed) return true;
    }
    return false;
}

/// The closest parent of `id` in its entity that can be posed.
pub fn parentOf(bones: []const W.Bone, id: W.PartId) ?W.PartId {
    const i = indexOf(bones, id) orelse return null;
    const on = bones[i].parent.get() orelse return null;
    return if (on >= i or bones[on].copies.get() != null) null else bones[on].id;
}

/// Valid until `view` is dropped, like everything below.
pub fn bonesOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) []const W.Bone {
    return if (scene.components(W.Skeleton).read(view, entity)) |x| x.bones.slice() else &.{};
}

pub fn worldsOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) []const Mat4d {
    return if (scene.components(W.Pose).read(view, entity)) |x| x.bones.items() else &.{};
}

pub fn editsOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) []const W.BoneOverride {
    return if (scene.components(W.SkeletonOverride).read(view, entity)) |x| x.bones.slice() else &.{};
}

pub fn chainsOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) []const W.IkChain {
    return if (scene.components(W.SkeletonOverride).read(view, entity)) |x| x.chains.slice() else &.{};
}

pub fn isPosed(scene: W.Scene, view: W.SceneView, entity: W.EntityId) bool {
    return editsOf(scene, view, entity).len > 0 or chainsOf(scene, view, entity).len > 0;
}

/// The one that ends at `tip`.
pub fn chainAt(chains: []const W.IkChain, tip: W.PartId) ?usize {
    for (chains, 0..) |*c, i| if (c.tip == tip) return i;
    return null;
}

/// As `chainAt`, if it does anything, so it's that which says where its tip is.
pub fn liveChain(chains: []const W.IkChain, tip: W.PartId) ?W.IkChain {
    const c = chains[chainAt(chains, tip) orelse return null];
    return if (c.enabled and c.weight > 0) c else null;
}

/// The most bones a chain ending at `at` can have: it and its parents, except the root and bones that only follow another.
pub fn depthOf(bones: []const W.Bone, at: u32) u32 {
    var n: u32 = 0;
    var i = at;
    while (bones[i].copies.get() == null) {
        const on = bones[i].parent.get() orelse break;
        if (on >= i) break;
        n += 1;
        i = on;
    }
    return n;
}

/// The transform from `space` to the game's world, for an entity with bones at `worlds`.
pub fn baseOf(worlds: []const Mat4d, space: W.IkSpace) Mat4d {
    return if (space == .world or worlds.len == 0) .identity else worlds[0];
}

pub fn indexOf(bones: []const W.Bone, id: W.PartId) ?u32 {
    for (bones, 0..) |*bone, i| if (bone.id == id) return @intCast(i);
    return null;
}

pub fn find(edits: []const W.BoneOverride, id: W.PartId) ?usize {
    for (edits, 0..) |*e, i| if (e.bone == id) return i;
    return null;
}

pub fn unposed(id: W.PartId) W.BoneOverride {
    return .{ .bone = id, .position = .none, .rotation = .none, .scale = .none };
}

/// One that changes nothing isn't posed.
pub fn isNothing(e: *const W.BoneOverride) bool {
    if (e.mode != .onTop) return e.position.get() == null and e.rotation.get() == null and e.scale.get() == null;
    const position: Vec3d = e.position.get() orelse .zero;
    const rotation: Quatd = e.rotation.get() orelse .identity;
    const scale: Vec3d = e.scale.get() orelse .one;
    return position.approxEql(.zero, 1e-6) and Vec3d.init(rotation.x, rotation.y, rotation.z).approxEql(.zero, 1e-5) and scale.approxEql(.one, 1e-6);
}

/// A new pose for one of `entity`'s bones, or an IK chain.
pub const Edit = struct { entity: W.EntityId, to: union(enum) { bone: W.BoneOverride, chain: W.IkChain } };

/// Writes all of `edits`, keeping the rest of each entity's pose.
pub fn write(a: std.mem.Allocator, scene: W.Scene, edits: []const Edit) !void {
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    var all: std.ArrayList(W.BoneOverride) = .empty;
    defer all.deinit(a);
    var chains: std.ArrayList(W.IkChain) = .empty;
    defer chains.deinit(a);
    for (edits, 0..) |*first, n| {
        const is_done = for (edits[0..n]) |*x| {
            if (x.entity == first.entity) break true;
        } else false;
        if (is_done) continue;
        all.clearRetainingCapacity();
        try all.appendSlice(a, editsOf(scene, view, first.entity));
        chains.clearRetainingCapacity();
        try chains.appendSlice(a, chainsOf(scene, view, first.entity));
        for (edits[n..]) |*x| if (x.entity == first.entity) switch (x.to) {
            .bone => |to| try put(a, &all, to),
            .chain => |to| if (chainAt(chains.items, to.tip)) |i| {
                chains.items[i] = to;
            } else try chains.append(a, to),
        };
        try set(scene, first.entity, all.items, chains.items);
    }
}

/// In `all` in place of what its bone had, or out of it if it's nothing.
fn put(a: std.mem.Allocator, all: *std.ArrayList(W.BoneOverride), edit: W.BoneOverride) error{OutOfMemory}!void {
    const i = find(all.items, edit.bone);
    if (isNothing(&edit)) {
        if (i) |at| _ = all.orderedRemove(at);
    } else if (i) |at| all.items[at] = edit else try all.append(a, edit);
}

/// Without any it's removed.
pub fn set(scene: W.Scene, entity: W.EntityId, all: []const W.BoneOverride, chains: []const W.IkChain) !void {
    const overrides = scene.components(W.SkeletonOverride);
    if (all.len > 0 or chains.len > 0) return overrides.set(entity, .{ .bones = .from(all), .chains = .from(chains) });
    overrides.remove(entity) catch |err| if (err != error.NotFound) return err;
}

/// What an `onTop` one does to its bone, in its own axes.
pub fn matrixOf(e: *const W.BoneOverride) Mat4d {
    return .transform(e.position.get() orelse .zero, e.rotation.get() orelse .identity, e.scale.get() orelse .one);
}

pub fn placed(at: W.Transform) Mat4d {
    return .transform(at.position, at.rotation, at.scale);
}

pub fn transformOf(m: Mat4d) W.Transform {
    return .{
        .position = m.getTranslation(),
        .rotation = m.rotation(),
        .scale = .init(m.row(0).xyz().length(), m.row(1).xyz().length(), m.row(2).xyz().length()),
    };
}

const tests = struct {
    const testing = std.testing;

    test isNothing {
        var e = unposed(@fromBackingInt(1));
        try testing.expect(isNothing(&e));
        e.rotation = .from(Quatd.fromAxisAngle(.unit_y, std.math.degreesToRadians(0.1)));
        try testing.expect(!isNothing(&e));
        e.rotation = .from(Quatd.identity);
        e.position = .from(Vec3d.zero);
        e.scale = .from(Vec3d.one);
        try testing.expect(isNothing(&e));
    }

    test put {
        var all: std.ArrayList(W.BoneOverride) = .empty;
        defer all.deinit(testing.allocator);
        var e = unposed(@fromBackingInt(1));
        e.position = .from(Vec3d.one);
        try put(testing.allocator, &all, e);
        e.bone = @fromBackingInt(2);
        try put(testing.allocator, &all, e);
        e.position = .from(Vec3d.init(2, 2, 2));
        try put(testing.allocator, &all, e);
        try testing.expectEqual(2, all.items.len);
        try testing.expectEqual(2, all.items[1].position.get().?.x);
        try put(testing.allocator, &all, unposed(@fromBackingInt(1)));
        try testing.expectEqual(1, all.items.len);
    }

    test parentOf {
        const id = struct {
            fn id(n: u64) W.PartId {
                return @fromBackingInt(n);
            }
        }.id;
        const bones = [_]W.Bone{
            .{ .id = id(1), .name = .empty, .parent = .none, .copies = .from(id(90)) },
            .{ .id = id(2), .name = .empty, .parent = .from(0) },
            .{ .id = id(3), .name = .empty, .parent = .from(1) },
        };
        try testing.expectEqual(id(2), parentOf(&bones, id(3)));
        try testing.expectEqual(null, parentOf(&bones, id(2)));
        try testing.expectEqual(null, parentOf(&bones, id(9)));
    }

    test depthOf {
        const bones = [_]W.Bone{
            .{ .id = @fromBackingInt(1), .name = .empty, .parent = .none },
            .{ .id = @fromBackingInt(2), .name = .empty, .parent = .from(0), .copies = .from(@as(W.PartId, @fromBackingInt(90))) },
            .{ .id = @fromBackingInt(3), .name = .empty, .parent = .from(1) },
            .{ .id = @fromBackingInt(4), .name = .empty, .parent = .from(2) },
            .{ .id = @fromBackingInt(5), .name = .empty, .parent = .from(0) },
        };
        for ([_]u32{ 0, 0, 1, 2, 1 }, 0..) |want, i| try testing.expectEqual(want, depthOf(&bones, @intCast(i)));
    }

    test topsOf {
        const id = struct {
            fn id(n: u64) W.PartId {
                return @fromBackingInt(n);
            }
        }.id;
        // A head that can only be copied, a jaw and an eye on it, a lid on the eye, and one without a parent
        const bones = [_]W.Bone{
            .{ .id = id(1), .name = .empty, .parent = .none, .copies = .from(id(90)) },
            .{ .id = id(2), .name = .empty, .parent = .from(0) },
            .{ .id = id(3), .name = .empty, .parent = .from(0) },
            .{ .id = id(4), .name = .empty, .parent = .from(2) },
            .{ .id = id(5), .name = .empty, .parent = .none },
        };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualSlices(u32, &.{ 1, 2, 4 }, try topsOf(arena.allocator(), &bones));
    }
};

test {
    _ = tests;
}
