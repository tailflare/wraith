//! Reports some DLLs once they're loaded and initialized, on its own thread.

const Loads = @This();

const std = @import("std");
const atomic = @import("lib_atomic");
const module = @import("module.zig");
const sync = @import("sync.zig");
const thread = @import("thread.zig");
const Library = @import("Library.zig");

pub const Dll = struct {
    /// In lower case, like `dinput8.dll`.
    name: []const u8,

    /// Called once, and the DLL stays loaded until it returns. A slow one delays the rest.
    ready: *const fn (ctx: *anyopaque, base: usize) void,
};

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
    l.gpa.destroy(l);
}

fn note(l: *Loads, i: usize) void {
    _ = l.loaded.fetchOr(@as(u32, 1) << @intCast(i), .release);
}

/// Inside the loader lock.
fn changed(ctx: ?*anyopaque, change: module.Watch.Change) void {
    const l: *Loads = @ptrCast(@alignCast(ctx.?));
    if (!change.loaded) return;
    for (l.dlls, 0..) |dll, i| if (nameIs(change.name, dll.name)) {
        l.note(i);
        l.wake.set();
    };
}

fn nameIs(name: []const u16, dll: []const u8) bool {
    if (name.len != dll.len) return false;
    for (name, dll) |a, b| if (a > 127 or std.ascii.toLower(@intCast(a)) != b) return false;
    return true;
}

fn run(l: *Loads) void {
    var told: u32 = 0;
    while (!l.stopping.load(.acquire)) {
        var now = l.loaded.swap(0, .acquire) & ~told;
        while (now != 0) : (now &= now - 1) {
            const i = @ctz(now);
            if (l.tell(l.dlls[i])) told |= @as(u32, 1) << @intCast(i);
        }
        l.started.set();
        _ = l.wake.wait(null);
    }
}

/// False if it's gone again.
fn tell(l: *Loads, dll: Dll) bool {
    const base = module.findBase(dll.name) orelse return false;
    const path = (module.pathOf(l.gpa, base) catch return false) orelse return false;
    defer l.gpa.free(path);
    // Loading it again waits until it's initialized
    const held = Library.open(l.gpa, path) catch return false;
    defer held.close();
    dll.ready(l.ctx, base);
    return true;
}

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
    var waited: u32 = 0;
    while (count.calls.load(.acquire) == 0 and waited < 2000) : (waited += 1) thread.sleepMs(1);
    try testing.expectEqual(module.findBase(name).?, count.base.load(.acquire));
    (try Library.open(testing.allocator, name)).close();
    thread.sleepMs(20);
    try testing.expectEqual(1, count.calls.load(.acquire));
}
