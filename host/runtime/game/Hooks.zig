//! `Wraith.Hooks`: a plugin's hooks, through `host_hook`.

const std = @import("std");
const asm_ = @import("host_asm");
const hook = @import("host_hook");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Game = @import("Game.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Error = W.HookError.Error;

/// A plugin's `Game`, as its hooks.
pub const Hooks = opaque {
    pub fn add(h: *Hooks, address: usize, detour: usize, options: W.HookOptions) skry.Result(W.HookError, W.Hook) {
        return .from(h.added(address, detour, options));
    }

    pub fn mid(h: *Hooks, address: usize, callback: Game.MidCallback, options: W.MidHookOptions) skry.Result(W.HookError, W.Hook) {
        return .from(h.reached(address, callback, options));
    }

    fn game(h: *Hooks) *Game {
        return @ptrCast(@alignCast(h));
    }

    fn added(h: *Hooks, at: usize, detour: usize, o: W.HookOptions) Error!W.Hook {
        const g = h.game();
        if (detour == 0) return rt.explain(g.runtime, error.InvalidAddress, "no detour given", .{});
        var why: Game.Names.Problem = .init(g.a);
        defer why.deinit();
        const address = if (o.pointer) at else g.names.managed.behind(at, &why) orelse return rt.explain(g.runtime, error.InvalidAddress, "{s}", .{why.message()});
        const c = g.newChange() catch |err| return h.explained(err, address);
        c.* = .{ .game = g, .what = undefined };
        const options: hook.Hook.Options = .{ .direct = h.direct(o.direct, address), .original = o.original, .by = g.by() };
        const made = (if (o.pointer) hook.Hook.createSlot(address, detour, options) else hook.Hook.createFn(address, detour, options)) catch |err| {
            g.a.destroy(c);
            return h.explained(err, address);
        };
        return h.tracked(c, made, address);
    }

    fn reached(h: *Hooks, address: usize, callback: Game.MidCallback, o: W.MidHookOptions) Error!W.Hook {
        const g = h.game();
        if (callback.table == null) return rt.explain(g.runtime, error.InvalidAddress, "no callback given", .{});
        const c = g.newChange() catch |err| {
            callback.drop();
            return h.explained(err, address);
        };
        c.* = .{ .game = g, .what = undefined, .callback = callback };
        const made = hook.Hook.createMid(address, .{ .ctx = c, .call = call }, o.replace, .{ .direct = h.direct(o.direct, address), .by = g.by() }) catch |err| {
            g.a.destroy(c);
            callback.drop();
            return h.explained(err, address);
        };
        return h.tracked(c, made, address);
    }

    fn call(ctx: *anyopaque, cpu: *asm_.Cpu) void {
        const c: *Game.Change = @ptrCast(@alignCast(ctx));
        c.callback.call(.{cpu});
    }

    /// Code that can't run on fibers is always direct, and so are C# hooks, as its runtime only scans real stacks.
    fn direct(h: *Hooks, asked: bool, address: usize) bool {
        return asked or !h.game().tasks.on_fibers or h.game().names.managed.isManaged(address);
    }

    fn tracked(h: *Hooks, c: *Game.Change, made: *hook.Hook, address: usize) Error!W.Hook {
        c.what = .{ .hook = made };
        h.game().track(c) catch |err| return h.explained(err, address);
        return .from(c);
    }

    fn explained(h: *Hooks, err: anyerror, address: usize) Error {
        const r = h.game().runtime;
        return switch (err) {
            error.AlreadyHooked => rt.explain(r, error.AlreadyHooked, "0x{x} is already patched{s}", .{ address, Game.holder(address) }),
            error.TargetModified => rt.explain(r, error.Changed, "0x{x} changed while it was being checked", .{address}),
            error.InvalidAddress, error.Unreadable => rt.explain(r, error.InvalidAddress, "nothing to hook at 0x{x}", .{address}),
            error.MisalignedPointer => rt.explain(r, error.InvalidAddress, "0x{x} isn't aligned, so it can't be a function pointer", .{address}),
            error.OutOfReach => rt.explain(r, error.Unhookable, "no room near 0x{x} for its hook", .{address}),
            error.DisassemblyFailed, error.UnsupportedInstruction, error.FunctionTooSmall, error.TooLong, error.SplitsInstruction => rt.explain(r, error.Unhookable, "can't move the code at 0x{x}: {t}", .{ address, err }),
            error.Closing => rt.explain(r, error.Failed, "the plugin's unloading", .{}),
            error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
            else => rt.explain(r, error.Failed, "can't hook 0x{x}: {t}", .{ address, err }),
        };
    }
};

const testing = std.testing;
const os = @import("lib_os");

const Target = fn (a: u32, b: u32) callconv(.c) u32;

// `noinline`, or optimized builds skip what's hooked
noinline fn sum(a: u32, b: u32) callconv(.c) u32 {
    return @as(*const volatile u32, &a).* +% @as(*const volatile u32, &b).*;
}

noinline fn product(a: u32, b: u32) callconv(.c) u32 {
    return @as(*const volatile u32, &a).* *% @as(*const volatile u32, &b).*;
}

var called: *const volatile Target = &sum;
var original: usize = 0;
var fibers: *@import("host_fibers").Fibers = undefined;
var as_task = false;

fn twice(a: u32, b: u32) callconv(.c) u32 {
    as_task = fibers.inTask();
    return 2 * @as(*const Target, @ptrFromInt(original))(a, b);
}

test "a detour runs as a task, calls on, and goes with its hook" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    fibers = &h.fibers;
    const made = try h.get(h.game.hooks().add(@intFromPtr(&sum), @intFromPtr(&twice), .{ .original = &original }));
    try testing.expectEqual(14, called(3, 4));
    try testing.expect(as_task);
    made.setEnabled(false);
    try testing.expectEqual(7, called(3, 4));
    made.setEnabled(true);
    made.drop();
    try testing.expectEqual(7, called(3, 4));

    const direct = try h.get(h.game.hooks().add(@intFromPtr(&sum), @intFromPtr(&twice), .{ .original = &original, .direct = true }));
    try testing.expectEqual(14, called(3, 4));
    try testing.expect(!as_task);
    direct.drop();

    var slot: usize = @intFromPtr(&sum);
    const pointer = try h.get(h.game.hooks().add(@intFromPtr(&slot), @intFromPtr(&twice), .{ .original = &original, .pointer = true }));
    try testing.expectEqual(14, @as(*const volatile *const Target, @ptrCast(&slot)).*(3, 4));
    try testing.expectEqual(7, called(3, 4));
    pointer.drop();
    try testing.expectEqual(@intFromPtr(&sum), slot);
}

const Adder = struct {
    reached: u32 = 0,
    dropped: bool = false,

    fn call(x: *Adder, cpu: *W.Cpu) void {
        x.reached += 1;
        if (@sizeOf(usize) == 8) cpu.rcx = 10 else {
            const args: [*]u32 = @ptrFromInt(cpu.esp);
            args[1] = 10;
        }
    }

    fn drop(x: *Adder) void {
        x.dropped = true;
    }
};

test "a callback gets and changes the registers, and is dropped with its hook or when there's none" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    var adder: Adder = .{};
    const made = try h.get(h.game.hooks().mid(@intFromPtr(&product), .owned(&adder, Adder.call, Adder.drop), .{}));
    const f: *const volatile *const Target = &struct {
        var at: *const Target = &product;
    }.at;
    try testing.expectEqual(40, f.*(3, 4));
    try testing.expectEqual(1, adder.reached);
    try testing.expect(!adder.dropped);
    made.drop();
    try testing.expect(adder.dropped);
    try testing.expectEqual(12, f.*(3, 4));

    var other: Adder = .{};
    try testing.expectError(error.InvalidAddress, h.game.hooks().mid(0x10, .owned(&other, Adder.call, Adder.drop), .{}).get());
    try testing.expectEqualStrings("nothing to hook at 0x10", rt.explanation(h.runtime, error.InvalidAddress));
    try testing.expect(other.dropped);
}

test "closing takes hooks out, newest first, and dropping one after does nothing" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    fibers = &h.fibers;
    const hooks = h.game.hooks();
    const first = try h.get(hooks.add(@intFromPtr(&sum), @intFromPtr(&twice), .{ .original = &original }));
    _ = try h.get(hooks.add(@intFromPtr(&product), @intFromPtr(&sum), .{}));
    h.game.close();
    try testing.expectEqual(7, called(3, 4));
    first.setEnabled(true);
    first.drop();
    try testing.expectError(error.Failed, hooks.add(@intFromPtr(&sum), @intFromPtr(&twice), .{}).get());
    try testing.expectEqual(7, called(3, 4));
    try testing.expect(!h.game.stuck);
}

/// A detour that waits forever, until it's cancelled.
const Waiter = struct {
    var tasks: W.Tasks = undefined;
    var in: std.atomic.Value(bool) = .init(false);
    var told = false;

    fn detour(a: u32, _: u32) callconv(.c) u32 {
        in.store(true, .release);
        told = !tasks.sleep(-1);
        return a;
    }

    fn run(_: *u32) void {
        _ = called(1, 2);
    }
};

test "a detour still waiting as its plugin unloads is cancelled" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    Waiter.tasks = .from(&h.tasks);
    _ = try h.get(h.game.hooks().add(@intFromPtr(&sum), @intFromPtr(&Waiter.detour), .{}));
    var none: u32 = 0;
    const thread = try os.thread.spawn("test", &none, Waiter.run);
    while (!Waiter.in.load(.acquire)) os.thread.sleepMs(1);
    h.tasks.cancel();
    h.game.close();
    thread.join();
    try testing.expect(Waiter.told);
    try testing.expect(!h.game.stuck);
}
