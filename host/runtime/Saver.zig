//! Saves something a while after it changes, once for all that changes until then. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;

const Saver = @This();

/// How long it waits.
after: std.Io.Duration,

/// The task that saves.
group: Fibers.Group = .{},

is_due: os.atomic.Value(bool) = .init(false),

/// One at a time saves.
saving: std.Io.Mutex = .init,

/// Has `save(x)` called later. `x` must last until `close` or `cancel`.
pub fn changed(s: *Saver, f: *Fibers, x: anytype, comptime save: fn (@TypeOf(x)) void) void {
    if (s.is_due.swap(true, .acq_rel)) return;
    const Due = struct {
        saver: *Saver,
        fibers: *Fibers,
        x: @TypeOf(x),

        fn run(d: @This()) void {
            // `close` saves as it ends
            d.fibers.io().sleep(d.saver.after, .awake) catch return;
            d.saver.is_due.store(false, .release);
            d.saver.now(d.fibers, d.x, save);
        }
    };
    s.group.start(f, Due{ .saver = s, .fibers = f, .x = x }, Due.run) catch s.is_due.store(false, .release);
}

/// Saves now.
pub fn close(s: *Saver, f: *Fibers, x: anytype, comptime save: fn (@TypeOf(x)) void) void {
    s.cancel(f);
    s.now(f, x, save);
}

/// Doesn't save.
pub fn cancel(s: *Saver, f: *Fibers) void {
    s.group.cancel(f);
    s.is_due.store(false, .release);
}

fn now(s: *Saver, f: *Fibers, x: anytype, comptime save: fn (@TypeOf(x)) void) void {
    const io = f.io();
    s.saving.lockUncancelable(io);
    defer s.saving.unlock(io);
    save(x);
}

const tests = struct {
    test "changes are saved once, and what's left as it closes" {
        const testing = std.testing;
        const Count = os.atomic.Value(u32);
        const add = struct {
            fn add(n: *Count) void {
                _ = n.fetchAdd(1, .release);
            }
        }.add;
        var fibers: Fibers = undefined;
        try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
        defer fibers.deinit();
        var n: Count = .init(0);
        var s: Saver = .{ .after = .fromMilliseconds(1) };
        for (0..2) |i| {
            s.changed(&fibers, &n, add);
            while (n.load(.acquire) == i) try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        s.after = .fromSeconds(1000);
        for (0..3) |_| s.changed(&fibers, &n, add);
        try testing.expectEqual(2, n.load(.acquire));
        s.close(&fibers, &n, add);
        try testing.expectEqual(3, n.load(.acquire));
    }
};

test {
    _ = tests;
}
