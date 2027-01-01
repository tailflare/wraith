//! `Wraith.Watches`: a plugin's memory watches, in `host_debug`.
const os = @import("lib_os");
const usage = @import("lib_usage");
const debug = @import("host_debug");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const gpa = usage.heap.named("watches");

/// A plugin's `Things`, for its `Wraith.Watches`.
pub const Api = opaque {
    const R = skry.Result(W.WatchError, W.Watch);

    pub fn memory(x: *Api, address: usize, size: u32, kind: W.WatchKind) R {
        return x.started(address, debug.Watch.onMemory(gpa, address, size, kind));
    }

    pub fn instruction(x: *Api, address: usize) R {
        return x.started(address, debug.Watch.onInstruction(gpa, address));
    }

    pub fn inUse(_: *Api) u32 {
        return debug.registers.inUse();
    }

    fn started(x: *Api, address: usize, made: debug.Watch.Error!*debug.Watch) R {
        const things: *Things = @ptrCast(@alignCast(x));
        const r = things.tasks.runtime;
        const on = made catch |err| return .from(switch (err) {
            error.NoneFree => rt.explain(r, error.NoneFree, "all four debug registers are in use", .{}),
            error.Unreadable => rt.explain(r, error.Unreadable, "nothing at 0x{x}", .{address}),
            error.InvalidInstruction => rt.explain(r, error.InvalidInstruction, "no instruction at 0x{x}", .{address}),
            error.CantInstall => rt.explain(r, error.Failed, "Windows refused", .{}),
            error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        });
        const w = gpa.create(Watch) catch {
            on.destroy();
            return .from(rt.explain(r, error.Failed, "out of memory", .{}));
        };
        w.* = .{ .thing = .{ .things = things, .end = Watch.ended, .destroy = Watch.destroy }, .on = on };
        things.add(&w.thing) catch {
            Watch.destroy(&w.thing);
            return .from(rt.explain(r, error.Failed, "the plugin's unloading", .{}));
        };
        return .from(W.Watch.from(w));
    }
};

const Watch = struct {
    thing: Things.Thing,
    on: *debug.Watch,

    fn ended(t: *Things.Thing) void {
        t.as(Watch).on.stop();
    }

    fn destroy(t: *Things.Thing) void {
        const w = t.as(Watch);
        w.on.destroy();
        gpa.destroy(w);
    }

    pub fn uses(w: *Watch) skry.ConstSlice(W.WatchUse) {
        const a = Answers.fresh() catch return .empty;
        return .from(w.on.uses(a) catch return .empty);
    }

    pub fn missed(w: *Watch) u64 {
        return w.on.missed.load(.monotonic);
    }

    pub fn size(w: *Watch) u32 {
        return w.on.size;
    }

    pub fn clear(w: *Watch) void {
        w.on.clear();
    }

    pub fn stop(w: *Watch) void {
        w.on.stop();
    }

    pub fn drop(w: *Watch) void {
        w.thing.drop();
    }
};

const tests = struct {
    const std = @import("std");
    const mem = @import("host_mem");

    const testing = std.testing;

    /// The watched value, and the next.
    var pair: [2]u32 align(8) = @splat(0);
    const speed = &pair[0];

    noinline fn drive(to: *volatile u32) void {
        to.* += 5;
    }

    test "a plugin finds what writes a value, then what that uses, and unloading frees its watches" {
        var h: @import("../Harness.zig") = undefined;
        try h.init(true);
        defer h.deinit();
        try mem.probe.init();
        defer mem.probe.deinit();
        const watches = h.plugins[0].watches();
        const w = try watches.memory(@intFromPtr(speed), 4, .writes);
        pair[1] = 7;
        drive(speed);
        const writes = w.uses();
        try testing.expectEqual(1, writes.len);
        try testing.expectEqual(5, writes[0].value);
        const at = writes[0].instruction.get().?;
        const uses = try watches.instruction(at);
        try testing.expectEqual(2, watches.inUse());
        drive(speed);
        const used = uses.uses();
        try testing.expectEqual(1, used.len);
        try testing.expectEqual(@intFromPtr(speed), used[0].address);
        try testing.expectEqual(1, used[0].times);
        uses.drop();

        const more = [_]W.Watch{ try watches.memory(@intFromPtr(speed), 1, .reads), try watches.memory(@intFromPtr(speed), 2, .reads), try watches.memory(@intFromPtr(speed), 4, .reads) };
        try testing.expectError(error.NoneFree, watches.memory(@intFromPtr(speed), 4, .reads));
        more[0].stop();
        const again = try h.plugins[1].watches().memory(@intFromPtr(speed), 4, .reads);
        again.drop();
        h.plugins[0].unload();
        try testing.expectEqual(debug.registers.DebugRegisters{}, debug.registers.current());
    }
};

test {
    _ = tests;
}
