//! How fast a counter goes up. Panels rebuild often while used, so the rate only updates once enough time has passed.

const std = @import("std");

const Rates = @This();

a: std.mem.Allocator,
was: std.hash_map.Auto(u64, Counted) = .empty,

/// When they were last counted, in nanoseconds.
at: u64 = 0,

/// Since then, in seconds. Null if it's too soon.
seconds: ?f32 = null,

const Counted = struct { n: u64, second: f32 = 0 };

const least = 200 * std.time.ns_per_ms;

pub fn init(a: std.mem.Allocator) Rates {
    return .{ .a = a };
}

pub fn deinit(r: *Rates) void {
    r.was.deinit(r.a);
}

pub fn clear(r: *Rates) void {
    r.was.clearRetainingCapacity();
}

/// They're about to be counted, at `now`.
pub fn begin(r: *Rates, now: u64) void {
    const since = now -| r.at;
    r.seconds = if (since < least) null else @as(f32, @floatFromInt(since)) / std.time.ns_per_s;
    if (r.seconds != null) r.at = now;
}

/// How many per second, for a counter that's at `n`.
pub fn of(r: *Rates, key: u64, n: u64) error{OutOfMemory}!f32 {
    const slot = try r.was.getOrPut(r.a, key);
    const x = slot.value_ptr;
    if (!slot.found_existing) x.* = .{ .n = n };
    const seconds = r.seconds orelse return x.second;
    x.second = @as(f32, @floatFromInt(n -| x.n)) / seconds;
    x.n = n;
    return x.second;
}

const tests = struct {
    test "one that's counted again too soon is as fast as it was" {
        const second = std.time.ns_per_s;
        var r: Rates = .init(std.testing.allocator);
        defer r.deinit();
        r.begin(10 * second);
        try std.testing.expectEqual(0, try r.of(1, 500));
        r.begin(12 * second);
        try std.testing.expectEqual(50, try r.of(1, 600));
        r.begin(12 * second + 5);
        try std.testing.expectEqual(50, try r.of(1, 601));
        r.begin(13 * second);
        try std.testing.expectEqual(10, try r.of(1, 610));
    }
};

test {
    _ = tests;
}
