//! Lists, inspects and freezes the process's threads.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const W = @import("wraith").Wraith;
const context = @import("context.zig");
const reading = @import("reading.zig");
const stack = @import("stack.zig");
const stops = @import("stops.zig");

const gpa = usage.heap.named("debugger");

/// Whose doing something is.
pub const By = struct {
    /// What `leave` is told once it's gone.
    owner: *const anyopaque,

    /// Its plugin's id.
    plugin: []const u8,
};

const Held = struct {
    thread: u32,
    by: *const anyopaque,
    one: os.freeze.One,
};

var lock: os.sync.Mutex = .{};
var held: std.ArrayList(Held) = .empty;

pub const Error = error{ OutOfMemory, InvalidThread, Busy };

/// Oldest first, allocated with `a`.
pub fn list(a: std.mem.Allocator) error{OutOfMemory}![]W.ThreadInfo {
    var out: std.ArrayList(W.ThreadInfo) = .empty;
    var each: os.thread.Each = .{};
    defer each.deinit();
    while (each.next()) |t| {
        const info = try each.info(a);
        try out.append(a, .{
            .id = info.id,
            .name = .from(info.name),
            .start = t.start,
            .wraiths = stops.isOurs(t.start),
            .cpu = info.cpu,
            .milliseconds = info.age,
            .priority = info.priority,
            .held = isHeld(info.id),
        });
    }
    std.mem.sort(W.ThreadInfo, out.items, {}, struct {
        fn before(_: void, x: W.ThreadInfo, y: W.ThreadInfo) bool {
            return x.milliseconds > y.milliseconds;
        }
    }.before);
    return out.items;
}

fn isHeld(thread: u32) bool {
    lock.lock();
    defer lock.unlock();
    return find(thread) != null;
}

fn find(thread: u32) ?usize {
    for (held.items, 0..) |*h, i| if (h.thread == thread) return i;
    return null;
}

/// Freezes `thread` until `let`. Does nothing if it's already frozen.
pub fn hold(thread: u32, by: By) Error!void {
    if (stops.isAsker(thread)) return error.InvalidThread;
    lock.lock();
    defer lock.unlock();
    if (find(thread) != null) return;
    try held.ensureUnusedCapacity(gpa, 1);
    for (0..200) |_| {
        const one = os.freeze.one(thread) catch |err| return switch (err) {
            error.Gone => error.InvalidThread,
            error.Busy => error.Busy,
        };
        errdefer one.let();
        if (!stops.stops_ours and stops.isOurs(os.thread.startOf(one.handle))) return error.InvalidThread;
        // Whoever waits for what exceptions read would wait for it
        if (!reading.isAny()) return held.appendAssumeCapacity(.{ .thread = thread, .by = by.owner, .one = one });
        one.let();
        os.thread.sleepMs(1);
    }
    return error.Busy;
}

pub fn let(thread: u32) void {
    lock.lock();
    defer lock.unlock();
    drop(find(thread) orelse return);
}

/// Every one of `owner`'s, or all there are.
pub fn letAll(owner: ?*const anyopaque) void {
    lock.lock();
    defer lock.unlock();
    var i = held.items.len;
    while (i > 0) {
        i -= 1;
        if (owner == null or held.items[i].by == owner) drop(i);
    }
    if (held.items.len == 0) held.clearAndFree(gpa);
}

fn drop(i: usize) void {
    held.orderedRemove(i).one.let();
}

/// The thread's address and its callers, allocated with `a`. Empty if it's gone, busy or this thread.
pub fn callStack(a: std.mem.Allocator, thread: u32) error{OutOfMemory}![]usize {
    var out: std.ArrayList(usize) = .empty;
    while (true) {
        try out.ensureTotalCapacity(a, @max(out.capacity * 2, 64));
        out.clearRetainingCapacity();
        // It may hold the allocator's lock, so don't allocate here
        const one = os.freeze.one(thread) catch return &.{};
        defer one.let();
        if (fill(&out, &one.ctx)) return out.items;
    }
}

/// Null if it's gone, busy or this one.
pub fn registers(thread: u32) ?W.Cpu {
    const one = os.freeze.one(thread) catch return null;
    defer one.let();
    var ctx align(16) = one.ctx;
    ctx.ContextFlags = @bitCast(@as(u32, @bitCast(ctx.ContextFlags)) | @as(u32, @bitCast(context.xmm_flags)));
    if (!os.sys.ok(os.sys.Win32.System.Diagnostics.Debug.GetThreadContext(one.handle, &ctx))) return null;
    return context.read(&ctx);
}

/// Adds frames from `ctx` up to the capacity. False if there are more.
pub fn fill(out: *std.ArrayList(usize), ctx: *const os.sys.Win32.System.Diagnostics.Debug.CONTEXT) bool {
    var walk: stack.Walk = .here(ctx);
    while (walk.next()) |f| {
        if (out.items.len == out.capacity) return false;
        out.appendAssumeCapacity(f.ip);
    }
    return true;
}

const tests = struct {
    const testing = std.testing;
    const atomic = os.atomic;

    const by_a: By = .{ .owner = "a", .plugin = "a" };
    const by_b: By = .{ .owner = "b", .plugin = "b" };

    const Counter = struct {
        id: atomic.Value(u32) = .init(0),
        n: atomic.Value(u32) = .init(0),
        stop: atomic.Value(bool) = .init(false),

        fn run(c: *Counter) void {
            c.id.store(os.thread.currentId(), .release);
            while (!c.stop.load(.acquire)) c.count();
        }

        noinline fn count(c: *Counter) void {
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };

    test "a thread's listed, its stack read as it runs, and it's held till it's let go" {
        const mem = @import("host_mem");
        try mem.probe.init();
        defer mem.probe.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var c: Counter = .{};
        const t = try os.thread.spawn("Wraith counts", &c, Counter.run);
        defer {
            c.stop.store(true, .release);
            t.join();
        }
        // Or it's never joined, if this fails
        defer letAll(null);
        while (c.id.load(.acquire) == 0) os.thread.yield();
        const id = c.id.load(.acquire);
        const info = for (try list(a)) |one| {
            if (one.id == id) break one;
        } else return error.NotListed;
        try testing.expectEqualStrings("Wraith counts", info.name.slice());
        try testing.expect(info.wraiths and !info.held and info.milliseconds < 60_000);
        const its = try callStack(a, id);
        try testing.expect(its.len >= 2);
        try testing.expectEqual(0, (try callStack(a, os.thread.currentId())).len);

        try testing.expectError(error.InvalidThread, hold(id, by_a));
        stops.stops_ours = true;
        defer stops.stops_ours = false;
        try hold(id, by_a);
        try hold(id, by_b);
        const was = c.n.load(.monotonic);
        os.thread.sleepMs(5);
        try testing.expectEqual(was, c.n.load(.monotonic));
        try testing.expect(isHeld(id));
        try testing.expect((try callStack(a, id)).len >= 2);
        letAll(by_b.owner);
        try testing.expect(isHeld(id));
        letAll(by_a.owner);
        try testing.expect(!isHeld(id));
        for (0..2000) |_| {
            if (c.n.load(.monotonic) != was) break;
            os.thread.sleepMs(1);
        } else return error.TimedOut;
        try testing.expectError(error.InvalidThread, hold(1, by_a));
    }
};

test {
    _ = tests;
}
