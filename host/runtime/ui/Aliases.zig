const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Aliases = @This();

a: Allocator,
lock: os.sync.Mutex = .{},

/// Newest last.
all: std.ArrayList(*Added) = .empty,

changes: os.atomic.Value(u64) = .init(0),

pub fn init(a: Allocator) Aliases {
    return .{ .a = a };
}

pub fn deinit(s: *Aliases) void {
    s.all.deinit(s.a);
}

/// Behind a `Skry.Owned`.
pub const Added = struct {
    thing: Things.Thing,
    of: *Aliases,

    /// Its `NameSet`'s full name.
    set: []const u8,

    aliases: std.hash_map.String([]const u8) = .empty,

    /// Holds all of its text.
    arena: std.heap.ArenaAllocator,

    pub fn drop(x: *Added) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Added);
        {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            _ = x.of.all.orderedRemove(std.mem.findScalar(*Added, x.of.all.items, x).?);
        }
        _ = x.of.changes.fetchAdd(1, .release);
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Added);
        const a = x.of.a;
        x.arena.deinit();
        a.destroy(x);
    }
};

/// Copies what it's given.
pub fn add(s: *Aliases, things: *Things, set: []const u8, aliases: []const W.Alias) error{ OutOfMemory, Closing }!*Added {
    const a = s.a;
    const x = try a.create(Added);
    errdefer a.destroy(x);
    // For the holder, and the list
    x.* = .{ .thing = .{ .things = things, .end = Added.end, .destroy = Added.destroy, .refs = .init(2) }, .of = s, .set = undefined, .arena = .init(a) };
    errdefer x.arena.deinit();
    const text = x.arena.allocator();
    x.set = try text.dupe(u8, set);
    for (aliases) |one| try x.aliases.put(text, try text.dupe(u8, one.name.slice()), try text.dupe(u8, one.alias.slice()));
    {
        s.lock.lock();
        defer s.lock.unlock();
        try s.all.ensureUnusedCapacity(a, 1);
        try things.add(&x.thing);
        s.all.appendAssumeCapacity(x);
    }
    _ = s.changes.fetchAdd(1, .release);
    return x;
}

/// In `a`.
pub fn find(s: *Aliases, a: Allocator, set: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    var i = s.all.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.all.items[i];
        if (!std.mem.eql(u8, x.set, set)) continue;
        if (x.aliases.get(name)) |alias| return try a.dupe(u8, alias);
    }
    return null;
}
