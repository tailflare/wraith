//! A monotonic clock, and the time of day.

const std = @import("std");
const atomic = @import("lib_atomic");
const sys = @import("sys.zig");
const Performance = sys.Win32.System.Performance;

/// Counts per second, fixed since boot: 0 until first read.
var frequency: atomic.Value(u64) = .init(0);

/// The functions used to read the counter and ticks. Set these when hooking them for the game, so our own reads skip the hook.
pub var counter: atomic.Value(*const fn (*i64) callconv(.winapi) i32) = .init(realCounter);
pub var tick_count: atomic.Value(*const fn () callconv(.winapi) u64) = .init(realTicks);

pub fn realCounter(count: *i64) callconv(.winapi) i32 {
    _ = Performance.QueryPerformanceCounter(count);
    return 1;
}

pub fn realTicks() callconv(.winapi) u64 {
    return sys.Win32.System.SystemInformation.GetTickCount64();
}

/// Nanoseconds since boot, for timing and deadlines.
pub fn nanos() u64 {
    var f = frequency.load(.monotonic);
    if (f == 0) {
        var n: i64 = 0;
        _ = Performance.QueryPerformanceFrequency(&n);
        f = @intCast(n);
        frequency.store(f, .monotonic);
    }
    var count: i64 = 0;
    _ = counter.load(.monotonic)(&count);
    const c: u64 = @intCast(count);
    return @intCast(@as(u128, c) * std.time.ns_per_s / f);
}

/// Milliseconds since boot, as window messages have them, though theirs are 32 bits.
pub fn ticks() u64 {
    return tick_count.load(.monotonic)();
}

pub const Local = struct { year: u16, month: u8, day: u8, hour: u8, minute: u8, second: u8, millisecond: u16 };

/// The day and the time on it where the player is.
pub fn local() Local {
    var now: sys.Win32.Foundation.SYSTEMTIME = undefined;
    sys.Win32.System.SystemInformation.GetLocalTime(&now);
    return .{ .year = now.wYear, .month = @intCast(now.wMonth), .day = @intCast(now.wDay), .hour = @intCast(now.wHour), .minute = @intCast(now.wMinute), .second = @intCast(now.wSecond), .millisecond = now.wMilliseconds };
}

/// From 1601, in 100 nanoseconds, to 1970.
const unix_start = 11644473600 * std.time.ns_per_s / 100;

/// Milliseconds since 1970.
pub fn unix() i64 {
    var now: sys.Win32.Foundation.FILETIME = undefined;
    sys.Win32.System.SystemInformation.GetSystemTimeAsFileTime(&now);
    return ofFile(now);
}

/// `at`, from `unix`, in local time.
pub fn localOf(at: i64) i64 {
    const n: u64 = @intCast(at * 10_000 + unix_start);
    var time: sys.Win32.Foundation.FILETIME = .{ .dwLowDateTime = @truncate(n), .dwHighDateTime = @intCast(n >> 32) };
    var out: sys.Win32.Foundation.FILETIME = undefined;
    return if (sys.ok(sys.Win32.Storage.FileSystem.FileTimeToLocalFileTime(&time, &out))) ofFile(out) else at;
}

fn ofFile(time: sys.Win32.Foundation.FILETIME) i64 {
    const n = (@as(i64, time.dwHighDateTime) << 32) | time.dwLowDateTime;
    return @divFloor(n - unix_start, 10_000);
}

const tests = struct {
    test "the clock moves forward" {
        const a = nanos();
        sys.Win32.System.Threading.Sleep(2);
        try std.testing.expect(nanos() > a);
        try std.testing.expect(local().hour < 24 and local().minute < 60);
        // After 2025, and no zone's more than 14 hours from it
        try std.testing.expect(unix() > 1735689600000);
        try std.testing.expect(@abs(localOf(unix()) - unix()) <= 14 * std.time.ms_per_hour + 1000);
        const day = @mod(@divFloor(localOf(unix()), std.time.ms_per_min), 24 * 60);
        try std.testing.expect(@abs(day - (@as(i64, local().hour) * 60 + local().minute)) <= 1 or day == 0);
    }
};

test {
    _ = tests;
}
