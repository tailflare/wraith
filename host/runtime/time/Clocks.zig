//! What the game reads the time from, hooked to count its reads. The host's own go round the hooks.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Hook = hook.Hook;

const Clocks = @This();

const log = std.log.scoped(.clocks);
const is_x86 = builtin.cpu.arch == .x86;

a: std.mem.Allocator,
clocks: [4]Clock,

/// For DLLs the game may load later.
loads: ?*os.Loads = null,

const Clock = struct {
    is: W.Clock,

    /// Raised by the code in its hooks, so it's on no page that has code.
    reads: os.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

    /// Once all of its functions are.
    hooked: os.atomic.Value(bool) = .init(false),

    hooks: [4]?*Hook = @splat(null),
};

const Function = struct {
    clock: W.Clock,
    dll: []const u8,
    name: []const u8,
};

/// Each is separate code, as counting one that calls another would count twice.
const functions = [_]Function{
    .{ .clock = .counter, .dll = "ntdll.dll", .name = "RtlQueryPerformanceCounter" },
    .{ .clock = .ticks, .dll = "kernelbase.dll", .name = "GetTickCount" },
    .{ .clock = .ticks, .dll = "kernelbase.dll", .name = "GetTickCount64" },
    .{ .clock = .ticks, .dll = "kernel32.dll", .name = "GetTickCount64" },
    .{ .clock = .sleep, .dll = "kernelbase.dll", .name = "SleepEx" },
} ++ if (is_x86) [_]Function{} else [_]Function{
    .{ .clock = .ticks, .dll = "kernel32.dll", .name = "GetTickCount" },
};

const winmm = "winmm.dll";

/// Hooks them all. Ones that fail are logged and not counted.
pub fn create(a: std.mem.Allocator) error{OutOfMemory}!*Clocks {
    const c = try a.create(Clocks);
    c.* = .{ .a = a, .clocks = .{ .{ .is = .counter }, .{ .is = .ticks }, .{ .is = .multimedia }, .{ .is = .sleep } } };
    for (&c.clocks) |*clock| {
        var all = clock.is != .multimedia;
        for (functions) |f| if (f.clock == clock.is) {
            if (!add(clock, os.module.findBase(f.dll), f)) all = false;
        };
        clock.hooked.store(all, .release);
    }
    c.loads = os.Loads.create(a, c, &.{.{ .name = winmm, .ready = hookMultimedia }}) catch |err| no: {
        log.warn("can't count the game's reads of timeGetTime: {t}", .{err});
        break :no null;
    };
    return c;
}

/// Puts them back. False if a thread never left one, and then this stays.
pub fn destroy(c: *Clocks) bool {
    if (c.loads) |l| l.destroy();
    // First, so none of our threads are heading into what's being removed
    os.time.counter.store(os.time.realCounter, .release);
    os.time.tick_count.store(os.time.realTicks, .release);
    os.thread.sleep.store(os.thread.realSleep, .release);
    var clear = true;
    for (&c.clocks) |*clock| for (clock.hooks) |h| if (h) |x| {
        if (!x.destroy()) clear = false;
    };
    if (clear) c.a.destroy(c);
    return clear;
}

/// Any thread.
pub fn infos(c: *const Clocks, a: std.mem.Allocator) error{OutOfMemory}![]W.ClockInfo {
    const out = try a.alloc(W.ClockInfo, c.clocks.len);
    for (out, &c.clocks) |*to, *clock| to.* = .{ .clock = clock.is, .isHooked = clock.hooked.load(.acquire), .reads = clock.reads.load(.monotonic) };
    return out;
}

/// On the thread `loads` has.
fn hookMultimedia(ctx: *anyopaque, base: usize) void {
    const c: *Clocks = @ptrCast(@alignCast(ctx));
    const clock = for (&c.clocks) |*x| {
        if (x.is == .multimedia) break x;
    } else unreachable;
    clock.hooked.store(add(clock, base, .{ .clock = .multimedia, .dll = winmm, .name = "timeGetTime" }), .release);
}

/// False if it can't be hooked.
fn add(c: *Clock, base: ?usize, f: Function) bool {
    const at = os.module.findExport(base orelse return missing(f), f.name) orelse return missing(f);
    const h = Hook.createInject(at, .{ .context = c, .build = count }, .{}, .{ .name = "Wraith" }) catch |err| {
        log.warn("can't count the game's calls of {s} in {s}: {t}", .{ f.name, f.dll, err });
        return false;
    };
    const free = std.mem.indexOfScalar(?*Hook, &c.hooks, null).?;
    c.hooks[free] = h;
    const original = h.target.bottom;
    switch (f.clock) {
        .counter => os.time.counter.store(@ptrFromInt(original), .release),
        .ticks => if (std.mem.eql(u8, f.name, "GetTickCount64")) os.time.tick_count.store(@ptrFromInt(original), .release),
        .sleep => os.thread.sleep.store(@ptrFromInt(original), .release),
        else => {},
    }
    return true;
}

fn missing(f: Function) bool {
    log.warn("no {s} in {s} to count the game's calls of", .{ f.name, f.dll });
    return false;
}

/// Counts a clock read at the start of a function, when rax and the flags are free.
fn count(context: ?*anyopaque, _: Hook.InjectSite, out: []u8) anyerror!usize {
    const clock: *Clock = @ptrCast(@alignCast(context.?));
    const at = @intFromPtr(&clock.reads);
    var w: std.Io.Writer = .fixed(out);
    if (is_x86) {
        // lock add dword ptr [at], 1
        w.writeAll(&.{ 0xF0, 0x83, 0x05 }) catch return error.TooLong;
        w.writeInt(u32, @intCast(at), .little) catch return error.TooLong;
        // lock adc dword ptr [at + 4], 0
        w.writeAll(&.{ 1, 0xF0, 0x83, 0x15 }) catch return error.TooLong;
        w.writeInt(u32, @intCast(at + 4), .little) catch return error.TooLong;
        w.writeByte(0) catch return error.TooLong;
    } else {
        // mov rax, at
        w.writeAll(&.{ 0x48, 0xB8 }) catch return error.TooLong;
        w.writeInt(u64, at, .little) catch return error.TooLong;
        // lock inc qword ptr [rax]
        w.writeAll(&.{ 0xF0, 0x48, 0xFF, 0x00 }) catch return error.TooLong;
    }
    return w.end;
}

const tests = struct {
    const testing = std.testing;

    /// The game's export, even if the host's are redirected.
    fn exported(comptime T: type, dll: []const u8, name: []const u8) !T {
        return @ptrFromInt(os.module.findExport(os.module.findBase(dll) orelse return error.NotLoaded, name) orelse return error.NoExport);
    }

    fn readsOf(c: *const Clocks, clock: W.Clock) u64 {
        for (&c.clocks) |*x| if (x.is == clock) return x.reads.load(.monotonic);
        unreachable;
    }

    test "the game's reads of each clock are counted and right, and the host's aren't" {
        const held = try os.Library.open(testing.allocator, winmm);
        defer held.close();
        const c = try create(testing.allocator);
        var done = false;
        defer if (!done) {
            _ = c.destroy();
            _ = hook.deinit();
        };
        for (&c.clocks) |*clock| try testing.expect(clock.hooked.load(.acquire));

        const counter = try exported(*const fn (*i64) callconv(.winapi) i32, "kernel32.dll", "QueryPerformanceCounter");
        const ticks = try exported(*const fn () callconv(.winapi) u32, "kernel32.dll", "GetTickCount");
        const ticks64 = try exported(*const fn () callconv(.winapi) u64, "kernel32.dll", "GetTickCount64");
        const sleep = try exported(*const fn (u32) callconv(.winapi) void, "kernel32.dll", "Sleep");
        const multimedia = try exported(*const fn () callconv(.winapi) u32, winmm, "timeGetTime");

        // Other threads of the test's may read them too, so at least as many
        const was = readsOf(c, .counter);
        var first: i64 = 0;
        var last: i64 = 0;
        try testing.expect(counter(&first) != 0);
        for (0..1000) |_| _ = counter(&last);
        try testing.expect(last >= first);
        const now = readsOf(c, .counter);
        try testing.expect(now >= was + 1001 and now < was + 2002);
        for (0..1000) |_| _ = os.time.nanos();
        try testing.expect(readsOf(c, .counter) < now + 1000);

        const ticked = readsOf(c, .ticks);
        const real = os.time.ticks();
        try testing.expect(ticks64() - real < 5000);
        try testing.expect(ticks() -% @as(u32, @truncate(real)) < 5000);
        try testing.expectEqual(ticked + 2, readsOf(c, .ticks));

        const slept = readsOf(c, .sleep);
        const before = os.time.nanos();
        sleep(5);
        try testing.expect(os.time.nanos() - before >= 4 * std.time.ns_per_ms);
        try testing.expectEqual(slept + 1, readsOf(c, .sleep));
        os.thread.sleepMs(1);
        try testing.expectEqual(slept + 1, readsOf(c, .sleep));

        const told = readsOf(c, .multimedia);
        const a = multimedia();
        try testing.expect(multimedia() -% a < 5000);
        try testing.expectEqual(told + 2, readsOf(c, .multimedia));

        done = true;
        try testing.expect(c.destroy());
        try testing.expect(hook.deinit());
        try testing.expect(counter(&last) != 0 and last >= first);
        try testing.expect(os.time.nanos() > before and ticks64() >= real);
        sleep(0);
        os.thread.sleepMs(0);
    }
};

test {
    _ = tests;
}
