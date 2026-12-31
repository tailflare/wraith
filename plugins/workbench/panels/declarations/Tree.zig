//! Declarations as a tree, by source then name: `Game.Combat.Player` is under `Game` and `Combat`. Only rebuilt when the filter or sort changes.

const std = @import("std");
const W = @import("wraith").Wraith;
const keyOf = @import("plugins_shared").Rows.keyOf;

const Listing = @import("Listing.zig");

const Tree = @This();

/// A declaration, and the source it's from.
pub const Item = struct {
    from: *const W.TypeSourceInfo,
    is: *const W.Declared,

    /// The same wherever it's shown.
    pub fn key(x: Item) u64 {
        return keyOf(.{ x.from.id.slice(), x.is.name.slice() });
    }
};

pub const Node = struct {
    key: u64,

    /// The last part of its name.
    label: []const u8,

    /// Which of the items it is, if it's more than a namespace.
    item: ?u32 = null,

    /// Where they're from, not a namespace.
    group: bool = false,

    parent: ?u32 = null,
    first: ?u32 = null,
    last: ?u32 = null,
    next: ?u32 = null,

    /// Declarations under it.
    count: u32 = 0,
};

a: std.mem.Allocator,

/// The first holds the top ones.
nodes: std.ArrayList(Node) = .empty,
by_key: std.hash_map.Auto(u64, u32) = .empty,
sorting: std.ArrayList(u32) = .empty,

pub fn deinit(t: *Tree) void {
    t.nodes.deinit(t.a);
    t.by_key.deinit(t.a);
    t.sorting.deinit(t.a);
}

/// Makes a tree of `items`. Each namespace's own come after its child namespaces, sorted by `less(ctx, a, b)`. Groups keep their order.
pub fn build(t: *Tree, items: []const Item, ctx: anytype, comptime less: fn (@TypeOf(ctx), Item, Item) bool) !void {
    t.nodes.clearRetainingCapacity();
    t.by_key.clearRetainingCapacity();
    try t.nodes.append(t.a, .{ .key = 0, .label = "" });
    for (items, 0..) |x, i| try t.add(x, @intCast(i));
    const Order = struct {
        nodes: []const Node,
        items: []const Item,
        ctx: @TypeOf(ctx),

        fn before(o: @This(), a: u32, b: u32) bool {
            const x = o.nodes[a];
            const y = o.nodes[b];
            if ((x.item == null) != (y.item == null)) return x.item == null;
            if (x.item == null) return std.ascii.lessThanIgnoreCase(x.label, y.label);
            return less(o.ctx, o.items[x.item.?], o.items[y.item.?]);
        }
    };
    for (t.nodes.items[1..]) |*n| {
        if (n.first == n.last) continue;
        t.sorting.clearRetainingCapacity();
        var kid = n.first;
        // Plugins' stay as they came too
        if (t.nodes.items[kid.?].group) continue;
        while (kid) |k| : (kid = t.nodes.items[k].next) try t.sorting.append(t.a, k);
        const kids = t.sorting.items;
        std.mem.sort(u32, kids, Order{ .nodes = t.nodes.items, .items = items, .ctx = ctx }, Order.before);
        n.first = kids[0];
        n.last = kids[kids.len - 1];
        for (kids, 0..) |k, i| t.nodes.items[k].next = if (i + 1 < kids.len) kids[i + 1] else null;
    }
}

fn add(t: *Tree, x: Item, i: u32) !void {
    const group = try t.groupOf(x.from);
    const name = x.is.name.slice();
    var parent = group;
    var parts: Parts = .of(x.from, name);
    var part = parts.next() orelse return;
    while (parts.next()) |after| : (part = after) {
        const in = name[0..part.end];
        // Inside its type, or else its namespace
        const inside = keyOf(.{ x.from.id.slice(), in });
        parent = try t.at(parent, if (t.by_key.contains(inside)) inside else namespaceKey(x.from, in), name[part.start..part.end]);
    }
    // A namespace it names becomes it, but a second of one name is another
    var n = try t.at(parent, x.key(), name[part.start..part.end]);
    if (t.nodes.items[n].item != null) n = try t.make(parent, keyOf(.{ x.key(), i }), name[part.start..part.end]);
    t.nodes.items[n].item = i;
    var up: ?u32 = parent;
    while (up) |u| : (up = t.nodes.items[u].parent) t.nodes.items[u].count += 1;
}

fn at(t: *Tree, parent: u32, key: u64, label: []const u8) !u32 {
    if (t.by_key.get(key)) |n| return n;
    const n = try t.make(parent, key, label);
    try t.by_key.put(t.a, key, n);
    return n;
}

fn make(t: *Tree, parent: u32, key: u64, label: []const u8) !u32 {
    const n: u32 = @intCast(t.nodes.items.len);
    try t.nodes.append(t.a, .{ .key = key, .label = label, .parent = parent });
    const p = &t.nodes.items[parent];
    if (p.last) |l| t.nodes.items[l].next = n else p.first = n;
    p.last = n;
    return n;
}

fn groupOf(t: *Tree, from: *const W.TypeSourceInfo) !u32 {
    const top = try t.at(0, originKey(from.origin), originName(from.origin));
    t.nodes.items[top].group = true;
    if (!severalOf(from.origin)) return top;
    const n = try t.at(top, sourceKey(from), from.title.slice());
    t.nodes.items[n].group = true;
    return n;
}

/// For origins with several sources, each with its own group.
fn severalOf(origin: W.TypeOrigin) bool {
    return origin == .plugin or origin == .runtime;
}

/// The project's files share theirs.
fn namespaceKey(from: *const W.TypeSourceInfo, name: []const u8) u64 {
    return keyOf(.{ if (from.origin == .project) Listing.project else from.id.slice(), name });
}

fn originKey(origin: W.TypeOrigin) u64 {
    return keyOf(.{ @as([]const u8, "origin"), @as(i32, @backingInt(origin)) });
}

fn sourceKey(from: *const W.TypeSourceInfo) u64 {
    return keyOf(.{ @as([]const u8, "source"), from.id.slice() });
}

pub fn originName(origin: W.TypeOrigin) [:0]const u8 {
    return switch (origin) {
        .project => "Project",
        .plugin => "Plugins",
        .wraith => "Wraith",
        .runtime => "Runtimes",
        _ => "Other",
    };
}

/// The last part of `name`.
pub fn shortOf(name: []const u8) []const u8 {
    var parts: Parts = .{ .name = name };
    var last = name;
    while (parts.next()) |part| last = name[part.start..part.end];
    return last;
}

/// The keys of what `name` can be in, outermost first: each as a namespace, and as a type.
pub const Around = struct {
    from: *const W.TypeSourceInfo,
    name: []const u8,
    parts: Parts,
    given: u2 = 0,
    type: ?u64 = null,

    pub fn of(from: *const W.TypeSourceInfo, name: []const u8) Around {
        return .{ .from = from, .name = name, .parts = .of(from, name) };
    }

    pub fn next(x: *Around) ?u64 {
        if (x.given == 0) {
            x.given = 1;
            return originKey(x.from.origin);
        }
        if (x.given == 1) {
            x.given = 2;
            if (severalOf(x.from.origin)) return sourceKey(x.from);
        }
        if (x.type) |key| {
            x.type = null;
            return key;
        }
        const part = x.parts.next() orelse return null;
        if (part.end == x.name.len) return null;
        const in = x.name[0..part.end];
        const as_namespace = namespaceKey(x.from, in);
        const as_type = keyOf(.{ x.from.id.slice(), in });
        if (as_type != as_namespace) x.type = as_type;
        return as_namespace;
    }
};

/// A name's parts. Dots split it, but not inside `<>`, `[]` or `()`, so generics stay whole.
const Parts = struct {
    name: []const u8,
    at: usize = 0,

    const Part = struct { start: usize, end: usize };

    /// Without what its group says already, `Wraith.` or `Project.`.
    fn of(from: *const W.TypeSourceInfo, name: []const u8) Parts {
        const said: []const u8 = switch (from.origin) {
            .wraith => "Wraith.",
            .project => "Project.",
            else => "",
        };
        return .{ .name = name, .at = if (std.mem.startsWith(u8, name, said) and name.len > said.len) said.len else 0 };
    }

    fn next(p: *Parts) ?Part {
        while (p.at < p.name.len) {
            const start = p.at;
            var depth: u32 = 0;
            var i = start;
            while (i < p.name.len) : (i += 1) switch (p.name[i]) {
                '<', '[', '(' => depth += 1,
                '>', ']', ')' => depth -|= 1,
                '.' => if (depth == 0) break,
                else => {},
            };
            p.at = i + 1;
            if (i > start) return .{ .start = start, .end = i };
        }
        return null;
    }
};

const tests = struct {
    const testing = std.testing;

    fn infoOf(id: []const u8, origin: W.TypeOrigin) W.TypeSourceInfo {
        return .{ .id = .from(id), .title = .from(id), .origin = origin };
    }

    fn byName(_: void, a: Item, b: Item) bool {
        return std.ascii.lessThanIgnoreCase(a.is.name.slice(), b.is.name.slice());
    }

    /// Checks every node's label, indented by depth, and its count.
    fn expect(t: *const Tree, wanted: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try say(t, &out.writer, 0, 0);
        try testing.expectEqualStrings(wanted, out.written());
    }

    fn say(t: *const Tree, w: *std.Io.Writer, n: u32, depth: usize) !void {
        var next = t.nodes.items[n].first;
        while (next) |k| : (next = t.nodes.items[k].next) {
            const x = t.nodes.items[k];
            try w.splatByteAll(' ', depth);
            try w.print("{s}{s} {d}\n", .{ x.label, if (x.item == null) "/" else "", x.count });
            try say(t, w, k, depth + 1);
        }
    }

    test "by where they're from, then namespace, with a type's inside under it" {
        const mono = infoOf("mono", .runtime);
        const one = infoOf("one", .plugin);
        const two = infoOf("two", .plugin);
        const inside = infoOf("wraith", .wraith);
        const declared = struct {
            fn declared(comptime name: []const u8) *const W.Declared {
                return &struct {
                    const is: W.Declared = .{ .name = .{ .ptr = name.ptr, .len = name.len }, .kind = .structure, .doc = .empty, .file = .empty, .size = .from(null) };
                }.is;
            }
        }.declared;
        const items = [_]Item{
            .{ .from = &one, .is = declared("Shared.A") },
            .{ .from = &two, .is = declared("Shared.A") },
            .{ .from = &inside, .is = declared("Wraith.Ui.Button") },
            .{ .from = &mono, .is = declared("Game.Player.Stats") },
            .{ .from = &mono, .is = declared("Game.Player") },
            .{ .from = &mono, .is = declared("Game.Enemy") },
            .{ .from = &mono, .is = declared("Game.Enemy") },
            .{ .from = &mono, .is = declared("Game.Items.List<System.Int32>") },
        };
        var t: Tree = .{ .a = testing.allocator };
        defer t.deinit();
        try t.build(&items, {}, byName);
        try expect(&t,
            \\Plugins/ 2
            \\ one/ 1
            \\  Shared/ 1
            \\   A 0
            \\ two/ 1
            \\  Shared/ 1
            \\   A 0
            \\Wraith/ 1
            \\ Ui/ 1
            \\  Button 0
            \\Runtimes/ 5
            \\ mono/ 5
            \\  Game/ 5
            \\   Items/ 1
            \\    List<System.Int32> 0
            \\   Enemy 0
            \\   Enemy 0
            \\   Player 1
            \\    Stats 0
            \\
        );

        // Files of the project's share its namespaces, but each has its own types
        const public = infoOf("project", .project);
        const file = infoOf("project/a.wrs", .project);
        const other = infoOf("project/b.wrs", .project);
        var project: Tree = .{ .a = testing.allocator };
        defer project.deinit();
        try project.build(&.{
            .{ .from = &public, .is = declared("Game.Player") },
            .{ .from = &file, .is = declared("Game.Enemy") },
            .{ .from = &file, .is = declared("Game.Enemy.Stats") },
            .{ .from = &other, .is = declared("Game.Enemy") },
            .{ .from = &other, .is = declared("Hello") },
        }, {}, byName);
        try expect(&project,
            \\Project/ 5
            \\ Game/ 4
            \\  Enemy 1
            \\   Stats 0
            \\  Enemy 0
            \\  Player 0
            \\ Hello 0
            \\
        );
        var to_stats: Around = .of(&file, "Game.Enemy.Stats");
        var found: u32 = 0;
        while (to_stats.next()) |key| found += @intFromBool(project.by_key.contains(key));
        try testing.expectEqual(3, found);

        // Its parents are the ones to expand
        var around: Around = .of(&mono, "Game.Player.Stats");
        var up: [4]u64 = undefined;
        for (&up) |*key| key.* = around.next().?;
        try testing.expectEqual(null, around.next());
        for (up, [_][]const u8{ "Runtimes", "mono", "Game", "Player" }) |key, label| try testing.expectEqualStrings(label, t.nodes.items[t.by_key.get(key).?].label);
    }
};

test {
    _ = tests;
}
