//! Frame times, for fps, lows and hitches. Recording never blocks or allocates.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;

const FrameStats = @This();
const atomic = os.atomic;
const Stats = W.FrameStats;

/// Every frame for `most_window` up to about 540 fps. Any faster and the window's shorter.
pub const capacity = 32768;

const least_window = 0.5;
const most_window = 60;
const least_factor = 1.2;
const most_factor = 10;

/// How old they can be before they're worked out again.
const refresh_ns = 250 * std.time.ns_per_ms;

/// Microseconds. `count % capacity` is the next one written, over the oldest.
times: [capacity]u32 = @splat(0),

/// Frames ever recorded.
count: atomic.Value(u64) = .init(0),

/// `count` at the last reset. Older ones don't count.
since: atomic.Value(u64) = .init(0),

total: atomic.Value(u64) = .init(0),
shortest: atomic.Value(u32) = .init(std.math.maxInt(u32)),
longest: atomic.Value(u32) = .init(0),
window_ms: atomic.Value(u32) = .init(5000),
hitch_percent: atomic.Value(u32) = .init(200),

/// The thread's that draws them. 0 before the first.
last_ns: u64 = 0,

/// One reader works them out at a time. The rest get the last ones.
computing: atomic.Value(bool) = .init(false),

/// Used by the one `computing`, so it isn't on a stack.
scratch: [capacity]f64 = undefined,

/// Guarded by `lock`, as it's copied out whole.
cache: Stats = .{},

lock: os.sync.Mutex = .{},

/// 0 to work them out next time.
computed_ns: atomic.Value(u64) = .init(0),

/// All but the times, for the next runtime.
const Totals = struct { count: u64, since: u64, total: u64, shortest: u32, longest: u32, window_ms: u32, hitch_percent: u32 };

/// Once nothing records or asks.
pub fn handOver(s: *FrameStats, out: *Writer) error{OutOfMemory}!void {
    var t: Totals = undefined;
    inline for (@typeInfo(Totals).@"struct".field_names) |name| @field(t, name) = @field(s, name).load(.monotonic);
    try out.put(Totals, "frames.totals", &.{t});
    try out.put(u32, "frames.times", &s.times);
}

/// Continues from the previous runtime's times. Call before recording.
pub fn take(s: *FrameStats, from: Reader) void {
    const t = from.one(Totals, "frames.totals") orelse return;
    const times = from.get(u32, "frames.times") orelse return;
    // Each time's slot depends on the capacity
    if (times.len != capacity) return;
    @memcpy(&s.times, times);
    inline for (@typeInfo(Totals).@"struct".field_names) |name| @field(s, name).store(@field(t, name), .monotonic);
}

/// Call once per present. Returns the frame's time, or null for the first. Only on the presenting thread.
pub fn record(s: *FrameStats, now: u64) ?u64 {
    defer s.last_ns = now;
    if (s.last_ns == 0 or now <= s.last_ns) return null;
    const ns = now - s.last_ns;
    const us = std.math.lossyCast(u32, ns / std.time.ns_per_us);
    const n = s.count.load(.monotonic);
    atomic.store(u32, &s.times[slot(n)], us, .monotonic);
    s.count.store(n + 1, .release);
    _ = s.total.fetchAdd(us, .monotonic);
    _ = s.shortest.fetchMin(us, .monotonic);
    _ = s.longest.fetchMax(us, .monotonic);
    return ns;
}

pub fn reset(s: *FrameStats) void {
    s.since.store(s.count.load(.acquire), .release);
    s.total.store(0, .monotonic);
    s.shortest.store(std.math.maxInt(u32), .monotonic);
    s.longest.store(0, .monotonic);
    s.computed_ns.store(0, .release);
}

pub fn tune(s: *FrameStats, window: f64, hitch_factor: f64) void {
    s.window_ms.store(@intFromFloat(std.math.clamp(window, least_window, most_window) * 1000), .monotonic);
    s.hitch_percent.store(@intFromFloat(std.math.clamp(hitch_factor, least_factor, most_factor) * 100), .monotonic);
    s.computed_ns.store(0, .release);
}

pub fn get(s: *FrameStats, now: u64) Stats {
    const computed = s.computed_ns.load(.acquire);
    if (computed == 0 or now -| computed >= refresh_ns) s.refresh(now);
    s.lock.lock();
    defer s.lock.unlock();
    return s.cache;
}

fn refresh(s: *FrameStats, now: u64) void {
    if (s.computing.swap(true, .acquire)) return;
    defer s.computing.store(false, .release);
    // First, so a reset in between has them calculated again
    s.computed_ns.store(@max(now, 1), .release);
    const stats = s.compute();
    s.lock.lock();
    defer s.lock.unlock();
    s.cache = stats;
}

/// Frames in the window, oldest first. Allocates the maximum at once in `a`, so it never grows.
pub fn recent(s: *FrameStats, a: std.mem.Allocator) error{OutOfMemory}![]f64 {
    const all = try a.alloc(f64, capacity);
    const count = s.count.load(.acquire);
    const out = all[0..s.inWindow(count)[0]];
    for (out, 0..) |*t, i| t.* = s.at(count - out.len + i);
    return out;
}

/// How many of the newest of `count` the window has, and how long they are together in microseconds.
fn inWindow(s: *FrameStats, count: u64) struct { usize, u64 } {
    const there = @min(count -| s.since.load(.acquire), capacity);
    const limit = @as(u64, s.window_ms.load(.monotonic)) * std.time.us_per_ms;
    var n: usize = 0;
    var sum: u64 = 0;
    while (n < there and sum < limit) : (n += 1) sum += atomic.load(u32, &s.times[slot(count - 1 - n)], .monotonic);
    return .{ n, sum };
}

/// The `i`th recorded, in milliseconds.
fn at(s: *FrameStats, i: u64) f64 {
    return ms(atomic.load(u32, &s.times[slot(i)], .monotonic));
}

/// While `computing`.
fn compute(s: *FrameStats) Stats {
    const count = s.count.load(.acquire);
    const frames = count -| s.since.load(.acquire);
    const factor = @as(f64, @floatFromInt(s.hitch_percent.load(.monotonic))) / 100;
    const window_ms = s.window_ms.load(.monotonic);
    var out: Stats = .{ .hitchFactor = factor, .windowLimit = @as(f64, @floatFromInt(window_ms)) / 1000, .totalFrames = frames };
    if (frames > 0) {
        out.totalAverage = @floatCast(@as(f64, @floatFromInt(s.total.load(.monotonic))) / @as(f64, @floatFromInt(frames)) / 1000);
        out.totalShortest = ms(s.shortest.load(.monotonic));
        out.totalLongest = ms(s.longest.load(.monotonic));
    }

    const n, const sum = s.inWindow(count);
    if (n == 0) return out;
    for (s.scratch[0..n], 0..) |*t, i| t.* = s.at(count - 1 - i);
    const sorted = s.scratch[0..n];
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));

    out.window = @as(f64, @floatFromInt(sum)) / std.time.us_per_s;
    out.frames = @intCast(n);
    out.average = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n)) / 1000;
    out.fps = fps(out.average);
    out.shortest = sorted[0];
    out.longest = sorted[n - 1];
    out.p50 = percentile(sorted, 0.5);
    out.p95 = percentile(sorted, 0.95);
    out.p99 = percentile(sorted, 0.99);
    out.low1 = fps(out.p99);
    out.low01 = fps(percentile(sorted, 0.999));
    for (sorted) |t| {
        if (t > out.p50 * factor) out.hitches += 1;
    }
    return out;
}

fn slot(i: u64) usize {
    return @intCast(i % capacity);
}

/// Nearest rank.
fn percentile(sorted: []const f64, p: f64) f64 {
    const rank: usize = @intFromFloat(@ceil(p * @as(f64, @floatFromInt(sorted.len))));
    return sorted[std.math.clamp(rank, 1, sorted.len) - 1];
}

fn ms(us: u32) f64 {
    return @as(f64, @floatFromInt(us)) / 1000;
}

fn fps(frame_ms: f64) f64 {
    return if (frame_ms > 0) 1000 / frame_ms else 0;
}

const tests = struct {
    const testing = std.testing;

    /// Stats with one frame, then one for each of `times`.
    fn fed(times: []const f64) !*FrameStats {
        const s = try testing.allocator.create(FrameStats);
        s.* = .{};
        _ = s.record(1_000_000);
        feed(s, times);
        return s;
    }

    fn feed(s: *FrameStats, times: []const f64) void {
        for (times) |t| _ = s.record(s.last_ns + @as(u64, @intFromFloat(t * std.time.ns_per_ms)));
    }

    test "the window's average, percentiles, lows and hitches" {
        var times: [100]f64 = @splat(10);
        times[40] = 50;
        times[70] = 30;
        const s = try fed(&times);
        defer testing.allocator.destroy(s);
        const got = s.get(s.last_ns);
        try testing.expectEqual(100, got.frames);
        try testing.expectEqual(100, got.totalFrames);
        try testing.expectApproxEqAbs(10.6, got.average, 0.001);
        try testing.expectApproxEqAbs(1000.0 / 10.6, got.fps, 0.01);
        try testing.expectEqual(10, got.shortest);
        try testing.expectEqual(50, got.longest);
        try testing.expectEqual(10, got.p50);
        try testing.expectEqual(10, got.p95);
        try testing.expectEqual(30, got.p99);
        try testing.expectApproxEqAbs(1000.0 / 30.0, got.low1, 0.01);
        try testing.expectEqual(20, got.low01);
        try testing.expectEqual(2, got.hitches);
        try testing.expectApproxEqAbs(1.06, got.window, 0.001);

        // Saved for a moment, or until they change
        feed(s, &.{ 100, 100 });
        try testing.expectEqual(100, s.get(s.last_ns - 200 * std.time.ns_per_ms).frames);
        s.tune(5, 4);
        try testing.expectEqual(102, s.get(s.last_ns).frames);
        try testing.expectEqual(3, s.get(s.last_ns).hitches);
    }

    test "the window's only so long, and a reset starts over" {
        const s = try fed(&@as([300]f64, @splat(10)));
        defer testing.allocator.destroy(s);
        s.tune(1, 2);
        try testing.expectEqual(100, s.get(s.last_ns).frames);
        try testing.expectEqual(300, s.get(s.last_ns).totalFrames);
        s.reset();
        feed(s, &.{ 20, 40 });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualSlices(f64, &.{ 20, 40 }, try s.recent(arena.allocator()));
        const got = s.get(s.last_ns);
        try testing.expectEqual(2, got.frames);
        try testing.expectEqual(2, got.totalFrames);
        try testing.expectEqual(30, got.totalAverage);
        try testing.expectEqual(20, got.totalShortest);
        s.tune(1000, 1000);
        try testing.expectEqual(most_window, s.get(s.last_ns).windowLimit);
    }

    test "the oldest go once there's no room" {
        const s = try fed(&@as([capacity + 10]f64, @splat(1)));
        defer testing.allocator.destroy(s);
        s.tune(most_window, 2);
        try testing.expectEqual(capacity, s.get(s.last_ns).frames);
        try testing.expectEqual(capacity + 10, s.get(s.last_ns).totalFrames);
    }

    test "the next runtime goes on from the last, without the time between" {
        const first = try fed(&.{ 10, 10, 30 });
        defer testing.allocator.destroy(first);
        first.tune(7, 3);
        var w: Writer = .init(testing.allocator);
        defer w.deinit();
        try first.handOver(&w);
        const block = try testing.allocator.alignedAlloc(u8, .fromByteUnits(@import("lib_handover").alignment), w.size());
        defer testing.allocator.free(block);
        w.write(block);
        const next = try testing.allocator.create(FrameStats);
        defer testing.allocator.destroy(next);
        next.* = .{};
        next.take(Reader.at(@intFromPtr(block.ptr)).?);
        _ = next.record(first.last_ns + 500 * std.time.ns_per_ms);
        feed(next, &.{10});
        const got = next.get(next.last_ns);
        try testing.expectEqual(4, got.totalFrames);
        try testing.expectEqual(4, got.frames);
        try testing.expectEqual(30, got.longest);
        try testing.expectEqual(15, got.totalAverage);
        try testing.expectEqual(7, got.windowLimit);
        try testing.expectEqual(3, got.hitchFactor);
    }
};

test {
    _ = tests;
}
