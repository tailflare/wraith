//! `Wraith.Debugger`: a plugin's way to the one debugger, in `host_debug`.

const std = @import("std");
const os = @import("lib_os");
const asm_ = @import("host_asm");
const debug = @import("host_debug");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Fibers = @import("host_fibers").Fibers;
const W = wraith.Wraith;
const skry = wraith.skry;
const debugger = debug.debugger;

/// A plugin's `Things`, as its debugger.
pub const Api = opaque {
    pub fn set(x: *Api, address: usize, options: W.BreakpointOptions) W.DebuggerError {
        return .from(if (debugger.set(address, options, x.by())) {} else |err| x.explained(err, address));
    }

    pub fn remove(_: *Api, address: usize) void {
        debugger.remove(address);
    }

    pub fn breakpoints(_: *Api) skry.ConstSlice(W.Breakpoint) {
        const a = Answers.fresh() catch return .empty;
        return .from(debugger.breakpoints(a) catch return .empty);
    }

    pub fn stopped(_: *Api) skry.ConstSlice(W.StoppedThread) {
        const a = Answers.fresh() catch return .empty;
        const out = debugger.stopped(a) catch return .empty;
        for (out) |*t| t.name = .from(os.thread.nameOf(a, t.thread) catch "");
        return .from(out);
    }

    pub fn @"resume"(x: *Api, id: u32, how: W.ResumeHow, to: usize) W.DebuggerError {
        return .from(if (debugger.@"resume"(id, how, to)) {} else |err| switch (err) {
            error.InvalidAddress => switch (how) {
                .out => x.fail(error.InvalidAddress, "can't find where it returns to", .{}),
                .skip => x.fail(error.InvalidAddress, "it isn't at an instruction", .{}),
                else => x.explained(err, to),
            },
            else => x.explained(err, to),
        });
    }

    pub fn resumeAll(_: *Api) void {
        debugger.resumeAll();
    }

    pub fn setCpu(x: *Api, id: u32, cpu: *const W.Cpu) W.DebuggerError {
        return .from(if (debugger.setCpu(id, cpu)) {} else |err| x.explained(err, if (asm_.bits == 64) cpu.rip else cpu.eip));
    }

    pub fn threads(_: *Api) skry.ConstSlice(W.ThreadInfo) {
        const a = Answers.fresh() catch return .empty;
        return .from(debugger.threads.list(a) catch return .empty);
    }

    pub fn callStack(_: *Api, thread: u32) skry.ConstSlice(usize) {
        const a = Answers.fresh() catch return .empty;
        return .from(debugger.callStack(a, thread) catch return .empty);
    }

    pub fn registers(_: *Api, thread: u32) skry.Opt(asm_.Cpu) {
        return .from(debugger.registersOf(thread));
    }

    pub fn hold(x: *Api, thread: u32, on: bool) W.DebuggerError {
        const did = if (on) debugger.threads.hold(thread, x.by()) else debugger.threads.let(thread);
        return .from(if (did) {} else |err| switch (err) {
            error.InvalidThread => x.fail(error.InvalidThread, "thread {d} is gone, or belongs to Wraith", .{thread}),
            error.Busy => x.fail(error.Failed, "the thread is holding something every thread needs", .{}),
            error.OutOfMemory => x.fail(error.Failed, "out of memory", .{}),
        });
    }

    pub fn tasks(x: *Api) skry.ConstSlice(W.TaskInfo) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.tasksIn(a) catch return .empty);
    }

    fn tasksIn(x: *Api, a: std.mem.Allocator) error{OutOfMemory}![]W.TaskInfo {
        var found: std.ArrayList(Fibers.Info) = .empty;
        try x.fibers().list(a, &found);
        const now = os.time.nanos();
        const out = try a.alloc(W.TaskInfo, found.items.len);
        for (out, found.items) |*to, t| {
            const record = Tasks.recordOf(t.meter);
            to.* = .{
                .id = t.id,
                .plugin = .from(if (record) |r| r.owner else ""),
                .scope = .from(if (record) |r| r.name else ""),
                .from = t.from,
                .state = switch (t.state) {
                    .ready => .ready,
                    .running => .running,
                    .waiting => .waiting,
                    .done => .done,
                },
                .thread = t.thread,
                .cancelled = t.cancelled,
                .since = now -| t.since,
                .age = (if (t.state == .done) t.since else now) -| t.started,
            };
        }
        return out;
    }

    pub fn taskStack(x: *Api, id: u64) skry.ConstSlice(usize) {
        const a = Answers.fresh() catch return .empty;
        var found: std.ArrayList(usize) = .empty;
        var l: Looking = .{ .out = &found };
        while (!l.done) {
            found.ensureTotalCapacity(a, @max(found.capacity * 2, 64)) catch return .empty;
            found.clearRetainingCapacity();
            l.done = true;
            x.fibers().lookAt(id, &l, Looking.look);
        }
        return .from(found.items);
    }

    const Looking = struct {
        out: *std.ArrayList(usize),
        done: bool = false,

        /// With its stack held, so it's quick.
        fn look(l: *Looking, at: *const Fibers.Context) void {
            l.done = debugger.threads.fill(l.out, at);
        }
    };

    pub fn cancelTask(x: *Api, id: u64) void {
        x.fibers().cancelOne(id);
    }

    fn fibers(x: *Api) *Fibers {
        return x.things().tasks.fibers;
    }

    fn by(x: *Api) debugger.By {
        return .{ .owner = x.things(), .plugin = x.things().id };
    }

    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    fn fail(x: *Api, err: W.DebuggerError.Error, comptime fmt: []const u8, args: anytype) W.DebuggerError.Error {
        return rt.explain(x.things().tasks.runtime, err, fmt, args);
    }

    fn explained(x: *Api, err: debugger.Error, address: usize) W.DebuggerError.Error {
        return switch (err) {
            error.InvalidAddress => x.fail(error.InvalidAddress, "no code at 0x{x}", .{address}),
            error.AlreadyPatched => x.fail(error.AlreadyPatched, "0x{x} is hooked or patched, so only a hardware breakpoint works there", .{address}),
            error.NoneFree => x.fail(error.NoneFree, "all four debug registers are in use by watches or hardware breakpoints", .{}),
            error.NotStopped => x.fail(error.NotStopped, "that thread has continued", .{}),
            error.CantInstall => x.fail(error.Failed, "Windows refused", .{}),
            error.OutOfMemory => x.fail(error.Failed, "out of memory", .{}),
        };
    }
};

const tests = struct {
    const Scopes = @import("../Scopes.zig");

    const testing = std.testing;
    const mem = @import("host_mem");

    // With an asm barrier, or the call's folded
    noinline fn target(x: u32) callconv(.c) u32 {
        var y = x;
        asm volatile (""
            : [y] "+r" (y),
        );
        return y + 3;
    }

    const Caller = struct {
        result: u32 = 0,

        fn run(c: *Caller) void {
            c.result = target(1);
        }
    };

    test "a plugin stops a thread, changes its registers and lets it go, and unloading takes its breakpoints" {
        debug.stops.stops_ours = true;
        defer debug.stops.stops_ours = false;
        var h: @import("../Harness.zig") = undefined;
        try h.init(true);
        defer h.deinit();
        defer debugger.deinit();
        try mem.probe.init();
        defer mem.probe.deinit();
        const d = h.plugins[0].debugger();
        const at = @intFromPtr(&target);
        try testing.expectEqual(0, d.stopped().len);
        try d.set(at, .{});
        try testing.expectError(error.InvalidAddress, d.set(0x10, .{}));
        try testing.expectEqualStrings("no code at 0x10", rt.explanation(h.runtime, error.InvalidAddress));
        var caller: Caller = .{};
        const t = try os.thread.spawn("test", &caller, Caller.run);
        const stop = for (0..5000) |_| {
            const all = d.stopped();
            if (all.len > 0) break all[0];
            os.thread.sleepMs(1);
        } else return error.TimedOut;
        try testing.expectEqual(.breakpoint, stop.reason);
        try testing.expectEqual(at, d.callStack(stop.thread)[0]);
        var cpu = stop.cpu;
        if (asm_.bits == 64) {
            try testing.expectEqual(1, cpu.rcx);
            cpu.rcx = 10;
            try d.setCpu(stop.id, &cpu);
            // The argument's on the stack, past the return address
        } else try testing.expect(mem.probe.write(cpu.esp + 4, &std.mem.toBytes(@as(u32, 10))));
        const there = d.breakpoints();
        try testing.expectEqual(1, there[0].hits);
        try testing.expectEqualStrings(h.plugins[0].things.id, there[0].plugin.slice());
        try d.@"resume"(stop.id, .run, 0);
        t.join();
        try testing.expectEqual(13, caller.result);
        try testing.expectError(error.NotStopped, d.@"resume"(stop.id, .run, 0));

        h.plugins[0].unload();
        try testing.expectEqual(0, h.plugins[1].debugger().breakpoints().len);
    }

    const Parked = struct {
        tasks: W.Tasks,

        fn run(p: *Parked) void {
            _ = p.tasks.sleep(-1);
        }
    };

    test "a plugin's task is listed by its scope, with its stack, and cancelled" {
        var h: @import("../Harness.zig") = undefined;
        try h.init(true);
        defer h.deinit();
        try mem.probe.init();
        defer mem.probe.deinit();
        const d = h.plugins[0].debugger();
        var p: Parked = .{ .tasks = .from(&h.plugins[0].tasks) };
        for ([_][]const u8{ "park here", "" }) |name| {
            const in = try Scopes.find(h.plugins[0].things.id, name);
            const entered = in.enter();
            try testing.expect(p.tasks.spawn(.init(&p, Parked.run)));
            in.leave(entered);
            const id = found: for (0..500) |_| {
                for (d.tasks()) |t| if (t.state == .waiting and t.from != 0 and std.mem.eql(u8, t.scope.slice(), name)) {
                    try testing.expectEqualStrings(h.plugins[0].things.id, t.plugin.slice());
                    break :found t.id;
                };
                os.thread.sleepMs(10);
            } else return error.TimedOut;
            try testing.expect(d.taskStack(id).len > 3);
            d.cancelTask(id);
            for (0..500) |_| {
                const state = for (d.tasks()) |t| {
                    if (t.id == id) break t.state;
                } else return error.NotListed;
                if (state == .done) break;
                os.thread.sleepMs(10);
            } else return error.TimedOut;
        }
        const all = d.threads();
        for (all) |t| {
            if (t.id == os.thread.currentId()) break;
        } else return error.NotListed;
        try testing.expectError(error.InvalidThread, d.hold(1, true));
    }
};

test {
    _ = tests;
}
