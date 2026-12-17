//! `Wraith.Picker`: an ordered selection of entities and parts, owned by one plugin. Can be shared.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Picker = @This();

const Changed = @typeInfo(@TypeOf(W.Picker.changed)).@"fn".param_types[1].?;

scene: *Scene,
thing: Things.Thing,
lock: os.sync.Mutex = .{},

/// The last is the active one.
picks: std.ArrayList(W.Pick) = .empty,
revised: u64 = 0,
watches: std.ArrayList(*Watch) = .empty,

pub fn create(p: *PluginScene) error{ OutOfMemory, Closing }!*Picker {
    const a = p.scene.a;
    const x = try a.create(Picker);
    errdefer a.destroy(x);
    x.* = .{ .scene = p.scene, .thing = .{ .things = p.things, .end = end, .destroy = destroy } };
    try p.things.add(&x.thing);
    return x;
}

pub fn drop(x: *Picker) void {
    x.thing.drop();
}

fn of(t: *Things.Thing) *Picker {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn end(_: *Things.Thing) void {}

/// Once everything that watches it is gone too.
fn destroy(t: *Things.Thing) void {
    const x = of(t);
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

pub fn set(x: *Picker, picks: skry.ConstSlice(W.Pick)) void {
    if (x.put(picks.slice()) catch return x.say("out of memory to pick", .{})) x.tell();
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
        x.revised += 1;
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
        x.revised += 1;
    }
    x.tell();
}

pub fn revision(x: *Picker) u64 {
    x.lock.lock();
    defer x.lock.unlock();
    return x.revised;
}

fn say(x: *Picker, comptime fmt: []const u8, args: anytype) void {
    x.scene.log.print(.err, x.thing.things.id, fmt, args);
}

/// Each that watches it is told with no lock held, so it can pick too.
fn tell(x: *Picker) void {
    while (true) {
        const w = blk: {
            x.lock.lock();
            defer x.lock.unlock();
            for (x.watches.items) |w| if (w.told != x.revised) {
                w.told = x.revised;
                w.thing.ref();
                break :blk w;
            };
            return;
        };
        defer w.thing.unref();
        if (!w.run.enter()) continue;
        defer w.run.leave();
        w.run.func.call(.{});
    }
}

pub fn changed(x: *Picker, run: Changed) Skry.Owned {
    return .from(Watch.create(x, run) catch {
        run.drop();
        return .none;
    });
}

const Watch = struct {
    picker: *Picker,
    thing: Things.Thing,
    run: Things.Callback(Changed),

    /// The revision it last heard of. Under the picker's lock.
    told: u64,

    fn create(x: *Picker, run: Changed) error{ OutOfMemory, Closing }!*Watch {
        const a = x.scene.a;
        const things = x.thing.things;
        const w = try a.create(Watch);
        errdefer a.destroy(w);
        // Its holder's reference, and the picker's
        w.* = .{ .picker = x, .thing = .{ .things = things, .end = over, .destroy = gone, .refs = .init(2) }, .run = .init(things, run), .told = undefined };
        errdefer w.run.forget();
        x.lock.lock();
        defer x.lock.unlock();
        w.told = x.revised;
        try x.watches.ensureUnusedCapacity(a, 1);
        try things.add(&w.thing);
        x.watches.appendAssumeCapacity(w);
        x.thing.ref();
        return w;
    }

    pub fn drop(w: *Watch) void {
        w.thing.drop();
    }

    fn from(t: *Things.Thing) *Watch {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn over(t: *Things.Thing) void {
        const w = from(t);
        const x = w.picker;
        {
            x.lock.lock();
            defer x.lock.unlock();
            _ = x.watches.orderedRemove(std.mem.findScalar(*Watch, x.watches.items, w).?);
        }
        w.run.end();
        t.unref();
    }

    fn gone(t: *Things.Thing) void {
        const w = from(t);
        const x = w.picker;
        x.scene.a.destroy(w);
        x.thing.unref();
    }
};
