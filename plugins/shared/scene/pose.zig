//! Which bones are selected, and their `SkeletonOverride`s.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

pub const Held = struct {
    entity: W.EntityId,

    /// The selected bone, or an attached entity's root bones. Empty if it isn't attached.
    bones: []const u32,

    /// The whole entity, not one bone.
    is_whole: bool,

    /// Another selected thing moves it.
    is_carried: bool,
};

/// Without repeats, or any that are gone or can't be moved. In `a`.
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

/// The game puts attached entities back on their bone, so move their own bones.
pub fn isAttached(scene: W.Scene, view: W.SceneView, entity: W.EntityId) bool {
    const parent = scene.components(W.Parent).read(view, entity) orelse return false;
    return parent.bone.get() != null;
}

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

fn isCarried(scene: W.Scene, view: W.SceneView, picks: []const W.Pick, entity: W.EntityId, at: ?u32) bool {
    if (picks.len < 2) return false;
    var one = entity;
    var bone = at;
    // A limit, as a game can attach two to each other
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

/// In `a`. A gone entity only has its number.
pub fn nameOf(a: std.mem.Allocator, scene: W.Scene, view: W.SceneView, entity: W.EntityId) error{OutOfMemory}![]const u8 {
    if (entity == W.game_entity) return "Game";
    if (scene.components(W.Name).read(view, entity)) |x| if (x.text.len > 0) return a.dupe(u8, x.text.slice());
    return std.fmt.allocPrint(a, "Entity {d}", .{@backingInt(entity)});
}

/// Works before its value is read.
pub fn isCamera(view: W.SceneView, entity: W.EntityId) bool {
    return view.has(W.Camera, entity);
}

/// The topmost entity it's attached to, while each has bones.
pub fn topOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) W.EntityId {
    var at = entity;
    // A game can parent two entities to each other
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

    // A game can parent two entities to each other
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

/// The closest parent of `id` in its entity that can be posed.
pub fn parentOf(bones: []const W.Bone, id: W.PartId) ?W.PartId {
    const i = indexOf(bones, id) orelse return null;
    const on = bones[i].parent.get() orelse return null;
    return if (on >= i or bones[on].copies.get() != null) null else bones[on].id;
}

/// The picked `Place`. Valid until `view` is dropped, like everything below.
pub fn placeOf(view: W.SceneView, pick: W.Pick) ?*const W.PlaceInfo {
    const id = pick.part.get() orelse return null;
    return for (view.places(pick.entity)) |*x| {
        if (x.part == id) break x;
    } else null;
}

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

/// Its override, or an empty one.
pub fn overrideOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId) W.SkeletonOverride {
    return if (scene.components(W.SkeletonOverride).read(view, entity)) |x| x.* else .{ .bones = .empty, .chains = .empty, .withoutIk = .empty };
}

/// The bones not to show.
pub fn hiddenOf(view: W.SceneView, entity: W.EntityId, shows_hidden: bool) []const W.PartId {
    return if (shows_hidden) &.{} else view.hiddenBones(entity);
}

pub fn isHidden(hidden: []const W.PartId, id: W.PartId) bool {
    return std.mem.findScalar(W.PartId, hidden, id) != null;
}

/// The chain ending at `tip`, or its rig's, which does nothing until it's moved.
pub fn ikOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId, tip: W.PartId) ?W.IkChain {
    const now = overrideOf(scene, view, entity);
    if (chainAt(now.chains.slice(), tip)) |i| return now.chains.slice()[i];
    return if (std.mem.findScalar(W.PartId, now.withoutIk.slice(), tip) == null) limbOf(scene, view, entity, tip) else null;
}

/// From its rig.
pub fn limbOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId, tip: W.PartId) ?W.IkChain {
    const rig = scene.components(W.Rig).read(view, entity) orelse return null;
    const bones = bonesOf(scene, view, entity);
    const i = indexOf(bones, tip) orelse return null;
    for (rig.bones.slice()) |*bone| {
        const ik = bone.ik.get() orelse continue;
        if (!std.mem.eql(u8, bone.name.slice(), bones[i].name.slice())) continue;
        return .{ .tip = tip, .bones = @min(ik.bones, depthOf(bones, i)), .target = .{ .part = .from(tip) }, .solver = ik.solver };
    }
    return null;
}

pub fn isPosed(scene: W.Scene, view: W.SceneView, entity: W.EntityId) bool {
    return !isEmpty(&overrideOf(scene, view, entity));
}

fn isEmpty(x: *const W.SkeletonOverride) bool {
    return x.bones.slice().len == 0 and x.chains.slice().len == 0 and x.withoutIk.slice().len == 0;
}

pub fn chainAt(chains: []const W.IkChain, tip: W.PartId) ?usize {
    for (chains, 0..) |*c, i| if (c.tip == tip) return i;
    return null;
}

/// Only if the chain is on. It then places the tip.
pub fn liveIkOf(scene: W.Scene, view: W.SceneView, entity: W.EntityId, tip: W.PartId) ?W.IkChain {
    const c = ikOf(scene, view, entity, tip) orelse return null;
    return if (c.enabled and c.weight > 0) c else null;
}

/// The most bones a chain ending at `at` can have, without the root and bones that follow another.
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

/// A `Place` of a chain.
pub const ChainPlace = struct {
    chain: *const W.IkChain,

    /// The chain's target, not one of its solver's places.
    is_target: bool,

    /// Whether turning it does anything.
    pub fn turns(x: *const ChainPlace) bool {
        return x.is_target and x.chain.turnsTip;
    }
};

pub fn chainOf(chains: []const W.IkChain, x: *const W.PlaceInfo) ?ChainPlace {
    if (!std.mem.eql(u8, x.component.slice(), W.SkeletonOverride.skry_type.name.slice())) return null;
    const before = "chains[";
    const field = x.field.slice();
    if (!std.mem.startsWith(u8, field, before)) return null;
    const end = std.mem.findScalar(u8, field, ']') orelse return null;
    const i = std.fmt.parseInt(usize, field[before.len..end], 10) catch return null;
    return if (i < chains.len) .{ .chain = &chains[i], .is_target = std.mem.eql(u8, field[end + 1 ..], ".target") } else null;
}

/// The target of the chain ending at `tip`.
pub fn targetOf(view: W.SceneView, chains: []const W.IkChain, entity: W.EntityId, tip: W.PartId) ?*const W.PlaceInfo {
    return for (view.places(entity)) |*x| {
        const of = chainOf(chains, x) orelse continue;
        if (of.is_target and of.chain.tip == tip) break x;
    } else null;
}

/// On the tip itself, so it follows the animation.
pub fn isOnTip(c: *const W.IkChain) bool {
    return c.target.on.get() == null and c.target.part.get() == c.tip;
}

/// What `place`, in `entity`, is beside.
pub fn baseOf(view: W.SceneView, entity: W.EntityId, place: W.Place) ?W.Transform {
    return view.whereIs(entity, .{ .on = place.on, .part = place.part });
}

/// Moves `place` to `at`, with what it's beside at `base`.
pub fn placeAt(place: W.Place, base: W.Transform, at: W.Transform) W.Place {
    const back = base.rotation.normalize().conjugate();
    var out = place;
    out.position = back.rotate(at.position.sub(base.position));
    out.rotation = at.rotation.mul(back).normalize();
    return out;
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

pub fn isNothing(e: *const W.BoneOverride) bool {
    if (e.mode != .onTop) return e.position.get() == null and e.rotation.get() == null and e.scale.get() == null;
    const position: Vec3d = e.position.get() orelse .zero;
    const rotation: Quatd = e.rotation.get() orelse .identity;
    const scale: Vec3d = e.scale.get() orelse .one;
    return position.approxEql(.zero, 1e-6) and Vec3d.init(rotation.x, rotation.y, rotation.z).approxEql(.zero, 1e-5) and scale.approxEql(.one, 1e-6);
}

pub const Edit = struct {
    entity: W.EntityId,
    to: union(enum) {
        bone: W.BoneOverride,

        /// Its settings must last until it's written.
        chain: W.IkChain,

        target: Target,
    },
};

/// Moves a chain's target, still beside the same thing. Copies a rig's chain first.
pub const Target = struct { tip: W.PartId, position: ?Vec3d = null, rotation: ?Quatd = null };

/// Writes all of `edits`, keeping the rest of each entity's pose.
pub fn write(a: std.mem.Allocator, scene: W.Scene, edits: []const Edit) !void {
    const view = scene.view();
    if (view.table == null) return;
    defer view.drop();
    var all: std.ArrayList(W.BoneOverride) = .empty;
    defer all.deinit(a);
    var chains: std.ArrayList(W.IkChain) = .empty;
    defer chains.deinit(a);
    var without: std.ArrayList(W.PartId) = .empty;
    defer without.deinit(a);
    for (edits, 0..) |*first, n| {
        const is_done = for (edits[0..n]) |*x| {
            if (x.entity == first.entity) break true;
        } else false;
        if (is_done) continue;
        all.clearRetainingCapacity();
        const now = overrideOf(scene, view, first.entity);
        try all.appendSlice(a, now.bones.slice());
        chains.clearRetainingCapacity();
        try chains.appendSlice(a, now.chains.slice());
        without.clearRetainingCapacity();
        for (now.withoutIk.slice()) |tip| for (edits[n..]) |*x| {
            if (x.entity == first.entity and x.to == .chain and x.to.chain.tip == tip) break;
        } else try without.append(a, tip);
        for (edits[n..]) |*x| if (x.entity == first.entity) switch (x.to) {
            .bone => |to| try put(a, &all, to),
            .chain => |to| if (chainAt(chains.items, to.tip)) |i| {
                chains.items[i] = to;
            } else try chains.append(a, to),
            .target => |to| {
                const i = chainAt(chains.items, to.tip) orelse added: {
                    try chains.append(a, limbOf(scene, view, first.entity, to.tip) orelse continue);
                    break :added chains.items.len - 1;
                };
                const at = &chains.items[i].target;
                if (to.position) |p| at.position = p;
                if (to.rotation) |q| at.rotation = q;
            },
        };
        try set(scene, first.entity, .{ .bones = .from(all.items), .chains = .from(chains.items), .withoutIk = .from(without.items) });
    }
}

/// Removes it if `edit` changes nothing.
fn put(a: std.mem.Allocator, all: *std.ArrayList(W.BoneOverride), edit: W.BoneOverride) error{OutOfMemory}!void {
    const i = find(all.items, edit.bone);
    if (isNothing(&edit)) {
        if (i) |at| _ = all.orderedRemove(at);
    } else if (i) |at| all.items[at] = edit else try all.append(a, edit);
}

/// Removes the component if it's empty.
pub fn set(scene: W.Scene, entity: W.EntityId, to: W.SkeletonOverride) !void {
    const overrides = scene.components(W.SkeletonOverride);
    if (!isEmpty(&to)) return overrides.set(entity, to);
    overrides.remove(entity) catch |err| if (err != error.NotFound) return err;
}

/// For an `onTop` edit, in the bone's axes.
pub fn matrixOf(e: *const W.BoneOverride) Mat4d {
    return .transform(e.position.get() orelse .zero, e.rotation.get() orelse .identity, e.scale.get() orelse .one);
}

pub fn placed(at: W.Transform) Mat4d {
    return .transform(at.position, at.rotation, at.scale);
}

pub fn transformOf(m: Mat4d) W.Transform {
    return .{ .position = m.getTranslation(), .rotation = m.rotation(), .scale = m.scale() };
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

    test chainOf {
        const chains = [_]W.IkChain{ .{ .tip = @fromBackingInt(7) }, .{ .tip = @fromBackingInt(8), .turnsTip = true } };
        var x: W.PlaceInfo = .{ .part = @fromBackingInt(1), .component = .from("Wraith.SkeletonOverride"), .field = .from("chains[1].target"), .label = .empty, .place = .{}, .at = .{} };
        const target = chainOf(&chains, &x).?;
        try testing.expect(target.chain == &chains[1] and target.is_target and target.turns());
        x.field = .from("chains[0].solver.target");
        const pole = chainOf(&chains, &x).?;
        try testing.expect(pole.chain == &chains[0] and !pole.is_target and !pole.turns());
        x.field = .from("chains[2].target");
        try testing.expectEqual(null, chainOf(&chains, &x));
        x.component = .from("Example.Beam");
        x.field = .from("chains[0].target");
        try testing.expectEqual(null, chainOf(&chains, &x));
    }

    test placeAt {
        const base: W.Transform = .{ .position = .init(5, 0, 2), .rotation = .fromAxisAngle(.unit_y, 0.9) };
        const at: W.Transform = .{ .position = .init(6, 1, 2), .rotation = .fromAxisAngle(.unit_x, 0.3) };
        const x = placeAt(.{ .part = .from(@as(W.PartId, @fromBackingInt(3))) }, base, at);
        try testing.expectEqual(@as(W.PartId, @fromBackingInt(3)), x.part.get());
        const back = placed(.{ .position = x.position, .rotation = x.rotation, .scale = .one }).mul(placed(base));
        try testing.expect(back.approxEql(placed(at), 1e-6));
    }

    test topsOf {
        const id = struct {
            fn id(n: u64) W.PartId {
                return @fromBackingInt(n);
            }
        }.id;
        // A head that can only be copied, a jaw and an eye on it, the eye's lid, and a parentless bone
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
