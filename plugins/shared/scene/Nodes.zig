//! A copy of the scene's entities, found by id, each with its parent and children.

const std = @import("std");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const W = wraith.Wraith;

const Nodes = @This();

all: []const W.EntityInfo = &.{},

/// One per entry in `all`.
nodes: []const Node = &.{},

places: std.hash_map.Auto(W.EntityId, usize) = .empty,

const Node = struct { parent: ?usize = null, first: ?usize = null, next: ?usize = null };

pub const Set = std.hash_map.Auto(W.EntityId, void);

/// `a` is an arena. Children of a `skipped` entity go under its parent.
pub fn copy(a: std.mem.Allocator, entities: []const W.EntityInfo, skipped: Set) !Nodes {
    var n: Nodes = .{ .all = try copied(a, entities) };
    try n.places.ensureTotalCapacity(a, @intCast(n.all.len));
    for (n.all, 0..) |*one, i| n.places.putAssumeCapacity(one.entity, i);
    const nodes = try a.alloc(Node, n.all.len);
    @memset(nodes, .{});
    // Backwards, so siblings stay in order
    var i = n.all.len;
    while (i > 0) {
        i -= 1;
        if (skipped.contains(n.all[i].entity)) continue;
        const up = n.parentOf(i, skipped) orelse continue;
        nodes[i].parent = up;
        nodes[i].next = nodes[up].first;
        nodes[up].first = i;
    }
    n.nodes = nodes;
    return n;
}

fn parentOf(n: *const Nodes, i: usize, skipped: Set) ?usize {
    var at = i;
    // A game can parent two entities to each other
    for (0..n.all.len) |_| {
        const one = &n.all[at];
        if (one.parent == one.entity) return null;
        at = n.places.get(one.parent) orelse return null;
        if (!skipped.contains(one.parent)) return at;
    }
    return null;
}

pub fn of(n: *const Nodes, entity: W.EntityId) ?*const W.EntityInfo {
    return &n.all[n.places.get(entity) orelse return null];
}

pub fn parent(n: *const Nodes, entity: W.EntityId) ?W.EntityId {
    const up = n.nodes[n.places.get(entity) orelse return null].parent orelse return null;
    return n.all[up].entity;
}

pub fn children(n: *const Nodes, i: usize) Children {
    return .{ .nodes = n.nodes, .at = n.nodes[i].first };
}

pub const Children = struct {
    nodes: []const Node,
    at: ?usize,

    pub fn next(c: *Children) ?usize {
        const at = c.at orelse return null;
        c.at = c.nodes[at].next;
        return at;
    }
};

/// Goes up through the rows above `key`, using `tree`'s `above`.
pub fn over(tree: anytype, key: u64) Over(@TypeOf(tree)) {
    return .{ .tree = tree, .at = key };
}

pub fn Over(comptime Tree: type) type {
    return struct {
        tree: Tree,
        at: u64,

        /// Deeper than any tree, unless a game parents two entities to each other.
        left: u32 = 1024,

        pub fn next(o: *@This()) ?u64 {
            if (o.left == 0) return null;
            o.left -= 1;
            o.at = o.tree.above(o.at) orelse return null;
            return o.at;
        }
    };
}

const tests = struct {
    fn info(entity: u64, up: u64) W.EntityInfo {
        var one = std.mem.zeroes(W.EntityInfo);
        one.entity = @fromBackingInt(entity);
        one.parent = @fromBackingInt(up);
        return one;
    }

    test "children are in order, and what's under a skipped one is under its parent" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var skipped: Set = .empty;
        try skipped.put(a, @fromBackingInt(3), {});
        const n: Nodes = try .copy(a, &.{ info(1, 1), info(2, 1), info(3, 2), info(4, 3), info(5, 2), info(6, 9) }, skipped);
        var in = n.children(1);
        try std.testing.expectEqual(3, in.next());
        try std.testing.expectEqual(4, in.next());
        try std.testing.expectEqual(null, in.next());
        try std.testing.expectEqual(@as(W.EntityId, @fromBackingInt(2)), n.parent(@fromBackingInt(4)));
        try std.testing.expectEqual(null, n.parent(@fromBackingInt(3)));
        try std.testing.expectEqual(null, n.parent(@fromBackingInt(6)));
    }

    test "two under each other don't go on for ever" {
        const Ring = struct {
            fn above(_: @This(), key: u64) ?u64 {
                return 1 - key;
            }
        };
        var up = over(Ring{}, 0);
        var n: usize = 0;
        while (up.next()) |_| n += 1;
        try std.testing.expectEqual(1024, n);
    }
};

test {
    _ = tests;
}
