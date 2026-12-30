//! The scene's hierarchy as links between entities, so moves are cheap. The game is the root.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Slots = @import("Slots.zig").Slots;
const W = wraith.Wraith;
const Entity = W.EntityId;
const Allocator = std.mem.Allocator;

const Tree = @This();

links: Slots(Links) = .{},

pub const root: Entity = W.game_entity;

/// A plugin that added entities, by its id. Lasts as long as the scene.
pub const By = struct { id: []const u8 };

pub const Links = struct {
    parent: os.atomic.Value(Entity) = .init(root),

    /// The first plugin that added it, of those that still have it.
    by: os.atomic.Value(?*const By) = .init(null),

    /// Its children, in the order they came.
    first: ?Entity = null,

    last: ?Entity = null,

    /// Its parent's others.
    before: ?Entity = null,

    after: ?Entity = null,
};

pub fn init(t: *Tree, a: Allocator) error{OutOfMemory}!void {
    _ = try t.links.add(a, root, .{});
}

pub fn deinit(t: *Tree, a: Allocator) void {
    t.links.deinit(a);
}

/// Adding and removing wait until it's `done`. Any thread.
pub fn share(t: *Tree) Slots(Links).Shared {
    return t.links.share();
}

/// Adds `e`, which must be new, under the root.
pub fn add(t: *Tree, a: Allocator, e: Entity, by: ?*const By) error{OutOfMemory}!void {
    _ = try t.links.add(a, e, .{ .by = .init(by) });
    t.join(e, root);
}

/// Its children are under the root from here.
pub fn remove(t: *Tree, e: Entity) void {
    std.debug.assert(e != root);
    while (t.links.get(e).?.first) |child| {
        t.part(child);
        t.join(child, root);
    }
    t.part(e);
    _ = t.links.remove(e);
}

pub fn has(t: *const Tree, e: Entity) bool {
    return t.links.contains(e);
}

/// The parent of `e`, which must exist. The root's is itself.
pub fn parentOf(t: *const Tree, e: Entity) Entity {
    return t.links.get(e).?.parent.raw;
}

pub fn setBy(t: *Tree, e: Entity, by: ?*const By) void {
    t.links.get(e).?.by.store(by, .release);
}

/// Moves `e` under `parent`.
pub fn move(t: *Tree, e: Entity, parent: Entity) error{ NotFound, Loop }!void {
    if (e == root or !t.has(e) or !t.has(parent)) return error.NotFound;
    if (t.parentOf(e) == parent) return;
    var at = parent;
    while (at != root) : (at = t.parentOf(at)) if (at == e) return error.Loop;
    t.part(e);
    t.join(e, parent);
}

pub fn children(t: *const Tree, e: Entity) Children {
    return .{ .tree = t, .at = if (t.links.get(e)) |x| x.first else null };
}

pub const Children = struct {
    tree: *const Tree,
    at: ?Entity,

    pub fn next(c: *Children) ?Entity {
        const e = c.at orelse return null;
        c.at = c.tree.links.get(e).?.after;
        return e;
    }
};

fn join(t: *Tree, e: Entity, parent: Entity) void {
    const p = t.links.get(parent).?;
    const x = t.links.get(e).?;
    x.parent.store(parent, .release);
    x.before = p.last;
    x.after = null;
    if (p.last) |l| t.links.get(l).?.after = e else p.first = e;
    p.last = e;
}

fn part(t: *Tree, e: Entity) void {
    const x = t.links.get(e).?;
    const p = t.links.get(x.parent.raw).?;
    if (x.before) |b| t.links.get(b).?.after = x.after else p.first = x.after;
    if (x.after) |n| t.links.get(n).?.before = x.before else p.last = x.before;
}

const tests = struct {
    const testing = std.testing;

    fn expectChildren(t: *const Tree, e: Entity, all: []const u64) !void {
        var it = t.children(e);
        for (all) |x| try testing.expectEqual(x, @backingInt(it.next() orelse return error.TooFew));
        try testing.expect(it.next() == null);
    }

    test "what's under what, as they move and go" {
        const a = testing.allocator;
        var t: Tree = .{};
        defer t.deinit(a);
        try t.init(a);
        const e = struct {
            fn e(n: u64) Entity {
                return @fromBackingInt(n);
            }
        }.e;
        for (2..7) |n| try t.add(a, e(n), null);
        try expectChildren(&t, root, &.{ 2, 3, 4, 5, 6 });
        try t.move(e(3), e(2));
        try t.move(e(4), e(2));
        try t.move(e(5), e(4));
        try expectChildren(&t, root, &.{ 2, 6 });
        try expectChildren(&t, e(2), &.{ 3, 4 });
        try testing.expectError(error.Loop, t.move(e(2), e(5)));
        try testing.expectError(error.Loop, t.move(e(2), e(2)));
        try testing.expectError(error.NotFound, t.move(e(2), e(9)));
        try testing.expectError(error.NotFound, t.move(root, e(2)));
        try t.move(e(3), e(5));
        try expectChildren(&t, e(2), &.{4});
        t.remove(e(4));
        try expectChildren(&t, root, &.{ 2, 6, 5 });
        try expectChildren(&t, e(5), &.{3});
        try expectChildren(&t, e(2), &.{});
        try t.move(e(3), root);
        try testing.expectEqual(root, t.parentOf(e(3)));
    }
};

test {
    _ = tests;
}
