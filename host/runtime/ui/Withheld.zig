//! `Wraith.Tools.withhold`: the tools plugins keep closed, and why.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Docked = @import("Docked.zig");
const Things = @import("../Things.zig");
const Skry = wraith.Skry;

const Withheld = @This();

a: std.mem.Allocator,
lock: os.sync.Mutex = .{},
all: std.ArrayList(*One) = .empty,

const One = struct {
    thing: Things.Thing,
    plugin: []const u8,
    key: []const u8,
    why: ?[]const u8,

    pub fn drop(x: *One) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(One);
        const display = t.things.display;
        {
            const w = &display.withheld;
            w.lock.lock();
            defer w.lock.unlock();
            _ = w.all.orderedRemove(std.mem.findScalar(*One, w.all.items, x).?);
        }
        tell(t.things, x.plugin, x.key);
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(One);
        const a = t.things.display.withheld.a;
        a.free(x.plugin);
        a.free(x.key);
        if (x.why) |why| a.free(why);
        a.destroy(x);
    }

    fn isOf(x: *const One, plugin: []const u8, key: []const u8) bool {
        return std.mem.eql(u8, x.plugin, plugin) and std.mem.eql(u8, x.key, key);
    }
};

/// Call once no plugins are left.
pub fn deinit(w: *Withheld) void {
    w.all.deinit(w.a);
}

pub fn add(things: *Things, plugin: []const u8, key: []const u8, why: ?[]const u8) Skry.Owned {
    const x = create(things, plugin, key, why) catch |err| {
        if (err == error.OutOfMemory) things.say("out of memory to withhold {s}", .{plugin});
        return .none;
    };
    tell(things, plugin, key);
    return .from(x);
}

fn create(things: *Things, plugin: []const u8, key: []const u8, why: ?[]const u8) error{ OutOfMemory, Closing }!*One {
    const w = &things.display.withheld;
    const a = w.a;
    const x = try a.create(One);
    errdefer a.destroy(x);
    const plugin_copy = try a.dupe(u8, plugin);
    errdefer a.free(plugin_copy);
    const key_copy = try a.dupe(u8, key);
    errdefer a.free(key_copy);
    const why_copy = if (why) |text| try a.dupe(u8, text) else null;
    errdefer if (why_copy) |text| a.free(text);
    x.* = .{ .thing = .{ .things = things, .end = One.end, .destroy = One.destroy }, .plugin = plugin_copy, .key = key_copy, .why = why_copy };
    w.lock.lock();
    defer w.lock.unlock();
    try w.all.ensureUnusedCapacity(a, 1);
    try things.add(&x.thing);
    w.all.appendAssumeCapacity(x);
    return x;
}

fn tell(things: *Things, plugin: []const u8, key: []const u8) void {
    const t = things.display.providers.find(.tool, plugin, key) orelse return;
    defer t.unref();
    t.as(Docked).followWithheld();
}

pub fn has(w: *Withheld, plugin: []const u8, key: []const u8) bool {
    w.lock.lock();
    defer w.lock.unlock();
    return for (w.all.items) |x| {
        if (x.isOf(plugin, key)) break true;
    } else false;
}

pub const Found = struct {
    /// Allocated as given to `find`. Null if no plugin gave a reason.
    why: ?[]const u8,
};

pub fn find(w: *Withheld, a: std.mem.Allocator, plugin: []const u8, key: []const u8) error{OutOfMemory}!?Found {
    w.lock.lock();
    defer w.lock.unlock();
    var first: ?*const One = null;
    for (w.all.items) |x| if (x.isOf(plugin, key)) {
        if (x.why == null) return .{ .why = null };
        if (first == null) first = x;
    }
    const x = first orelse return null;
    return .{ .why = try a.dupe(u8, x.why.?) };
}
