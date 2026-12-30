//! `Wraith.PictureCache`: a plugin's pictures by key, each loaded as it's first drawn.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const math = @import("lib_math");
const Things = @import("../Things.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const PictureCache = @This();
const Vec2f = math.Vec2f;
const gpa = usage.heap.named("images");

/// One that hasn't been drawn for this long goes.
const unused_ns = 10 * std.time.ns_per_s;

/// How often to look for those, while any are drawn.
const tidy_ns = std.time.ns_per_s;

/// One that's waiting and hasn't been drawn for this long isn't loaded.
const passed_ns = std.time.ns_per_s;

pub const Load = @typeInfo(@TypeOf(W.Images.pictureCache)).@"fn".param_types[1].?;

thing: Things.Thing,
loads: Things.Callback(Load),

lock: os.sync.Mutex = .{},

all: std.hash_map.Auto(u64, Entry) = .empty,

/// Keys to load, the newest last, which goes first.
waiting: std.ArrayList(u64) = .empty,

is_loading: bool = false,
is_over: bool = false,
tidied_at: u64 = 0,

/// Tells one that's forgotten as it loads from the same key's next.
made: u64 = 0,

const Entry = struct {
    picture: Ui.Picture = .none,
    drawn_at: u64,
    made: u64,
};

/// Owns `load` once made.
pub fn create(things: *Things, load: Load) error{ OutOfMemory, Closing }!W.PictureCache {
    const c = try gpa.create(PictureCache);
    errdefer gpa.destroy(c);
    c.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .loads = .init(things, load) };
    errdefer c.loads.forget();
    try things.add(&c.thing);
    return .from(c);
}

fn end(t: *Things.Thing) void {
    const c = t.as(PictureCache);
    {
        c.lock.lock();
        defer c.lock.unlock();
        c.is_over = true;
        c.waiting.clearRetainingCapacity();
    }
    c.loads.end();
    c.lock.lock();
    defer c.lock.unlock();
    var it = c.all.valueIterator();
    while (it.next()) |x| x.picture.drop();
    c.all.clearRetainingCapacity();
}

fn destroy(t: *Things.Thing) void {
    const c = t.as(PictureCache);
    c.all.deinit(gpa);
    c.waiting.deinit(gpa);
    gpa.destroy(c);
}

// `Wraith.PictureCache`

pub fn drop(c: *PictureCache) void {
    c.thing.drop();
}

pub fn draw(c: *PictureCache, d: Ui.Draw, key: u64, at: Vec2f, room: Vec2f) bool {
    c.lock.lock();
    defer c.lock.unlock();
    const picture = c.find(key, os.time.nanos());
    if (picture.table == null) return false;
    const size = picture.size();
    if (size.x < 1 or size.y < 1) return false;
    const drawn = size.scale(@min(room.x / size.x, room.y / size.y));
    d.picture(picture, at.add(room.sub(drawn).scale(0.5)), drawn, 0xFFFFFFFF, false);
    return true;
}

pub fn forget(c: *PictureCache, key: u64) void {
    const was = was: {
        c.lock.lock();
        defer c.lock.unlock();
        break :was c.all.fetchRemove(key) orelse return;
    };
    was.value.picture.drop();
}

/// The one for `key`, if it's there yet. Under the lock.
fn find(c: *PictureCache, key: u64, now: u64) Ui.Picture {
    if (c.is_over) return .none;
    if (now -| c.tidied_at >= tidy_ns) c.tidy(now);
    if (c.all.getPtr(key)) |x| {
        x.drawn_at = now;
        return x.picture;
    }
    c.waiting.ensureUnusedCapacity(gpa, 1) catch return .none;
    c.made += 1;
    c.all.put(gpa, key, .{ .drawn_at = now, .made = c.made }) catch return .none;
    c.waiting.appendAssumeCapacity(key);
    if (c.is_loading) return .none;
    c.thing.ref();
    c.is_loading = c.thing.things.tasks.serve(c, loadWaiting);
    if (!c.is_loading) c.thing.unref();
    return .none;
}

fn tidy(c: *PictureCache, now: u64) void {
    c.tidied_at = now;
    // Removing may move others, so it starts again
    while (true) {
        var it = c.all.iterator();
        const key = while (it.next()) |x| {
            if (now -| x.value_ptr.drawn_at >= unused_ns) break x.key_ptr.*;
        } else return;
        c.all.fetchRemove(key).?.value.picture.drop();
    }
}

const Wanted = struct { key: u64, made: u64 };

fn next(c: *PictureCache, now: u64) ?Wanted {
    c.lock.lock();
    defer c.lock.unlock();
    while (c.waiting.pop()) |key| {
        const x = c.all.get(key) orelse continue;
        if (x.picture.table != null) continue;
        if (now -| x.drawn_at < passed_ns) return .{ .key = key, .made = x.made };
        _ = c.all.remove(key);
    }
    c.is_loading = false;
    return null;
}

/// In the plugin's task, until none are waiting.
fn loadWaiting(c: *PictureCache) void {
    defer c.thing.unref();
    while (c.next(os.time.nanos())) |wanted| {
        if (!c.loads.enter()) continue;
        const Call = struct { c: *PictureCache, wanted: Wanted };
        c.thing.things.tasks.runInGame(Call{ .c = c, .wanted = wanted }, struct {
            fn run(x: Call) void {
                x.c.put(x.wanted, x.c.loads.invoke(.{x.wanted.key}));
                // Last, as `end` waits for it
                x.c.loads.leave();
            }
        }.run);
    }
}

/// Drops `picture` if it isn't wanted any more.
fn put(c: *PictureCache, wanted: Wanted, picture: Ui.Picture) void {
    {
        c.lock.lock();
        defer c.lock.unlock();
        if (c.all.getPtr(wanted.key)) |x| if (!c.is_over and x.made == wanted.made) {
            x.picture = picture;
            return;
        };
    }
    picture.drop();
}

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    const Test = struct {
        h: Harness = undefined,

        /// Loaded, by key, and pictures there are.
        loaded: [4]os.atomic.Value(u32) = @splat(.init(0)),
        alive: os.atomic.Value(i32) = .init(0),

        /// What `load` waits for.
        goes: os.atomic.Value(bool) = .init(true),

        const Fake = struct {
            of: *Test,

            pub fn drop(x: *Fake) void {
                // So one dropped too late is noticed
                os.thread.sleepMs(5);
                _ = x.of.alive.fetchSub(1, .acq_rel);
                testing.allocator.destroy(x);
            }

            pub fn size(_: *Fake) Vec2f {
                return .{ .x = 4, .y = 4 };
            }
        };

        fn make(t: *Test, key: u64) Ui.Picture {
            while (!t.goes.load(.acquire)) os.thread.sleepMs(1);
            _ = t.loaded[@intCast(key)].fetchAdd(1, .acq_rel);
            const x = testing.allocator.create(Fake) catch return .none;
            x.* = .{ .of = t };
            _ = t.alive.fetchAdd(1, .acq_rel);
            return .from(x);
        }

        fn cache(t: *Test) !*PictureCache {
            const made = try create(&t.h.plugins[0].things, .init(t, make));
            return @ptrCast(@alignCast(made.self));
        }

        fn see(c: *PictureCache, key: u64, now: u64) bool {
            c.lock.lock();
            defer c.lock.unlock();
            return c.find(key, now).table != null;
        }

        fn settle(c: *PictureCache) !void {
            for (0..2000) |_| {
                {
                    c.lock.lock();
                    defer c.lock.unlock();
                    if (!c.is_loading) return;
                }
                os.thread.sleepMs(1);
            }
            return error.StillLoading;
        }

        fn expect(t: *Test, alive: i32, loaded: [4]u32) !void {
            try testing.expectEqual(alive, t.alive.load(.acquire));
            for (loaded, &t.loaded) |want, *got| try testing.expectEqual(want, got.load(.acquire));
        }
    };

    test "pictures are loaded once as they're drawn, and go when they aren't" {
        var t: Test = .{};
        try t.h.init(true);
        defer t.h.deinit();
        const c = try t.cache();
        const now = os.time.nanos();
        try testing.expect(!Test.see(c, 1, now));
        try Test.settle(c);
        try testing.expect(Test.see(c, 1, now));
        try testing.expect(!Test.see(c, 2, now));
        try Test.settle(c);
        try t.expect(2, .{ 0, 1, 1, 0 });

        // Only 1 is still drawn
        try testing.expect(Test.see(c, 1, now + 9 * std.time.ns_per_s));
        try testing.expect(Test.see(c, 1, now + 11 * std.time.ns_per_s));
        try t.expect(1, .{ 0, 1, 1, 0 });

        c.forget(1);
        try t.expect(0, .{ 0, 1, 1, 0 });
        try testing.expect(!Test.see(c, 1, os.time.nanos()));
        try Test.settle(c);
        try t.expect(1, .{ 0, 2, 1, 0 });
        c.drop();
        try t.expect(0, .{ 0, 2, 1, 0 });
    }

    test "a picture forgotten as it loads is dropped, and so is one loading as its cache is" {
        var t: Test = .{ .goes = .init(false) };
        try t.h.init(true);
        defer t.h.deinit();
        const c = try t.cache();
        try testing.expect(!Test.see(c, 1, os.time.nanos()));
        c.forget(1);
        try testing.expect(!Test.see(c, 1, os.time.nanos()));
        t.goes.store(true, .release);
        try Test.settle(c);
        try testing.expect(Test.see(c, 1, os.time.nanos()));
        try testing.expectEqual(1, t.alive.load(.acquire));

        t.goes.store(false, .release);
        try testing.expect(!Test.see(c, 2, os.time.nanos()));
        const Letting = struct {
            fn run(x: *Test) void {
                os.thread.sleepMs(20);
                x.goes.store(true, .release);
            }
        };
        const thread = try os.thread.spawn("letting", &t, Letting.run);
        c.drop();
        thread.join();
        try testing.expectEqual(0, t.alive.load(.acquire));
    }
};

test {
    _ = tests;
}
