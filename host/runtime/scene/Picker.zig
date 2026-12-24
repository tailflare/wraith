//! `Wraith.Picker`: an ordered selection of entities and parts, owned by one plugin. Can be shared.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Picker = @This();

scene: *Scene,
thing: Things.Thing,
lock: os.sync.Mutex = .{},

/// The last is the active one.
picks: std.ArrayList(W.Pick) = .empty,

changed_times: u64 = 0,
watches: Things.Watches(Tasks.Work),

pub fn create(p: *PluginScene) error{ OutOfMemory, Closing }!*Picker {
    const a = p.scene.a;
    const x = try a.create(Picker);
    errdefer a.destroy(x);
    x.* = .{ .scene = p.scene, .thing = .{ .things = p.things, .end = end, .destroy = destroy }, .watches = .{ .of = &x.thing } };
    try p.things.add(&x.thing);
    return x;
}

pub fn drop(x: *Picker) void {
    x.thing.drop();
}

fn end(_: *Things.Thing) void {}

/// Once everything that watches it is gone too.
fn destroy(t: *Things.Thing) void {
    const x = t.as(Picker);
    const a = x.scene.a;
    x.picks.deinit(a);
    x.watches.deinit(a);
    a.destroy(x);
}

fn is(x: W.Pick, y: W.Pick) bool {
    return x.entity == y.entity and x.part.get() == y.part.get();
}

fn find(all_: []const W.Pick, pick: W.Pick) ?usize {
    for (all_, 0..) |p, i| if (is(p, pick)) return i;
    return null;
}

pub fn all(x: *Picker) skry.ConstSlice(W.Pick) {
    const a = Answers.fresh() catch return .empty;
    return .from(x.there(a) catch return .empty);
}

/// The selected ones that still exist, in `a`.
fn there(x: *Picker, a: std.mem.Allocator) error{OutOfMemory}![]const W.Pick {
    x.lock.lock();
    defer x.lock.unlock();
    const out = try a.alloc(W.Pick, x.picks.items.len);
    var n: usize = 0;
    for (x.picks.items) |p| if (if (p.part.get()) |part| x.scene.hasPart(p.entity, part) else x.scene.has(p.entity)) {
        out[n] = p;
        n += 1;
    };
    return out[0..n];
}

pub fn set(x: *Picker, picks: []const W.Pick) void {
    if (x.put(picks) catch return x.say("out of memory to pick", .{})) x.watches.tell({}, Things.anyWatch);
}

/// Returns whether the selection changed.
fn put(x: *Picker, picks: []const W.Pick) error{OutOfMemory}!bool {
    const a = x.scene.a;
    var to: std.ArrayList(W.Pick) = .empty;
    defer to.deinit(a);
    for (picks) |p| if (find(to.items, p) == null) try to.append(a, p);
    x.lock.lock();
    defer x.lock.unlock();
    const same = to.items.len == x.picks.items.len and for (to.items, x.picks.items) |p, q| {
        if (!is(p, q)) break false;
    } else true;
    if (!same) {
        std.mem.swap(std.ArrayList(W.Pick), &to, &x.picks);
        x.changed_times += 1;
    }
    return !same;
}

pub fn toggle(x: *Picker, pick: W.Pick) void {
    {
        x.lock.lock();
        defer x.lock.unlock();
        if (find(x.picks.items, pick)) |i| {
            _ = x.picks.orderedRemove(i);
        } else x.picks.append(x.scene.a, pick) catch return x.say("out of memory to pick", .{});
        x.changed_times += 1;
    }
    x.watches.tell({}, Things.anyWatch);
}

pub fn changes(x: *Picker) u64 {
    x.lock.lock();
    defer x.lock.unlock();
    return x.changed_times;
}

fn say(x: *Picker, comptime fmt: []const u8, args: anytype) void {
    x.scene.log.print(.err, x.thing.things.id, fmt, args);
}

pub fn changed(x: *Picker, heard: Tasks.Work) Skry.Owned {
    return x.watches.add(x.scene.a, x.thing.things, heard) catch {
        heard.drop();
        return .none;
    };
}
