//! Threads of our own, and this one: its id, and sleeping.

const std = @import("std");
const builtin = @import("builtin");
const atomic = @import("lib_atomic");
const sys = @import("sys.zig");
const memory = @import("memory.zig");
const time = @import("time.zig");
const Threading = sys.Win32.System.Threading;
const Native = sys.Win32.System.Native;
const F = sys.Win32.Foundation;
const Information = sys.Win32.System.SystemInformation;

/// Stack size for our threads, as the game's default can be too small. No more than needed, as it takes space near the game's code.
pub const stack_reserve: usize = if (builtin.cpu.arch == .x86) 2 << 20 else 4 << 20;

/// Joined or detached once.
pub const Thread = struct {
    handle: F.HANDLE,

    /// Waits for it to end.
    pub fn join(t: Thread) void {
        _ = Threading.WaitForSingleObject(t.handle, Threading.INFINITE);
        t.detach();
    }

    /// False if it's still running after `ms`. Else it's joined.
    pub fn joinWithin(t: Thread, ms: u32) bool {
        if (Threading.WaitForSingleObject(t.handle, ms) != .WAIT_OBJECT_0) return false;
        t.detach();
        return true;
    }

    /// What it's waiting on a drive for fails, if it is.
    pub fn cancelIo(t: Thread) void {
        _ = sys.Win32.System.IO.CancelSynchronousIo(t.handle);
    }

    pub fn detach(t: Thread) void {
        _ = F.CloseHandle(t.handle);
    }
};

/// Runs `function(ctx)` on a new thread. `ctx` is a pointer or `{}`, and `name` shows in debuggers.
/// The stack is committed as it's used, unlike `std.Thread`'s. Safe under the loader lock, as it doesn't wait for the start.
pub fn spawn(comptime name: []const u8, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) error{SystemResources}!Thread {
    const C = @TypeOf(ctx);
    const Entry = struct {
        fn run(p: ?*anyopaque) callconv(.winapi) u32 {
            const listed = enlist();
            defer listed.leave();
            if (C == void) function({}) else function(@ptrCast(@alignCast(p)));
            return 0;
        }
    };
    const param: ?*anyopaque = if (C == void) null else @ptrCast(ctx);
    const handle = Threading.CreateThread(null, stack_reserve, Entry.run, param, .{ .STACK_SIZE_PARAM_IS_A_RESERVATION = true }, null);
    const t: Thread = .{ .handle = sys.opt(handle) orelse return error.SystemResources };
    // It does without, if it can't have one
    _ = Threading.SetThreadDescription(t.handle, std.unicode.utf8ToUtf16LeStringLiteral(name));
    return t;
}

/// Threads made by `spawn`, or that `enlist`, by their id's hash. Not thread-local, as hooks ask before a new thread has any.
var spawned: [1024 + reach]atomic.Value(u32) = @splat(.init(0));
const reach = 16;

/// A thread's place among ours.
pub const Enlisted = struct {
    slot: ?*atomic.Value(u32),

    pub fn leave(e: Enlisted) void {
        if (e.slot) |slot| slot.store(0, .release);
    }
};

/// Has this thread be one of ours, if `spawn` didn't make it, until it leaves.
pub fn enlist() Enlisted {
    return .{ .slot = list(currentId()) };
}

/// Null with no room left, and then it isn't known as ours.
fn list(id: u32) ?*atomic.Value(u32) {
    for (near(id)) |*slot| if (slot.load(.monotonic) == 0 and slot.cmpxchgStrong(0, id, .acq_rel, .monotonic) == null) return slot;
    return null;
}

fn near(id: u32) *[reach]atomic.Value(u32) {
    // Windows' ids are multiples of 4
    return spawned[(id >> 2) % (spawned.len - reach) ..][0..reach];
}

/// Whether this thread's ours, from `spawn` or `enlist`.
pub fn isOurs() bool {
    const id = currentId();
    for (near(id)) |*slot| if (slot.load(.monotonic) == id) return true;
    return false;
}

/// Ends this thread with no DLL or TLS callbacks, which can crash in a game that isn't set up yet. Leaks what they'd free.
pub fn endQuietly(code: u32) noreturn {
    const id = currentId();
    for (near(id)) |*slot| if (slot.load(.monotonic) == id) slot.store(0, .release);
    _ = Threading.TerminateThread(Threading.GetCurrentThread(), code);
    unreachable;
}

/// What `sleepMs` calls, like `time.counter`.
pub var sleep: atomic.Value(*const fn (u32, i32) callconv(.winapi) u32) = .init(realSleep);

pub fn realSleep(ms: u32, _: i32) callconv(.winapi) u32 {
    Threading.Sleep(ms);
    return 0;
}

/// Blocks this thread, for polling when there's nothing to wait on.
pub fn sleepMs(ms: u32) void {
    _ = sleep.load(.monotonic)(ms, 0);
}

/// Blocks this thread for exactly `ns`, asleep for all but the end.
pub fn waitNanos(ns: u64) void {
    // How late the timer can be
    const early = std.time.ns_per_ms;
    const start = time.nanos();
    const till = start +| ns;
    if (ns > early) sleepNanos(ns - early);
    while (time.nanos() < till) atomic.spinLoopHint();
}

/// To about half a millisecond, whatever the process's timer resolution.
pub fn sleepNanos(ns: u64) void {
    const timer = sys.opt(Threading.CreateWaitableTimerExW(null, null, Threading.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, @bitCast(Threading.SYNCHRONIZATION_ACCESS_RIGHTS.TIMER_ALL_ACCESS)));
    // Not before Windows 10 1803
    const h = timer orelse return sleepMs(@intCast(@min(ns / std.time.ns_per_ms, std.math.maxInt(u32) - 1)));
    defer _ = F.CloseHandle(h);
    // Relative, in 100 ns
    var due: i64 = -@as(i64, @intCast(@min(ns / 100, std.math.maxInt(i64))));
    if (!sys.ok(Threading.SetWaitableTimer(h, &due, 0, null, null, F.FALSE))) return;
    _ = Threading.WaitForSingleObject(h, Threading.INFINITE);
}

/// Lets another ready thread run first.
pub fn yield() void {
    _ = Threading.SwitchToThread();
}

/// Whether this one's loading or unloading a DLL. It can't wait for others, as they'd wait for it to load one.
pub fn isInLoader() bool {
    // `LoadOwner` in the TEB's `SameTebFlags`, from before the lock's taken
    const flags: *align(1) const u16 = @ptrFromInt(@intFromPtr(std.os.windows.teb()) + if (@sizeOf(usize) == 8) 0x17ee else 0xfca);
    if (flags.* & 0x1000 != 0) return true;
    return @intFromPtr(std.os.windows.peb().LoaderLock.OwningThread) == currentId();
}

pub fn currentId() u32 {
    // From the TEB, so it's no call a game could have hooked
    return std.os.windows.GetCurrentThreadId();
}

/// The start address of a thread, or this one for null. 0 if unknown.
pub fn startOf(handle: ?F.HANDLE) usize {
    var start: usize = 0;
    const status = Native.NtQueryInformationThread(handle orelse Threading.GetCurrentThread(), .ThreadQuerySetWin32StartAddress, &start, @sizeOf(usize), null);
    return if (status == F.STATUS_SUCCESS) start else 0;
}

/// The name the process gave it, else `Main` for the exe's first thread, else empty. Only allocates the result, so it's safe while other threads are frozen.
pub fn nameOf(a: std.mem.Allocator, id: u32) error{OutOfMemory}![]u8 {
    const h = sys.opt(Threading.OpenThread(.{ .THREAD_QUERY_INFORMATION = true, .THREAD_QUERY_LIMITED_INFORMATION = true }, F.FALSE, id)) orelse return &.{};
    defer _ = F.CloseHandle(h);
    return nameIn(a, h);
}

fn nameIn(a: std.mem.Allocator, h: F.HANDLE) error{OutOfMemory}![]u8 {
    var room: u32 = 256;
    while (true) {
        const buf = try a.alignedAlloc(u8, .of(F.UNICODE_STRING), room);
        defer a.free(buf);
        var need: u32 = 0;
        const status = Native.NtQueryInformationThread(h, .ThreadNameInformation, buf.ptr, room, &need);
        if (status == F.STATUS_SUCCESS) {
            const text: *const F.UNICODE_STRING = @ptrCast(buf.ptr);
            if (text.Length > 0) return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf16Le(@as([*]const u16, @ptrCast(text.Buffer))[0 .. text.Length / 2])});
            break;
        }
        if (need <= room) break;
        room = need;
    }
    const module = @import("module.zig");
    const entry = (module.entryPoint(module.mainBase()) catch null) orelse return &.{};
    return if (startOf(h) == entry) a.dupe(u8, "Main") else &.{};
}

/// Whether this thread has thread-locals. Windows' loader threads never do, and others don't until they've started.
pub fn hasLocals() bool {
    const at: *const volatile usize = @ptrCast(&std.os.windows.teb().ThreadLocalStoragePointer);
    return at.* != 0;
}

/// The top of this thread's stack, or its fiber's.
pub fn stackBase() usize {
    return @intFromPtr(std.os.windows.teb().NtTib.StackBase);
}

/// This process's threads, one after another. `deinit` it.
pub const Each = struct {
    last: F.HANDLE = sys.none(F.HANDLE),

    pub const Found = struct {
        /// Where it started. 0 if that can't be told.
        start: usize,

        /// The used part of its stack, or its fiber's. Empty if it's ending.
        stack: struct { start: usize, len: usize },
    };

    pub fn next(e: *Each) ?Found {
        const access: Threading.THREAD_ACCESS_RIGHTS = .{ .THREAD_QUERY_INFORMATION = true };
        var h = sys.none(F.HANDLE);
        const status = Native.NtGetNextThread(Threading.GetCurrentProcess(), e.last, @bitCast(access), 0, 0, &h);
        e.deinit();
        if (status != F.STATUS_SUCCESS) return null;
        e.last = h;
        var found: Found = .{ .start = startOf(h), .stack = .{ .start = 0, .len = 0 } };
        const Basic = extern struct { ExitStatus: i32, Teb: usize, ClientId: [2]usize, Affinity: usize, Priority: i32, BasePriority: i32 };
        var basic: Basic = undefined;
        if (Native.NtQueryInformationThread(h, .ThreadBasicInformation, &basic, @sizeOf(Basic), null) != F.STATUS_SUCCESS) return found;
        // It can end at any time
        var tib: std.os.windows.NT_TIB = undefined;
        if (!memory.readSafe(basic.Teb, std.mem.asBytes(&tib))) return found;
        const low = @intFromPtr(tib.StackLimit);
        found.stack = .{ .start = low, .len = @intFromPtr(tib.StackBase) -| low };
        return found;
    }

    /// Of the one `next` last gave.
    pub const Info = struct {
        id: u32,

        /// From `nameOf`.
        name: []u8,

        /// How long it's run on a CPU, in nanoseconds, and been there, in milliseconds.
        cpu: u64,
        age: u64,
        priority: i32,
    };

    pub fn info(e: *const Each, a: std.mem.Allocator) error{OutOfMemory}!Info {
        const h = e.last;
        var created: F.FILETIME = undefined;
        var exited: F.FILETIME = undefined;
        var kernel: F.FILETIME = undefined;
        var user: F.FILETIME = undefined;
        const timed = sys.ok(Threading.GetThreadTimes(h, &created, &exited, &kernel, &user));
        var now: F.FILETIME = undefined;
        Information.GetSystemTimeAsFileTime(&now);
        return .{
            .id = Threading.GetThreadId(h),
            .name = try nameIn(a, h),
            .cpu = if (timed) (ticksOf(kernel) + ticksOf(user)) * 100 else 0,
            .age = if (timed) (ticksOf(now) -| ticksOf(created)) / (std.time.ns_per_ms / 100) else 0,
            .priority = Threading.GetThreadPriority(h),
        };
    }

    /// 100 ns each.
    fn ticksOf(t: F.FILETIME) u64 {
        return (@as(u64, t.dwHighDateTime) << 32) | t.dwLowDateTime;
    }

    pub fn deinit(e: *Each) void {
        if (sys.opt(e.last)) |h| _ = F.CloseHandle(h);
        e.last = sys.none(F.HANDLE);
    }
};

/// A depth counter per thread. Avoids thread-locals, as games and drivers use almost all the slots.
pub const Count = struct {
    slots: [64]Slot = @splat(.{}),

    const Slot = struct { thread: atomic.Value(u32) = .init(0), count: u32 = 0 };

    pub fn get(c: *Count) u32 {
        return if (c.mine()) |s| s.count else 0;
    }

    /// The count after. Past 64 threads at once it's always 1.
    pub fn enter(c: *Count) u32 {
        const s = c.mine() orelse for (&c.slots) |*s| {
            if (s.thread.load(.monotonic) == 0 and s.thread.cmpxchgStrong(0, currentId(), .acquire, .monotonic) == null) break s;
        } else return 1;
        s.count += 1;
        return s.count;
    }

    /// The count after.
    pub fn leave(c: *Count) u32 {
        const s = c.mine() orelse return 0;
        s.count -= 1;
        const left = s.count;
        if (left == 0) s.thread.store(0, .release);
        return left;
    }

    fn mine(c: *Count) ?*Slot {
        const id = currentId();
        for (&c.slots) |*s| if (s.thread.load(.monotonic) == id) return s;
        return null;
    }
};

const tests = struct {
    test "ids differ between threads" {
        var other: u32 = 0;
        const t = try spawn("test", &other, struct {
            fn run(id: *u32) void {
                if (isOurs()) id.* = currentId();
            }
        }.run);
        t.join();
        try std.testing.expect(other != 0 and other != currentId() and !isOurs());
    }

    test "waits as long as it's asked, and never less" {
        for ([_]u64{ 0, 200_000, 5_000_000 }) |ns| {
            const start = time.nanos();
            waitNanos(ns);
            try std.testing.expect(time.nanos() - start >= ns);
        }
    }

    test "names, as they're given" {
        const a = std.testing.allocator;
        const Named = struct {
            id: atomic.Value(u32) = .init(0),
            done: atomic.Value(bool) = .init(false),

            fn run(n: *@This()) void {
                n.id.store(currentId(), .release);
                while (!n.done.load(.acquire)) sleepMs(1);
            }
        };
        var named: Named = .{};
        const t = try spawn("worker", &named, Named.run);
        defer t.join();
        defer named.done.store(true, .release);
        while (named.id.load(.acquire) == 0) sleepMs(1);
        const name = try nameOf(a, named.id.load(.acquire));
        defer a.free(name);
        try std.testing.expectEqualStrings("worker", name);
    }

    test "a thread's stack is reserved, not committed" {
        const process = @import("process.zig");
        const Parked = struct {
            go: @import("sync.zig").Signal = .{},

            fn run(p: *@This()) void {
                _ = p.go.wait(null);
            }
        };
        var parked: [4]Parked = @splat(.{});
        var threads: [4]Thread = undefined;
        const before = process.memory().private;
        for (&parked, &threads) |*p, *t| t.* = try spawn("test", p, Parked.run);
        const after = process.memory().private;
        for (&parked, &threads) |*p, t| {
            p.go.set();
            t.join();
        }
        try std.testing.expect(after -| before < stack_reserve);
    }

    test "depths are each thread's own" {
        var c: Count = .{};
        try std.testing.expectEqual(1, c.enter());
        try std.testing.expectEqual(2, c.enter());
        const Other = struct {
            count: *Count,
            ok: bool = false,

            fn run(o: *@This()) void {
                o.ok = o.count.get() == 0 and o.count.enter() == 1 and o.count.leave() == 0;
            }
        };
        var other: Other = .{ .count = &c };
        (try spawn("test", &other, Other.run)).join();
        try std.testing.expect(other.ok);
        try std.testing.expectEqual(1, c.leave());
        try std.testing.expectEqual(0, c.leave());
        try std.testing.expectEqual(0, c.get());
    }

    test "this process's threads, with their stacks" {
        const Parked = struct {
            here: atomic.Value(usize) = .init(0),
            stop: atomic.Value(bool) = .init(false),

            fn run(p: *@This()) void {
                p.here.store(@intFromPtr(&p), .release);
                while (!p.stop.load(.acquire)) sleepMs(1);
            }
        };
        var parked: Parked = .{};
        const t = try spawn("test", &parked, Parked.run);
        defer t.join();
        defer parked.stop.store(true, .release);
        while (parked.here.load(.acquire) == 0) sleepMs(1);
        var each: Each = .{};
        defer each.deinit();
        var both: [2]bool = .{ false, false };
        const image = @import("module.zig").selfBase();
        while (each.next()) |f| for ([_]usize{ parked.here.load(.acquire), @intFromPtr(&parked) }, &both) |at, *seen| {
            if (at -% f.stack.start >= f.stack.len) continue;
            seen.* = true;
            if (seen == &both[0]) try std.testing.expectEqual(image, @import("module.zig").containingBase(f.start));
        };
        try std.testing.expectEqual([2]bool{ true, true }, both);
    }
};

test {
    _ = tests;
}
