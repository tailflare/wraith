//! Formats numbers so they're easy to read, usually in the frame's `scratch`.

const std = @import("std");
const numbers = @import("lib_view").numbers;
const number = numbers.commas;
const W = @import("wraith").Wraith;

/// Nanoseconds since Windows started, for timings.
pub fn nanos(api: W.Api) u64 {
    return @trunc(api.time().real() * std.time.ns_per_s);
}

pub fn time(a: std.mem.Allocator, ns: u64) []const u8 {
    const f: f64 = @floatFromInt(ns);
    if (ns < std.time.ns_per_us) return say(a, "{d} ns", .{ns});
    if (ns < 100 * std.time.ns_per_us) return say(a, "{d:.1} us", .{f / std.time.ns_per_us});
    return say(a, "{d:.2} ms", .{f / std.time.ns_per_ms});
}

pub fn size(a: std.mem.Allocator, bytes: u64) []const u8 {
    return say(a, "{f}", .{numbers.Memory{ .bytes = bytes }});
}

/// A plugin's id, or `Wraith` for its own, whose id is empty.
pub fn whose(id: []const u8) []const u8 {
    return if (id.len == 0) "Wraith" else id;
}

pub fn count(a: std.mem.Allocator, n: u64) []const u8 {
    var buf: [26]u8 = undefined;
    return a.dupe(u8, number(&buf, n)) catch "";
}

/// Like `12.3s`, or `4m 05s`.
pub fn since(a: std.mem.Allocator, seconds: f64) []const u8 {
    const s = @max(seconds, 0);
    if (s < 60) return say(a, "{d:.1}s", .{s});
    const whole: u64 = @trunc(s);
    if (whole < 3600) return say(a, "{d}m {d:0>2}s", .{ whole / 60, whole % 60 });
    return say(a, "{d}h {d:0>2}m", .{ whole / 3600, (whole % 3600) / 60 });
}

/// Like `2nd`.
pub fn nth(a: std.mem.Allocator, n: u32) []const u8 {
    const teen = n % 100 >= 11 and n % 100 <= 13;
    return say(a, "{d}{s}", .{ n, if (teen) "th" else switch (n % 10) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    } });
}

pub fn say(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, fmt, args) catch "";
}

const tests = struct {
    test "in the unit that suits them" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualStrings("640 ns", time(a, 640));
        try std.testing.expectEqualStrings("12.5 us", time(a, 12_500));
        try std.testing.expectEqualStrings("3.25 ms", time(a, 3_250_000));
        try std.testing.expectEqualStrings("512 B", size(a, 512));
        try std.testing.expectEqualStrings("38.4 MB", size(a, 40_265_318));
    }

    test since {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_]f64{ -1, 12.34, 245, 7500 }, [_][]const u8{ "0.0s", "12.3s", "4m 05s", "2h 05m" }) |s, said| try std.testing.expectEqualStrings(said, since(arena.allocator(), s));
    }

    test nth {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_]u32{ 1, 2, 3, 4, 11, 12, 22, 113 }, [_][]const u8{ "1st", "2nd", "3rd", "4th", "11th", "12th", "22nd", "113th" }) |n, said| try std.testing.expectEqualStrings(said, nth(arena.allocator(), n));
    }
};

test {
    _ = tests;
}
