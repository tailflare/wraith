//! Limits the game's frame rate: each frame waits before its present, or where a plugin says.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Pacing = @This();

/// How soon a waiting frame notices the limit's changed.
const longest_wait = 50 * std.time.ns_per_ms;

/// What waiting takes, for the timings.
time: ?*usage.timing.Record,

limits: Things.Newest(f64, unheard),

/// Where plugins have frames wait. Each has its `Pacing`.
points: Points,

/// Whether frames start late.
lates: Things.Newest(bool, unheardLate),

/// How many frames can wait for the graphics card.
queues: Things.Newest(u32, unheardQueue),

/// For what follows.
lock: os.sync.Mutex = .{},
beat: Beat = .{},
work: Work = .{},

/// When the last frame was let start, or 0.
started: u64 = 0,

const Points = Things.Newest(*Pacing, unheardPoint);

pub fn init(a: std.mem.Allocator) Pacing {
    return .{ .time = usage.timing.find("", .scope, "Waiting for the frame limit") catch null, .limits = .{ .a = a }, .points = .{ .a = a }, .lates = .{ .a = a }, .queues = .{ .a = a } };
}

pub fn deinit(p: *Pacing) void {
    p.limits.deinit();
    p.points.deinit();
    p.lates.deinit();
    p.queues.deinit();
}

fn unheard(_: ?f64) void {}

fn unheardPoint(_: ?*Pacing) void {}

fn unheardLate(_: ?bool) void {}

fn unheardQueue(_: ?u32) void {}

/// The fewest.
pub fn queued(p: *Pacing) ?u32 {
    return p.queues.best(struct {
        fn isFewer(a: u32, b: u32) bool {
            return a < b;
        }
    }.isFewer);
}

/// The lowest.
pub fn limit(p: *Pacing) ?f64 {
    return p.limits.best(isLower);
}

fn isLower(a: f64, b: f64) bool {
    return a < b;
}

/// The game's about to present. Its render thread, with no lock held.
pub fn beforePresent(p: *Pacing) void {
    if (p.points.get() != null) return;
    {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.started != 0) p.work.add(os.time.nanos() -| p.started);
        p.started = 0;
    }
    p.wait();
}

/// It's been presented. Holds the next frame's start, if they start late.
pub fn afterPresent(p: *Pacing) void {
    if (p.lates.get() == null or p.points.get() != null) return;
    const fps = p.limit() orelse return;
    const from = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        break :blk (p.beat.due +| stepOf(fps)) -| p.work.needs();
    };
    p.sleepTill(from, fps);
    p.lock.lock();
    defer p.lock.unlock();
    p.started = os.time.nanos();
}

fn stepOf(fps: f64) u64 {
    return std.math.lossyCast(u64, std.time.ns_per_s / fps);
}

fn wait(p: *Pacing) void {
    const fps = p.limit() orelse return;
    const due = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        break :blk p.beat.next(os.time.nanos(), stepOf(fps));
    };
    p.sleepTill(due, fps);
}

/// Unless the limit's no longer `fps`.
fn sleepTill(p: *Pacing, due: u64, fps: f64) void {
    const span = usage.timing.begin(p.time);
    defer _ = span.end();
    while (true) {
        const left = due -| os.time.nanos();
        if (left == 0) return;
        os.thread.waitNanos(@min(left, longest_wait));
        if (p.limit() != fps) return;
    }
}

/// When frames are due, each a step after the last was, however late that one came.
const Beat = struct {
    due: u64 = 0,

    /// Now, if the last was more than a step away.
    fn next(b: *Beat, now: u64, step: u64) u64 {
        b.due +|= step;
        if (@max(b.due, now) - @min(b.due, now) > step) b.due = now;
        return b.due;
    }
};

/// How long the last frames took from their start to their present.
const Work = struct {
    all: [32]u64 = @splat(0),
    count: usize = 0,

    fn add(w: *Work, took: u64) void {
        w.all[w.count % w.all.len] = took;
        w.count += 1;
    }

    /// What the next is given: the longest of them and some room. All there is till there are enough.
    fn needs(w: *const Work) u64 {
        if (w.count < w.all.len) return std.math.maxInt(u64);
        const longest = std.mem.max(u64, &w.all);
        return longest + longest / 8 + std.time.ns_per_ms;
    }
};

/// A plugin's `Things`, as its `Wraith.Pacing`.
pub const PluginPacing = opaque {
    fn things(p: *PluginPacing) *Things {
        return @ptrCast(@alignCast(p));
    }

    fn of(p: *PluginPacing) *Pacing {
        return &p.things().display.graphics.pacing;
    }

    pub fn limit(p: *PluginPacing, fps: f64) Skry.Owned {
        // False for one that isn't a number too
        if (!(fps > 0)) return .none;
        return .from(p.of().limits.say(p.things(), fps) catch return .none);
    }

    pub fn current(p: *PluginPacing) skry.Opt(f64) {
        return .from(p.of().limit());
    }

    pub fn startLate(p: *PluginPacing) Skry.Owned {
        return .from(p.of().lates.say(p.things(), true) catch return .none);
    }

    pub fn queue(p: *PluginPacing, frames: u32) Skry.Owned {
        if (frames == 0) return .none;
        return .from(p.of().queues.say(p.things(), frames) catch return .none);
    }

    pub fn point(p: *PluginPacing) W.PacePoint {
        const said = p.of().points.say(p.things(), p.of()) catch return .none;
        return .from(@as(*Point, @ptrCast(said)));
    }
};

/// One of `points`, as a `Wraith.PacePoint`.
const Point = opaque {
    fn of(p: *Point) *Points.Said {
        return @ptrCast(@alignCast(p));
    }

    pub fn wait(p: *Point) void {
        if (p.of().isNewest()) p.of().value.wait();
    }

    pub fn drop(p: *Point) void {
        p.of().drop();
    }
};

const tests = struct {
    const testing = std.testing;

    test "a late frame doesn't put off the next, unless it's more than a whole one" {
        var b: Beat = .{};
        try testing.expectEqual(1000, b.next(1000, 50));
        try testing.expectEqual(1050, b.next(1010, 50));
        // 20 late
        try testing.expectEqual(1100, b.next(1120, 50));
        try testing.expectEqual(1150, b.next(1125, 50));
        // 100 late
        try testing.expectEqual(1300, b.next(1300, 50));
        try testing.expectEqual(1350, b.next(1300, 50));
        // A shorter step
        try testing.expectEqual(1310, b.next(1310, 10));
    }

    test "a frame's given the longest of the last ones, and room, once there are enough" {
        var w: Work = .{};
        for (0..31) |_| w.add(1000);
        try testing.expectEqual(std.math.maxInt(u64), w.needs());
        w.add(8000);
        try testing.expectEqual(9000 + std.time.ns_per_ms, w.needs());
        // It's forgotten in time
        for (0..32) |_| w.add(800);
        try testing.expectEqual(900 + std.time.ns_per_ms, w.needs());
    }
};

test {
    _ = tests;
}
