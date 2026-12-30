//! Pending daemon requests. Answers are handled in `step`, so nothing waits. Model thread only.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const Done = @import("wraith").Skry.Done;

const Calls = @This();

a: std.mem.Allocator,
io: std.Io,
runtime: rt.Runtime,

/// Signaled when one is answered, on any thread.
bell: *os.sync.Signal,

/// Told why one failed.
trouble: Trouble,

all: std.ArrayList(*Call) = .empty,

pub const Trouble = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, why: []const u8) void };

/// Valid until it's answered.
pub const Call = struct {
    calls: *Calls,
    does: *const Does,
    quiet: bool,

    /// Its promise is gone, so don't use it.
    cancelled: bool = false,

    done: ?rt.Resolver = null,

    const Does = struct {
        settled: *const fn (x: *Call) bool,
        cancel: *const fn (x: *Call) void,

        /// Calls its handler with any answer, then frees it.
        end: *const fn (x: *Call, answered: bool) void,
    };

    /// The next `step` hears nothing from it, unless it's answered already.
    pub fn cancel(x: *Call) void {
        if (x.cancelled or x.does.settled(x)) return;
        x.cancelled = true;
        x.does.cancel(x);
        x.calls.bell.set();
    }

    /// Done once it's been heard.
    pub fn promise(x: *Call) Done {
        const pair = rt.make(x.calls.runtime, Done) catch return .none;
        x.done = pair.resolver;
        return pair.promise;
    }
};

/// What `P` gives, without the errors it can give instead.
pub fn Answer(comptime P: type) type {
    return @typeInfo(rt.Awaited(P, error{Canceled})).error_union.payload;
}

pub fn deinit(c: *Calls) void {
    c.drop();
    c.all.deinit(c.a);
}

/// Calls `then` with the result of `p`, or null if it failed, which is shown as an error. Returns null if already answered.
pub fn ask(c: *Calls, p: anytype, ctx: anytype, comptime then: fn (@TypeOf(ctx), ?Answer(@TypeOf(p))) void) ?*Call {
    return c.put(p, ctx, then, false);
}

/// Like `ask`, for requests the player didn't make, so errors aren't shown.
pub fn askQuietly(c: *Calls, p: anytype, ctx: anytype, comptime then: fn (@TypeOf(ctx), ?Answer(@TypeOf(p))) void) void {
    _ = c.put(p, ctx, then, true);
}

fn put(c: *Calls, p: anytype, ctx: anytype, comptime then: anytype, quiet: bool) ?*Call {
    const One = struct {
        call: Call,
        p: @TypeOf(p),
        ctx: @TypeOf(ctx),

        const does: Call.Does = .{ .settled = settled, .cancel = cancel, .end = end };

        fn settled(x: *Call) bool {
            return of(x).p.settled();
        }

        fn cancel(x: *Call) void {
            _ = of(x).p.cancel();
        }

        fn end(x: *Call, answered: bool) void {
            const o = of(x);
            const calls = x.calls;
            if (answered and !x.cancelled) then(o.ctx, calls.take(o.p, x.quiet)) else {
                if (!x.cancelled) o.p.drop();
                then(o.ctx, null);
            }
            if (x.done) |d| rt.resolve(d, {});
            calls.a.destroy(o);
        }

        fn of(x: *Call) *@This() {
            return @alignCast(@fieldParentPtr("call", x));
        }
    };
    if (p.table == null) {
        then(ctx, null);
        return null;
    }
    const o = c.a.create(One) catch {
        p.drop();
        then(ctx, null);
        return null;
    };
    o.* = .{ .call = .{ .calls = c, .does = &One.does, .quiet = quiet }, .p = p, .ctx = ctx };
    c.all.append(c.a, &o.call) catch {
        One.end(&o.call, false);
        return null;
    };
    p.then(.init(c.bell, os.sync.Signal.set), .none);
    return &o.call;
}

fn take(c: *Calls, p: anytype, quiet: bool) ?Answer(@TypeOf(p)) {
    return rt.await(c.io, p) catch |err| {
        c.failed(err, quiet);
        return null;
    };
}

/// Not a word of one that was cancelled, or of the daemon going, which shows anyway.
fn failed(c: *Calls, err: anyerror, quiet: bool) void {
    const why = rt.explanation(c.runtime, err);
    if (!quiet and err != error.cancelled and err != error.gone) c.trouble.func(c.trouble.ctx, if (why.len > 0) why else @errorName(err));
}

/// Handles one finished call. Returns whether there was one.
pub fn step(c: *Calls) bool {
    for (c.all.items, 0..) |x, i| if (x.cancelled or x.does.settled(x)) {
        _ = c.all.orderedRemove(i);
        x.does.end(x, true);
        return true;
    };
    return false;
}

/// None of them will be answered, as the daemon's gone.
pub fn drop(c: *Calls) void {
    while (c.all.pop()) |x| x.does.end(x, false);
}
const Skry = @import("wraith").Skry;

const tests = struct {
    const testing = std.testing;
    const skry_rt = @import("skry_rt");

    const Test = struct {
        calls: Calls,
        heard: [8]?u32 = undefined,
        count: usize = 0,
        said: [16]u8 = undefined,
        len: usize = 0,

        fn hear(t: *Test, got: ?u32) void {
            t.heard[t.count] = got;
            t.count += 1;
        }

        fn say(ctx: *anyopaque, why: []const u8) void {
            const t: *Test = @ptrCast(@alignCast(ctx));
            t.len = why.len;
            @memcpy(t.said[0..why.len], why);
        }
    };

    test "each is heard as it's answered, with why it failed said, unless it's quiet or the daemon went" {
        var bell: os.sync.Signal = .{};
        const runtime: rt.Runtime = .from(try skry_rt.Runtime.create(testing.allocator));
        defer runtime.drop();
        var t: Test = .{ .calls = .{ .a = testing.allocator, .io = testing.io, .runtime = runtime, .bell = &bell, .trouble = undefined } };
        t.calls.trouble = .{ .ctx = &t, .func = Test.say };
        defer t.calls.deinit();
        const P = Skry.Promise(u32);

        const one = try rt.make(runtime, P);
        const two = try rt.make(runtime, P);
        const call = t.calls.ask(one.promise, &t, Test.hear).?;
        const done = call.promise();
        defer done.drop();
        _ = t.calls.ask(two.promise, &t, Test.hear);
        try testing.expect(!t.calls.step());
        rt.resolve(two.resolver, @as(u32, 2));
        try testing.expect(bell.wait(0) and t.calls.step());
        try testing.expect(!done.settled());
        rt.resolve(one.resolver, @as(u32, 1));
        try testing.expect(t.calls.step() and done.settled());
        try testing.expectEqualSlices(?u32, &.{ 2, 1 }, t.heard[0..t.count]);

        _ = t.calls.askQuietly(P.failed(runtime, error.internal), &t, Test.hear);
        try testing.expect(t.calls.step() and t.len == 0);
        _ = t.calls.ask(P.failed(runtime, error.internal), &t, Test.hear);
        try testing.expect(t.calls.step());
        try testing.expectEqualStrings("internal", t.said[0..t.len]);

        const three = try rt.make(runtime, P);
        _ = t.calls.ask(three.promise, &t, Test.hear);
        t.calls.drop();
        three.resolver.fail(.gone);
        try testing.expectEqual(null, t.heard[0..].*[t.count - 1]);
        t.count = 0;
        try testing.expectEqual(null, t.calls.ask(@as(P, .none), &t, Test.hear));
        try testing.expectEqual(1, t.count);
    }

    test "a cancelled one is heard once, with nothing, whatever comes of it" {
        var bell: os.sync.Signal = .{};
        const runtime: rt.Runtime = .from(try skry_rt.Runtime.create(testing.allocator));
        defer runtime.drop();
        var t: Test = .{ .calls = .{ .a = testing.allocator, .io = testing.io, .runtime = runtime, .bell = &bell, .trouble = undefined } };
        t.calls.trouble = .{ .ctx = &t, .func = Test.say };
        defer t.calls.deinit();
        const P = Skry.Promise(u32);

        // The other side finishes before it's heard
        const one = try rt.make(runtime, P);
        const call = t.calls.ask(one.promise, &t, Test.hear).?;
        call.cancel();
        call.cancel();
        try testing.expect(one.resolver.cancelled());
        one.resolver.fail(.cancelled);
        try testing.expect(bell.wait(0) and t.calls.step());
        try testing.expect(!t.calls.step());
        try testing.expectEqualSlices(?u32, &.{null}, t.heard[0..t.count]);

        // And after
        const two = try rt.make(runtime, P);
        t.calls.ask(two.promise, &t, Test.hear).?.cancel();
        try testing.expect(bell.wait(0) and t.calls.step());
        rt.resolve(two.resolver, @as(u32, 2));

        // The daemon goes first
        const three = try rt.make(runtime, P);
        t.calls.ask(three.promise, &t, Test.hear).?.cancel();
        t.calls.drop();
        three.resolver.fail(.gone);

        // Answered already, so it's too late
        const four = try rt.make(runtime, P);
        const late = t.calls.ask(four.promise, &t, Test.hear).?;
        rt.resolve(four.resolver, @as(u32, 4));
        late.cancel();
        try testing.expect(t.calls.step());
        try testing.expectEqualSlices(?u32, &.{ null, null, null, 4 }, t.heard[0..t.count]);
        try testing.expectEqual(0, t.len);
    }
};

test {
    _ = tests;
}
