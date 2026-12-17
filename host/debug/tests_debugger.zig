//! Tests the debugger on its own threads.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const mem = @import("host_mem");
const asm_ = @import("host_asm");
const W = @import("wraith").Wraith;
const context = @import("context.zig");
const debugger = @import("debugger.zig");
const points = @import("points.zig");
const stops = @import("stops.zig");

const atomic = os.atomic;
const testing = std.testing;

const by_a: debugger.By = .{ .owner = "a", .plugin = "a" };
const by_b: debugger.By = .{ .owner = "b", .plugin = "b" };

var calls: atomic.Value(u32) = .init(0);

/// A few instructions to step through.
noinline fn target(x: u32) u32 {
    _ = calls.fetchAdd(1, .monotonic);
    return x *% 3 +% 1;
}

/// Calls `target`, so there's a call to step over.
noinline fn outer(x: u32) u32 {
    return target(x) +% 1;
}

fn targetAt() usize {
    return @intFromPtr(&target);
}

fn outerAt() usize {
    return @intFromPtr(&outer);
}

fn byteAt(address: usize) u8 {
    return @as(*const volatile u8, @ptrFromInt(address)).*;
}

const Call = struct { at: usize, after: usize };

fn callIn(from: usize) !Call {
    var here = from;
    for (0..64) |_| {
        const d = try asm_.insn.decode(here);
        if (d.isCall()) return .{ .at = here, .after = here + d.len };
        here += d.len;
    }
    return error.NoCall;
}

/// Turned on for a test, with this thread asking. `end` it.
const Session = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    /// The last stop seen.
    seen: u32 = 0,

    fn start(s: *Session) !void {
        stops.stops_ours = true;
        _ = try s.stopped();
    }

    fn end(s: *Session) void {
        debugger.deinit();
        stops.stops_ours = false;
        s.arena.deinit();
    }

    fn stopped(s: *Session) ![]W.StoppedThread {
        return debugger.stopped(s.arena.allocator());
    }

    /// The next to stop.
    fn next(s: *Session) !W.StoppedThread {
        for (0..2000) |_| {
            for (try s.stopped()) |t| if (t.id != s.seen) {
                s.seen = t.id;
                return t;
            };
            os.thread.sleepMs(1);
        }
        return error.TimedOut;
    }

    /// For `ms`, asking as a panel would.
    fn watch(s: *Session, ms: u32) !void {
        for (0..ms / 2) |_| {
            _ = try s.stopped();
            os.thread.sleepMs(2);
        }
    }

    fn breakpoint(s: *Session, address: usize) !W.Breakpoint {
        for (try debugger.breakpoints(s.arena.allocator())) |b| if (b.address == address) return b;
        return error.NotThere;
    }
};

const Caller = struct {
    result: atomic.Value(u32) = .init(0),
    id: atomic.Value(u32) = .init(0),
    go: os.sync.Signal = .{},
    function: *const fn (u32) u32,

    fn run(c: *Caller) void {
        c.id.store(os.thread.currentId(), .release);
        _ = c.go.wait(null);
        c.result.store(c.function(4), .release);
    }

    /// Starts it with the debug registers set, which a new thread gets soon after.
    fn start(c: *Caller) !os.thread.Thread {
        const t = try os.thread.spawn("test", c, run);
        while (c.id.load(.acquire) == 0) os.thread.sleepMs(1);
        @import("registers.zig").refresh();
        c.go.set();
        return t;
    }
};

const Spinner = struct {
    ticks: atomic.Value(u32) = .init(0),
    stop: atomic.Value(bool) = .init(false),

    fn run(s: *Spinner) void {
        while (!s.stop.load(.acquire)) _ = s.ticks.fetchAdd(1, .monotonic);
    }
};

test "breakpoints count, and never stop whoever asks" {
    var s: Session = .{};
    defer s.end();
    try s.start();
    for ([_]W.BreakpointKind{ .hardware, .software }) |kind| {
        try debugger.set(targetAt(), .{ .kind = kind, .stop = .none }, by_a);
        defer debugger.remove(targetAt());
        for (0..3) |_| try testing.expectEqual(4, target(1));
        try testing.expectEqual(3, (try s.breakpoint(targetAt())).hits);

        // Stopping, but not this thread
        try debugger.set(targetAt(), .{ .kind = kind }, by_a);
        try testing.expectEqual(4, target(1));
        try testing.expectEqual(4, (try s.breakpoint(targetAt())).hits);

        try debugger.set(targetAt(), .{ .kind = kind, .on = false }, by_a);
        try testing.expectEqual(4, target(1));
        const off = try s.breakpoint(targetAt());
        try testing.expectEqual(4, off.hits);
        try testing.expect(!off.options.on);
    }
    try testing.expectEqual(0, (try debugger.breakpoints(s.arena.allocator())).len);
    try testing.expectError(error.InvalidAddress, debugger.set(0x10, .{}, by_a));
}

test "one stops a thread, which then steps" {
    for ([_]W.BreakpointKind{ .hardware, .software }) |kind| {
        var s: Session = .{};
        defer s.end();
        try s.start();
        try debugger.set(targetAt(), .{ .kind = kind }, by_a);
        var caller: Caller = .{ .function = target };
        const t = try caller.start();
        const hit = try s.next();
        try testing.expectEqual(targetAt(), context.ipOf(&hit.cpu));
        try testing.expectEqual(.breakpoint, hit.reason);
        try testing.expectEqual((try s.breakpoint(targetAt())).id, hit.breakpoint);
        try testing.expectEqual(caller.id.load(.acquire), hit.thread);
        try testing.expectEqual(0, caller.result.load(.acquire));

        try debugger.@"resume"(hit.id, .into, 0);
        try testing.expectError(error.NotStopped, debugger.@"resume"(hit.id, .run, 0));
        const stepped = try s.next();
        try testing.expectEqual(.step, stepped.reason);
        try testing.expectEqual(targetAt() + lengthAt(targetAt()), context.ipOf(&stepped.cpu));

        try debugger.@"resume"(stepped.id, .run, 0);
        t.join();
        try testing.expectEqual(13, caller.result.load(.acquire));
        try testing.expectEqual(1, (try s.breakpoint(targetAt())).hits);
    }
}

/// The length of the original instruction.
fn lengthAt(address: usize) usize {
    var bytes: [asm_.insn.max_len]u8 = undefined;
    _ = mem.probe.read(address, &bytes);
    debugger.hide(address, &bytes);
    return (asm_.insn.decodeBytes(&bytes, address) catch unreachable).len;
}

test "stopping all holds the others, through a step too" {
    var spinner: Spinner = .{};
    const spinning = try os.thread.spawn("test", &spinner, Spinner.run);
    defer {
        spinner.stop.store(true, .release);
        spinning.join();
    }
    // Last, so they're released before joining it
    var s: Session = .{};
    defer s.end();
    try s.start();
    try debugger.set(targetAt(), .{ .stop = .all }, by_a);
    var caller: Caller = .{ .function = target };
    const t = try caller.start();
    var hit = try s.next();
    const held = try heldAt(&s, &spinner);
    for (0..5) |_| {
        try debugger.@"resume"(hit.id, .into, 0);
        hit = try s.next();
        try testing.expectEqual(.step, hit.reason);
    }
    try s.watch(20);
    try testing.expectEqual(held, spinner.ticks.load(.monotonic));

    // One more while they're held
    try debugger.set(outerAt(), .{}, by_a);
    debugger.remove(outerAt());
    debugger.resumeAll();
    t.join();
    for (0..2000) |_| {
        if (spinner.ticks.load(.monotonic) != held) break;
        os.thread.sleepMs(1);
    }
    try testing.expect(spinner.ticks.load(.monotonic) != held);
}

/// Where the spinner is once it's still.
fn heldAt(s: *Session, spinner: *const Spinner) !u32 {
    for (0..400) |_| {
        const before = spinner.ticks.load(.monotonic);
        try s.watch(10);
        if (spinner.ticks.load(.monotonic) == before) return before;
    }
    return error.TimedOut;
}

test "a thread goes on once nobody asks, and doesn't stop till someone does" {
    var s: Session = .{};
    defer s.end();
    try s.start();
    try debugger.set(targetAt(), .{}, by_a);
    var caller: Caller = .{ .function = target };
    const t = try caller.start();
    _ = try s.next();
    t.join();
    try testing.expectEqual(13, caller.result.load(.acquire));
    var again: Caller = .{ .function = target };
    (try again.start()).join();
    try testing.expectEqual(13, again.result.load(.acquire));
    try testing.expectEqual(2, (try s.breakpoint(targetAt())).hits);
}

test "an int3 is hidden, kept through writes, and keeps hooks off" {
    var s: Session = .{};
    defer s.end();
    try s.start();
    const call = try callIn(outerAt());
    const before = byteAt(call.at);
    try debugger.set(call.at, .{}, by_a);
    try testing.expectEqual(0xCC, byteAt(call.at));
    var seen: [3]u8 = undefined;
    try testing.expect(mem.probe.read(call.at - 1, &seen));
    debugger.hide(call.at - 1, &seen);
    try testing.expectEqual(before, seen[1]);
    try testing.expect(debugger.write(call.at, &.{before}));
    try testing.expectEqual(0xCC, byteAt(call.at));
    try testing.expectError(error.AlreadyHooked, hook.Patch.create(call.at, &.{0x90}, .{}, .{}));

    for (0..2) |_| try testing.expectEqual(14, outer(4));
    try testing.expectEqual(2, (try s.breakpoint(call.at)).hits);
    try testing.expectEqual(0xCC, byteAt(call.at));
    debugger.remove(call.at);
    try testing.expectEqual(before, byteAt(call.at));
    (try hook.Patch.create(call.at, &.{before}, .{}, .{})).destroy();
}

test "over a call, then out" {
    for ([_]W.BreakpointKind{ .hardware, .software }) |kind| {
        var s: Session = .{};
        defer s.end();
        try s.start();
        const call = try callIn(outerAt());
        try debugger.set(call.at, .{ .kind = kind }, by_a);
        var caller: Caller = .{ .function = outer };
        const t = try caller.start();
        const hit = try s.next();
        try testing.expectEqual(call.at, context.ipOf(&hit.cpu));
        const stack = try debugger.callStack(s.arena.allocator(), hit.thread);
        try testing.expect(stack.len >= 2);
        try testing.expectEqual(call.at, stack[0]);

        const called = calls.load(.monotonic);
        try debugger.@"resume"(hit.id, .over, 0);
        const over = try s.next();
        try testing.expectEqual(.step, over.reason);
        try testing.expectEqual(call.after, context.ipOf(&over.cpu));
        try testing.expectEqual(called + 1, calls.load(.monotonic));

        // Not a call, so one instruction
        try debugger.@"resume"(over.id, .over, 0);
        const next = try s.next();
        try testing.expectEqual(call.after + lengthAt(call.after), context.ipOf(&next.cpu));

        try debugger.@"resume"(next.id, .out, 0);
        const out = try s.next();
        try testing.expectEqual(stack[1], context.ipOf(&out.cpu));
        try debugger.@"resume"(out.id, .run, 0);
        t.join();
        try testing.expectEqual(14, caller.result.load(.acquire));
    }
}

test "to an address, and on from another" {
    var s: Session = .{};
    defer s.end();
    try s.start();
    const call = try callIn(outerAt());
    try debugger.set(outerAt(), .{}, by_a);
    var caller: Caller = .{ .function = outer };
    const t = try caller.start();
    const hit = try s.next();
    try debugger.@"resume"(hit.id, .to, call.at);
    const there = try s.next();
    try testing.expectEqual(call.at, context.ipOf(&there.cpu));

    var cpu = there.cpu;
    context.setIpOf(&cpu, 0x10);
    try testing.expectError(error.InvalidAddress, debugger.setCpu(there.id, &cpu));
    context.setIpOf(&cpu, call.after);
    try debugger.setCpu(there.id, &cpu);
    try testing.expectEqual(call.after, context.ipOf(&(try s.stopped())[0].cpu));

    // Past the call, so `target` never runs
    const called = calls.load(.monotonic);
    try debugger.@"resume"(there.id, .run, 0);
    t.join();
    try testing.expectEqual(called, calls.load(.monotonic));
    try testing.expectError(error.NotStopped, debugger.setCpu(there.id, &cpu));
}

test "one's owner takes its own with it" {
    var s: Session = .{};
    defer s.end();
    try s.start();
    try debugger.set(targetAt(), .{}, by_a);
    try debugger.set(outerAt(), .{}, by_b);
    debugger.leave(by_a.owner);
    const left = try debugger.breakpoints(s.arena.allocator());
    try testing.expectEqual(1, left.len);
    try testing.expectEqualStrings("b", left[0].plugin.slice());
}

test "they come and go while threads run through them" {
    const Runner = struct {
        stop: atomic.Value(bool) = .init(false),
        wrong: atomic.Value(bool) = .init(false),

        fn run(r: *@This()) void {
            while (!r.stop.load(.acquire)) if (outer(4) != 14) r.wrong.store(true, .release);
        }
    };
    var s: Session = .{};
    defer s.end();
    try s.start();
    var runner: Runner = .{};
    var threads: [4]os.thread.Thread = undefined;
    for (&threads) |*t| t.* = try os.thread.spawn("test", &runner, Runner.run);
    defer {
        runner.stop.store(true, .release);
        for (threads) |t| t.join();
    }
    for (0..100) |i| {
        const kind: W.BreakpointKind = if (i % 4 == 0) .hardware else .software;
        try debugger.set(targetAt(), .{ .kind = kind, .stop = .none }, by_a);
        try debugger.set(outerAt(), .{ .stop = .none }, by_a);
        os.thread.yield();
        debugger.remove(targetAt());
        debugger.remove(outerAt());
    }
    try testing.expect(!runner.wrong.load(.acquire));
}

const Crash = struct {
    ctx: context.CONTEXT align(16),

    /// It went on.
    went: ?bool = null,

    fn init(address: usize) Crash {
        var c: Crash = .{ .ctx = std.mem.zeroes(context.CONTEXT) };
        var cpu = std.mem.zeroes(asm_.Cpu);
        context.setIpOf(&cpu, address);
        context.write(&c.ctx, &cpu);
        return c;
    }

    fn run(c: *Crash) void {
        c.went = points.crashed(&c.ctx, .{ .reason = .crash, .mode = .all, .code = 0xC0000005, .fault = 0x10 });
    }
};

test "a crash stops till it's told what to do" {
    // Nobody's asking
    var early: Crash = .init(targetAt());
    early.run();
    try testing.expectEqual(false, early.went);

    var s: Session = .{};
    defer s.end();
    try s.start();
    var skipping: Crash = .init(targetAt());
    var t = try os.thread.spawn("test", &skipping, Crash.run);
    const stop = try s.next();
    try testing.expectEqual(.crash, stop.reason);
    try testing.expectEqual(0xC0000005, stop.code);
    try testing.expectEqual(0x10, stop.fault.get());
    try debugger.@"resume"(stop.id, .skip, 0);
    t.join();
    try testing.expectEqual(true, skipping.went);
    try testing.expectEqual(targetAt() + lengthAt(targetAt()), context.ip(&skipping.ctx));

    var crashing: Crash = .init(targetAt());
    t = try os.thread.spawn("test", &crashing, Crash.run);
    try debugger.@"resume"((try s.next()).id, .crash, 0);
    t.join();
    try testing.expectEqual(false, crashing.went);
    try testing.expectEqual(targetAt(), context.ip(&crashing.ctx));
}
