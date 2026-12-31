//! Locks, and a signal threads wait on.

const std = @import("std");
const atomic = @import("lib_atomic");
const sys = @import("sys.zig");
const time = @import("time.zig");
const Threading = sys.Win32.System.Threading;
const Native = sys.Win32.System.Native;

/// A slim reader/writer lock, used exclusively. Needs no init or deinit, and isn't recursive.
pub const Mutex = struct {
    srw: Threading.SRWLOCK = .{},

    pub fn lock(m: *Mutex) void {
        Threading.AcquireSRWLockExclusive(&m.srw);
    }

    /// Never waits. False if it's locked.
    pub fn tryLock(m: *Mutex) bool {
        return @backingInt(Threading.TryAcquireSRWLockExclusive(&m.srw)) != 0;
    }

    pub fn unlock(m: *Mutex) void {
        Threading.ReleaseSRWLockExclusive(&m.srw);
    }
};

/// Windows' slim reader/writer lock. Unlock on the thread that locked, and don't lock it shared twice.
pub const RwLock = struct {
    srw: Threading.SRWLOCK = .{},

    /// How many wait to lock it exclusively. Windows lets one that keeps taking it shared go first, for seconds.
    waiting: atomic.Value(u32) = .init(0),

    pub fn lock(l: *RwLock) void {
        if (l.tryLock()) return;
        _ = l.waiting.fetchAdd(1, .monotonic);
        Threading.AcquireSRWLockExclusive(&l.srw);
        _ = l.waiting.fetchSub(1, .monotonic);
    }

    /// Never waits. False if it's locked.
    pub fn tryLock(l: *RwLock) bool {
        return @backingInt(Threading.TryAcquireSRWLockExclusive(&l.srw)) != 0;
    }

    pub fn unlock(l: *RwLock) void {
        Threading.ReleaseSRWLockExclusive(&l.srw);
    }

    pub fn lockShared(l: *RwLock) void {
        Threading.AcquireSRWLockShared(&l.srw);
    }

    /// Never waits. False if it's locked exclusively, or one waits to.
    pub fn tryLockShared(l: *RwLock) bool {
        if (l.waiting.load(.monotonic) != 0) return false;
        return @backingInt(Threading.TryAcquireSRWLockShared(&l.srw)) != 0;
    }

    pub fn unlockShared(l: *RwLock) void {
        Threading.ReleaseSRWLockShared(&l.srw);
    }
};

/// Each `set` lets one `wait` through. Extra sets don't add up. Waiting needs very little stack.
pub const Signal = struct {
    state: atomic.Value(u32) = .init(0),

    pub fn set(s: *Signal) void {
        if (s.state.swap(1, .release) == 1) return;
        // Only the address, as the waiter can go once it sees the swap
        Native.RtlWakeAddressSingle(&s.state.raw);
    }

    /// False if it timed out. Null waits for good.
    pub fn wait(s: *Signal, timeout_ms: ?u32) bool {
        const deadline = if (timeout_ms) |ms| time.nanos() + @as(u64, ms) * std.time.ns_per_ms else null;
        var unset: u32 = 0;
        while (s.state.cmpxchgStrong(1, 0, .acquire, .monotonic) != null) {
            var left: i64 = undefined;
            if (deadline) |d| {
                const now = time.nanos();
                if (now >= d) return false;
                // Relative, in 100ns units
                left = -@as(i64, @intCast((d - now + 99) / 100));
            }
            _ = Native.RtlWaitOnAddress(&s.state.raw, &unset, @sizeOf(u32), if (deadline != null) &left else null);
        }
        return true;
    }
};

const tests = struct {
    test "a signal lets one wait through per set, and wakes a waiting thread" {
        var s: Signal = .{};
        try std.testing.expect(!s.wait(0));
        s.set();
        s.set();
        try std.testing.expect(s.wait(0));
        try std.testing.expect(!s.wait(1));
        const t = try std.Thread.spawn(.{}, Signal.set, .{&s});
        try std.testing.expect(s.wait(5000));
        t.join();
    }

    test "a reader/writer lock" {
        var l: RwLock = .{};
        try std.testing.expect(l.tryLock());
        try std.testing.expect(!l.tryLockShared());
        l.unlock();
        try std.testing.expect(l.tryLockShared());
        try std.testing.expect(!l.tryLock());
        l.unlockShared();
    }

    test "one that waits to lock it exclusively goes before those that try it shared" {
        const Alone = struct {
            fn run(l: *RwLock) void {
                l.lock();
                l.unlock();
            }
        };
        var l: RwLock = .{};
        try std.testing.expect(l.tryLockShared());
        const t = try std.Thread.spawn(.{}, Alone.run, .{&l});
        while (l.waiting.load(.monotonic) == 0) std.atomic.spinLoopHint();
        const is_had = l.tryLockShared();
        if (is_had) l.unlockShared();
        l.unlockShared();
        t.join();
        try std.testing.expect(!is_had);
        try std.testing.expect(l.tryLockShared());
        l.unlockShared();
    }
};

test {
    _ = tests;
}
