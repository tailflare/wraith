//! Reports some DLLs once they're loaded and initialized, on its own thread.

const Loads = @This();

const std = @import("std");
const atomic = @import("lib_atomic");
const module = @import("module.zig");
const sync = @import("sync.zig");
const thread = @import("thread.zig");
const Library = @import("Library.zig");
const Native = @import("sys.zig").Win32.System.Native;

pub const Dll = struct {
    /// In lower case, like `dinput8.dll`.
    name: []const u8,

    /// Called once, and the DLL stays loaded until it returns. A slow one delays the rest.
    ready: *const fn (ctx: *anyopaque, base: usize) void,
};

/// A loaded DLL that another thread of ours has yet to hear of.
pub const Telling = struct {
    slot: atomic.Value(?*atomic.Value(u32)) = .init(null),

    /// On the thread that loaded it, in the loader lock.
    pub fn begin(t: *Telling) void {
        if (t.slot.load(.acquire) != null) return;
        for (&loaders) |*slot| if (slot.cmpxchgStrong(0, thread.currentId(), .acq_rel, .monotonic) == null) return t.slot.store(slot, .release);
    }

    /// It has, or never will.
    pub fn end(t: *Telling) void {
        const slot = t.slot.swap(null, .acq_rel) orelse return;
        slot.store(0, .release);
        // Only its thread waits
        Native.RtlWakeAddressSingle(&slot.raw);
    }
};

/// The thread that loaded each `Telling`, or 0. With no room left, it isn't waited for.
var loaders: [64]atomic.Value(u32) = @splat(.init(0));

/// Waits till all that this thread has loaded is told of. Never in the loader lock, or from `ready`.
pub fn settle() void {
    const id = thread.currentId();
    for (&loaders) |*slot| while (slot.load(.acquire) == id) {
        var was = id;
        _ = Native.RtlWaitOnAddress(&slot.raw, &was, @sizeOf(u32), null);
    };
}

gpa: std.mem.Allocator,
ctx: *anyopaque,

/// The caller's, which outlive this.
dlls: []const Dll,

watch: module.Watch,
worker: thread.Thread = undefined,
wake: sync.Signal = .{},

/// What was loaded already has been told of.
started: sync.Signal = .{},

/// A bit for each of `dlls` that's loaded but not reported yet.
loaded: atomic.Value(u32) = .init(0),

/// For each of `loaded`.
telling: [32]Telling = @splat(.{}),

stopping: atomic.Value(bool) = .init(false),

/// Reports the ones already loaded before returning. Up to 32.
pub fn create(gpa: std.mem.Allocator, ctx: *anyopaque, dlls: []const Dll) error{ OutOfMemory, Unexpected, SystemResources }!*Loads {
    std.debug.assert(dlls.len <= 32);
    const l = try gpa.create(Loads);
    errdefer gpa.destroy(l);
    l.* = .{ .gpa = gpa, .ctx = ctx, .dlls = dlls, .watch = .{ .ctx = l, .changed = changed } };
    try l.watch.start();
    errdefer l.watch.stop();
    // After the watch, so none's missed between
    for (dlls, 0..) |dll, i| if (module.findBase(dll.name) != null) l.note(i);
    l.worker = try thread.spawn("Wraith DLL loads", l, run);
    _ = l.started.wait(null);
    return l;
}

/// Waits for one being told of, so never from `ready`.
pub fn destroy(l: *Loads) void {
    l.watch.stop();
    l.stopping.store(true, .release);
    l.wake.set();
    l.worker.join();
    for (&l.telling) |*t| t.end();
    l.gpa.destroy(l);
}

fn note(l: *Loads, i: usize) void {
    _ = l.loaded.fetchOr(@as(u32, 1) << @intCast(i), .release);
}

/// Inside the loader lock.
fn changed(ctx: ?*anyopaque, change: module.Watch.Change) void {
    const l: *Loads = @ptrCast(@alignCast(ctx.?));
    if (!change.loaded) return;
    for (l.dlls, 0..) |dll, i| if (change.is(dll.name)) {
        l.telling[i].begin();
        l.note(i);
        l.wake.set();
    };
}

fn run(l: *Loads) void {
    var told: u32 = 0;
    while (!l.stopping.load(.acquire)) {
        var now = l.loaded.swap(0, .acquire);
        while (now != 0) : (now &= now - 1) {
            const i = @ctz(now);
            const bit = @as(u32, 1) << @intCast(i);
            if (told & bit == 0 and l.tell(l.dlls[i])) told |= bit;
            l.telling[i].end();
        }
        l.started.set();
        _ = l.wake.wait(null);
    }
}

/// False if it's gone again.
fn tell(l: *Loads, dll: Dll) bool {
    const held = Library.ready(l.gpa, dll.name) orelse return false;
    defer held.close();
    dll.ready(l.ctx, held.base());
    return true;
}

const tests = struct {
    const testing = std.testing;

    const Count = struct {
        calls: atomic.Value(u32) = .init(0),
        base: atomic.Value(usize) = .init(0),

        fn ready(ctx: *anyopaque, base: usize) void {
            const c: *Count = @ptrCast(@alignCast(ctx));
            c.base.store(base, .release);
            _ = c.calls.fetchAdd(1, .acq_rel);
        }
    };

    test "one already loaded is told of at once, and one that never loads isn't" {
        var count: Count = .{};
        const l = try create(testing.allocator, &count, &.{ .{ .name = "kernel32.dll", .ready = Count.ready }, .{ .name = "not_there.dll", .ready = Count.ready } });
        defer l.destroy();
        try testing.expectEqual(1, count.calls.load(.acquire));
        try testing.expectEqual(module.findBase("kernel32.dll").?, count.base.load(.acquire));
    }

    test "one loaded later is told of once" {
        const name = for ([_][]const u8{ "mscms.dll", "hid.dll", "winmm.dll", "xinput9_1_0.dll" }) |n| {
            if (module.findBase(n) == null) break n;
        } else return error.SkipZigTest;
        var count: Count = .{};
        const l = try create(testing.allocator, &count, &.{.{ .name = name, .ready = Count.ready }});
        defer l.destroy();
        try testing.expectEqual(0, count.calls.load(.acquire));
        const held = Library.open(testing.allocator, name) catch return error.SkipZigTest;
        defer held.close();
        settle();
        try testing.expectEqual(1, count.calls.load(.acquire));
        try testing.expectEqual(module.findBase(name).?, count.base.load(.acquire));
        (try Library.open(testing.allocator, name)).close();
        settle();
        thread.sleepMs(20);
        try testing.expectEqual(1, count.calls.load(.acquire));
    }
};

test {
    _ = tests;
}
