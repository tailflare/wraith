//! The four debug registers, the same on every thread. Hits are reported in the exception, so don't allocate, lock or log.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const context = @import("context.zig");
const exceptions = @import("exceptions.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const Debug = sys.Win32.System.Diagnostics.Debug;
const Native = sys.Win32.System.Native;
const Threading = sys.Win32.System.Threading;
const atomic = os.atomic;
pub const DebugRegisters = exceptions.DebugRegisters;

pub const count = 4;

/// Before an instruction runs, or just after one uses the memory. The CPU can't watch only reads.
pub const When = enum(u2) { execute = 0b00, write = 0b01, access = 0b11 };

/// What one register's on.
pub const On = struct {
    address: usize,

    /// 1, 2, 4, or 8 on x64, with `address` aligned to it. 1 for `execute`.
    len: u8,

    when: When,
    ctx: *anyopaque,

    /// Runs on the thread that hit it. Must be quick, as disabling waits for it.
    hit: *const fn (ctx: *anyopaque, e: *exceptions.Event) void,

    /// Runs every so often while enabled, on our thread.
    tick: ?*const fn (ctx: *anyopaque) void = null,

    fn control(on: On, slot: usize) usize {
        const len: usize = switch (on.len) {
            1 => 0b00,
            2 => 0b01,
            8 => 0b10,
            else => 0b11,
        };
        return (@as(usize, 1) << @intCast(slot * 2)) | ((@as(usize, @backingInt(on.when)) | (len << 2)) << @intCast(16 + slot * 4));
    }
};

/// The most of `size` bytes from `address` one register covers.
pub fn lengthFor(address: usize, size: usize) u8 {
    var len: u8 = @sizeOf(usize);
    while (len > 1) : (len /= 2) if (size >= len and address % len == 0) return len;
    return 1;
}

var lock: os.sync.Mutex = .{};
var taken: [count]?On = @splat(null);

// Read in the exception, which can't lock
var hearing: [count]atomic.Value(?*const On) = @splat(.init(null));

/// What each was last set to, as a hit can still arrive while it's removed.
var last: [count]atomic.Value(usize) = @splat(.init(0));

var control: atomic.Value(usize) = .init(0);

/// When they were last put on threads or taken off.
var changed: atomic.Value(u64) = .init(0);

/// Calls to `hit` under way.
var calls: atomic.Value(u32) = .init(0);

pub const Slot = u2;

/// Applies to every thread until `release`.
pub fn take(on: On) error{ NoneFree, CantInstall }!Slot {
    try exceptions.use();
    errdefer exceptions.letGo();
    ticking.use() catch return error.CantInstall;
    errdefer ticking.letGo();
    lock.lock();
    defer lock.unlock();
    const i = for (&taken, 0..) |*t, i| {
        if (t.* == null) break i;
    } else return error.NoneFree;
    taken[i] = on;
    last[i].store(on.address, .seq_cst);
    hearing[i].store(&taken[i].?, .seq_cst);
    apply();
    return @intCast(i);
}

/// Once nothing's in its `hit`, so never from there.
pub fn release(slot: Slot) void {
    {
        lock.lock();
        defer lock.unlock();
        hearing[slot].store(null, .seq_cst);
        settle();
        taken[slot] = null;
        apply();
    }
    ticking.letGo();
    exceptions.letGo();
}

/// How many are taken.
pub fn inUse() u32 {
    lock.lock();
    defer lock.unlock();
    var n: u32 = 0;
    for (taken) |t| if (t != null) {
        n += 1;
    };
    return n;
}

/// Waits for running `hit` calls. Never call this from one.
pub fn settle() void {
    while (calls.load(.seq_cst) != 0) os.thread.yield();
}

/// Our thread that ticks them, while there are any.
const ticking = struct {
    const every_ms = 20;

    /// Ticks between looking for new threads.
    const refresh_every = 5;

    var users: u32 = 0;
    var thread: ?os.thread.Thread = null;
    var stopping: os.sync.Signal = .{};
    var changing: os.sync.Mutex = .{};

    fn use() error{SystemResources}!void {
        changing.lock();
        defer changing.unlock();
        if (users == 0) {
            stopping = .{};
            thread = try os.thread.spawn("Wraith debug registers", {}, run);
        }
        users += 1;
    }

    fn letGo() void {
        changing.lock();
        defer changing.unlock();
        users -= 1;
        if (users > 0) return;
        stopping.set();
        thread.?.join();
        thread = null;
    }

    fn run(_: void) void {
        var n: u32 = 0;
        while (!stopping.wait(every_ms)) : (n +%= 1) {
            lock.lock();
            defer lock.unlock();
            if (n % refresh_every == 0) apply();
            for (&taken) |*t| if (t.*) |on| if (on.tick) |f| f(on.ctx);
        }
    }
};

/// Applies them to new threads right away. Cheap if there aren't any.
pub fn refresh() void {
    lock.lock();
    defer lock.unlock();
    apply();
}

/// Whether `e` was for one of them, which are told.
pub fn raised(e: *exceptions.Event) bool {
    var ours = false;
    for (0..count) |i| {
        const bit = @as(usize, 1) << @intCast(i);
        if (e.debug.status & bit == 0) continue;
        const at = e.debug.address[i];
        if (at == 0 or at != last[i].load(.seq_cst)) continue;
        ours = true;
        e.debug.status &= ~bit;
        // `release` waits for this, or it's seen it gone
        _ = calls.fetchAdd(1, .seq_cst);
        defer _ = calls.fetchSub(1, .seq_cst);
        const on = hearing[i].load(.seq_cst) orelse continue;
        // Or it'd hit again when it continues
        if (on.when == .execute) context.passOnce(e.ctx);
        if (!e.nested) on.hit(on.ctx, e);
    }
    return ours;
}

/// Whether `e` is a hit from before the thread's registers last changed. Unhandled, it would crash.
pub fn isLate(e: *const exceptions.Event) bool {
    if (e.debug.status & 0xF != 0) return false;
    for (&last) |*l| if (l.load(.seq_cst) == e.ip()) return true;
    const at = changed.load(.seq_cst);
    return at != 0 and os.time.nanos() -| at < std.time.ns_per_s;
}

/// The registers a thread should have now, as one in an exception handler continues with its old ones.
pub fn current() exceptions.DebugRegisters {
    var r: exceptions.DebugRegisters = .{ .control = control.load(.acquire) };
    for (&r.address, &last, 0..) |*a, *l, i| a.* = if ((r.control >> @intCast(i * 2)) & 1 != 0) l.load(.acquire) else 0;
    return r;
}

/// Under `lock`.
fn apply() void {
    var word: usize = 0;
    for (&taken, 0..) |*t, i| if (t.*) |on| {
        word |= on.control(i);
    };
    if (word != control.load(.monotonic)) changed.store(os.time.nanos(), .seq_cst);
    control.store(word, .release);
    const now = current();
    const access: Threading.THREAD_ACCESS_RIGHTS = .{ .THREAD_SUSPEND_RESUME = true, .THREAD_GET_CONTEXT = true, .THREAD_SET_CONTEXT = true, .THREAD_QUERY_LIMITED_INFORMATION = true };
    const me = os.thread.currentId();
    set(Threading.GetCurrentThread(), false, &now);
    var at = sys.none(F.HANDLE);
    while (true) {
        var next = sys.none(F.HANDLE);
        const status = Native.NtGetNextThread(Threading.GetCurrentProcess(), at, @bitCast(access), 0, 0, &next);
        if (sys.opt(at)) |h| _ = F.CloseHandle(h);
        if (status != F.STATUS_SUCCESS) return;
        at = next;
        if (Threading.GetThreadId(at) != me) set(at, true, &now);
    }
}

/// The enable bits, and each one's type and length. The rest can have any value.
const meant: usize = 0xFFFF_00FF;

fn set(thread: F.HANDLE, other: bool, now: *const exceptions.DebugRegisters) void {
    var ctx: context.CONTEXT align(16) = std.mem.zeroes(context.CONTEXT);
    ctx.ContextFlags = context.debug_flags;
    // Only we change these, so reading them from a running thread is fine
    if (!sys.ok(Debug.GetThreadContext(thread, &ctx))) return;
    const has = exceptions.DebugRegisters.of(&ctx);
    if (std.mem.eql(usize, &has.address, &now.address) and has.control & meant == now.control & meant) return;
    if (other and Threading.SuspendThread(thread) == std.math.maxInt(u32)) return;
    defer if (other) {
        _ = Threading.ResumeThread(thread);
    };
    ctx.ContextFlags = context.debug_flags;
    now.put(&ctx);
    _ = Debug.SetThreadContext(thread, &ctx);
}

const tests = struct {
    const testing = std.testing;

    test "the most a register covers" {
        try testing.expectEqual(@sizeOf(usize), lengthFor(0x1000, 16));
        try testing.expectEqual(4, lengthFor(0x1004, 8));
        try testing.expectEqual(2, lengthFor(0x1002, 3));
        try testing.expectEqual(1, lengthFor(0x1001, 4));
        try testing.expectEqual(1, lengthFor(0x1000, 1));
    }

    const Seen = struct {
        hits: atomic.Value(u32) = .init(0),
        ip: usize = 0,

        fn hit(ctx: *anyopaque, e: *exceptions.Event) void {
            const s: *Seen = @ptrCast(@alignCast(ctx));
            s.ip = e.ip();
            _ = s.hits.fetchAdd(1, .monotonic);
        }
    };

    var value: u32 align(8) = 0;

    test "on every thread, those started since after a refresh, and off again" {
        var seen: Seen = .{};
        const slot = try take(.{ .address = @intFromPtr(&value), .len = 4, .when = .write, .ctx = &seen, .hit = Seen.hit });
        const target: *volatile u32 = &value;
        _ = target.*;
        try testing.expectEqual(0, seen.hits.load(.monotonic));
        target.* = 1;
        try testing.expectEqual(1, seen.hits.load(.monotonic));

        const Other = struct {
            here: os.sync.Signal = .{},
            go: os.sync.Signal = .{},

            fn run(o: *@This()) void {
                o.here.set();
                _ = o.go.wait(null);
                @as(*volatile u32, &value).* = 2;
            }
        };
        var other: Other = .{};
        const t = try os.thread.spawn("test", &other, Other.run);
        _ = other.here.wait(null);
        refresh();
        other.go.set();
        t.join();
        try testing.expectEqual(2, seen.hits.load(.monotonic));
        release(slot);
        target.* = 3;
        try testing.expectEqual(2, seen.hits.load(.monotonic));
    }

    noinline fn ran(x: u32) u32 {
        return @as(*const volatile u32, &x).* +% 7;
    }

    test "one on an instruction hits each run before it, and lets it go on" {
        var seen: Seen = .{};
        const slot = try take(.{ .address = @intFromPtr(&ran), .len = 1, .when = .execute, .ctx = &seen, .hit = Seen.hit });
        defer release(slot);
        try testing.expectEqual(8, ran(1));
        try testing.expectEqual(9, ran(2));
        try testing.expectEqual(2, seen.hits.load(.monotonic));
        try testing.expectEqual(@intFromPtr(&ran), seen.ip);
    }

    test "a hit that's lost which it was is still ours" {
        var seen: Seen = .{};
        release(try take(.{ .address = @intFromPtr(&ran), .len = 1, .when = .execute, .ctx = &seen, .hit = Seen.hit }));
        var ctx: context.CONTEXT align(16) = std.mem.zeroes(context.CONTEXT);
        var cpu = context.read(&ctx);
        context.setIpOf(&cpu, @intFromPtr(&ran));
        context.write(&ctx, &cpu);
        var e: exceptions.Event = .{ .ctx = &ctx };
        changed.store(0, .seq_cst);
        try testing.expect(isLate(&e));
        e.debug.status = 1;
        try testing.expect(!isLate(&e));
        // Anywhere else only just after they've changed
        context.setIpOf(&cpu, 0x1000);
        context.write(&ctx, &cpu);
        e.debug.status = 0;
        try testing.expect(!isLate(&e));
        changed.store(os.time.nanos(), .seq_cst);
        try testing.expect(isLate(&e));
    }

    test "four and no more" {
        var seen: Seen = .{};
        var words: [5]u64 = undefined;
        var slots: [count]Slot = undefined;
        for (&slots, 0..) |*s, i| s.* = try take(.{ .address = @intFromPtr(&words[i]), .len = 4, .when = .write, .ctx = &seen, .hit = Seen.hit });
        try testing.expectError(error.NoneFree, take(.{ .address = @intFromPtr(&words[4]), .len = 4, .when = .write, .ctx = &seen, .hit = Seen.hit }));
        for (slots) |s| release(s);
    }
};

test {
    _ = tests;
}
