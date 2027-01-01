//! What plugins provide, listed until dropped. Each setting has an entry too.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Providers = @This();

a: Allocator,
lock: os.sync.Mutex = .{},

/// Oldest first.
all: std.DoublyLinkedList = .{},

/// Goes up when an entry comes or goes.
changes: os.atomic.Value(u32) = .init(0),

pub const What = struct {
    kind: W.ProviderKind,

    /// The full name of its type, or its own.
    name: []const u8,

    /// The game doesn't need this kind, which hides earlier ones.
    is_none: bool = false,
};

pub const Item = struct {
    things: *const Things,
    what: What,

    /// Null for a setting.
    thing: ?*Things.Thing = null,

    node: std.DoublyLinkedList.Node = .{},

    fn of(n: *std.DoublyLinkedList.Node) *Item {
        return @fieldParentPtr("node", n);
    }
};

/// Call once plugins are gone. Frees what stuck plugins left too.
pub fn deinit(p: *Providers) void {
    while (p.all.popFirst()) |n| p.free(.of(n));
}

/// For `put` or `free`. Null for Wraith's own plugin. Copies the name.
pub fn make(p: *Providers, things: *const Things, what: What) error{OutOfMemory}!?*Item {
    if (things.id.len == 0) return null;
    const x = try p.a.create(Item);
    errdefer p.a.destroy(x);
    x.* = .{ .things = things, .what = what };
    x.what.name = try p.a.dupe(u8, what.name);
    return x;
}

pub fn free(p: *Providers, x: *Item) void {
    p.a.free(x.what.name);
    p.a.destroy(x);
}

/// Call `moved` after, without the plugin's lock.
pub fn put(p: *Providers, x: *Item) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.all.append(&x.node);
}

/// Frees it too. Call `moved` after, as for `put`.
pub fn remove(p: *Providers, x: *Item) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        p.all.remove(&x.node);
    }
    p.free(x);
}

pub fn moved(p: *Providers) void {
    _ = p.changes.fetchAdd(1, .release);
}

/// Newest first, in `a`. All for null.
pub fn list(p: *Providers, a: Allocator, name: ?[]const u8) error{OutOfMemory}![]const W.Provider {
    var out: std.ArrayList(W.Provider) = .empty;
    p.lock.lock();
    defer p.lock.unlock();
    var at = p.all.last;
    while (at) |n| : (at = n.prev) {
        const x: *Item = .of(n);
        if (name) |wanted| if (!std.mem.eql(u8, x.what.name, wanted)) continue;
        if (!isCounted(x)) continue;
        const things = x.things;
        const id = if (things.plugin.len > 0) things.plugin else things.id;
        try out.append(a, .{
            .plugin = .from(try a.dupe(u8, id)),
            .title = .from(try a.dupe(u8, if (things.title.len > 0) things.title else id)),
            .kind = x.what.kind,
            .name = .from(try a.dupe(u8, x.what.name)),
        });
    }
    return out.items;
}

/// The newest, with a reference.
pub fn find(p: *Providers, kind: W.ProviderKind, plugin: []const u8, name: []const u8) ?*Things.Thing {
    p.lock.lock();
    defer p.lock.unlock();
    var at = p.all.last;
    while (at) |n| : (at = n.prev) {
        const x: *Item = .of(n);
        if (x.what.kind != kind or !std.mem.eql(u8, x.things.id, plugin) or !std.mem.eql(u8, x.what.name, name)) continue;
        const t = x.thing orelse continue;
        t.ref();
        return t;
    }
    return null;
}

pub fn has(p: *Providers, name: []const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    var at = p.all.last;
    while (at) |n| : (at = n.prev) {
        const x: *Item = .of(n);
        if (std.mem.eql(u8, x.what.name, name) and isCounted(x)) return true;
    }
    return false;
}

/// No newer entry says there's no need. Under the lock.
fn isCounted(x: *Item) bool {
    if (x.what.is_none) return false;
    var at = x.node.next;
    while (at) |n| : (at = n.next) {
        const y: *Item = .of(n);
        if (y.what.is_none and y.what.kind == x.what.kind and std.mem.eql(u8, y.what.name, x.what.name)) return false;
    }
    return true;
}

// For one plugin

/// The result lasts as long as the task's answers.
pub fn answer(p: *Providers, name: ?[]const u8) skry.ConstSlice(W.Provider) {
    const a = @import("game/Answers.zig").fresh() catch return .empty;
    return .from(p.list(a, name) catch return .empty);
}

const tests = struct {
    const Harness = @import("Harness.zig");
    const testing = std.testing;

    /// For tests, with nothing to end.
    const Held = struct {
        thing: Things.Thing,

        fn add(things: *Things, what: What) !*Held {
            const x = try testing.allocator.create(Held);
            errdefer testing.allocator.destroy(x);
            x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy } };
            try things.addProviding(&x.thing, what);
            return x;
        }

        fn end(_: *Things.Thing) void {}

        fn destroy(t: *Things.Thing) void {
            testing.allocator.destroy(@as(*Held, @fieldParentPtr("thing", t)));
        }
    };

    test "what's registered is listed till it's dropped or its plugin unloads" {
        var h: Harness = undefined;
        try h.init(false);
        defer h.deinit();
        const p = &h.display.providers;
        const first, const second = .{ &h.plugins[0].things, &h.plugins[1].things };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try Held.add(second, .{ .kind = .phase, .name = "Example.Tick" });
        const mine = try Held.add(first, .{ .kind = .applies, .name = "Example.Hide" });
        _ = try Held.add(second, .{ .kind = .applies, .name = "Example.Hide" });
        const both = try p.list(a, "Example.Hide");
        try testing.expectEqual(2, both.len);
        try testing.expectEqualStrings("example.second", both[0].plugin.slice());
        try testing.expectEqualStrings("example.first", both[1].plugin.slice());
        try testing.expectEqual(3, (try p.list(a, null)).len);

        // It hides only earlier entries of its kind
        const none = try Held.add(first, .{ .kind = .applies, .name = "Example.Hide", .is_none = true });
        try testing.expect(!p.has("Example.Hide") and p.has("Example.Tick"));
        none.thing.drop();
        mine.thing.drop();
        try testing.expectEqual(1, (try p.list(a, "Example.Hide")).len);
        h.plugins[1].unload();
        try testing.expectEqual(0, (try p.list(a, null)).len);
    }
};

test {
    _ = tests;
}
