//! `Wraith.Hooks`: a plugin's hooks, through `host_hook`.

const std = @import("std");
const asm_ = @import("host_asm");
const hook = @import("host_hook");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Game = @import("Game.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Skry = wraith.Skry;
const Error = W.HookError.Error;

/// Any function, as the host sees it.
const AnyFn = fn () callconv(.c) void;
const Detour = W.Detour(AnyFn);

/// A plugin's `Game`, as its hooks.
pub const Hooks = opaque {
    pub fn add(h: *Hooks, F: *const Skry.FnShape, at: ?*const AnyFn, detour: Game.Detour, into: *Detour, options: W.HookOptions) W.HookError {
        return .from(h.said(void, options.without, h.added(.function, F, if (at) |a| @intFromPtr(a) else 0, detour, into, options)));
    }

    pub fn addSlot(h: *Hooks, F: *const Skry.FnShape, slot: ?*?*const AnyFn, detour: Game.Detour, into: *Detour, options: W.HookOptions) W.HookError {
        return .from(h.said(void, options.without, h.added(.slot, F, if (slot) |s| @intFromPtr(s) else 0, detour, into, options)));
    }

    pub fn mid(h: *Hooks, at: ?*u8, callback: Game.MidCallback, options: W.MidHookOptions) skry.Result(W.HookError, W.Hook) {
        return .from(h.said(W.Hook, options.without, h.reached(if (at) |a| @intFromPtr(a) else 0, callback, options)));
    }

    /// `made`, once the log says what's `without` it if it failed.
    fn said(h: *Hooks, comptime T: type, without: skry.String, made: Error!T) Error!T {
        const g = h.game();
        if (without.slice().len > 0) _ = made catch |err| g.log.print(.err, g.owner.id, "can't hook the game, so {s}: {s}", .{ without.slice(), rt.explanation(g.runtime, err) });
        return made;
    }

    fn game(h: *Hooks) *Game {
        return @ptrCast(@alignCast(h));
    }

    /// Hooks `at` with `detour`, which it drops if it fails. Fills `into` before it's on.
    fn added(h: *Hooks, kind: enum { function, slot }, F: *const Skry.FnShape, at: usize, detour: Game.Detour, into: *Detour, o: W.HookOptions) Error!void {
        const g = h.game();
        const r = g.runtime;
        const table = detour.table orelse return rt.explain(r, error.InvalidAddress, "no detour given", .{});
        if (at == 0) {
            detour.drop();
            return rt.explain(r, error.NotFound, "the function to hook wasn't found", .{});
        }
        var why: Game.Names.Problem = .init(g.a);
        defer why.deinit();
        const address = if (kind == .slot) at else g.names.managed.behind(at, &why) orelse {
            detour.drop();
            return rt.explain(r, error.InvalidAddress, "{s}", .{why.message()});
        };
        const context = contextOf(g.a, @intFromPtr(detour.self), F) catch |err| {
            detour.drop();
            return switch (err) {
                error.Unsupported => rt.explain(r, error.Unhookable, "can't call a detour of a {t} function{s}", .{ F.convention, if (F.variadic) " that takes any number of arguments" else "" }),
                error.OutOfMemory => h.explained(err, address),
            };
        };
        const c = g.newChange() catch |err| {
            detour.drop();
            return h.explained(err, address);
        };
        c.* = .{ .game = g, .what = undefined, .detour = detour };
        var before: usize = 0;
        const options: hook.Hook.Options = .{ .direct = h.direct(o.direct, address), .original = &before, .context = context, .enabled = false, .by = g.by() };
        const calls = @intFromPtr(table.call);
        const made = (if (kind == .slot) hook.Hook.createSlot(address, calls, options) else hook.Hook.createFn(address, calls, options)) catch |err| {
            g.a.destroy(c);
            detour.drop();
            return h.explained(err, address);
        };
        into.* = .{ .hook = try h.tracked(c, made, address), .original = @ptrFromInt(before) };
        made.setEnabled(o.enabled);
    }

    /// How `F`'s calls get to a detour taking `value` first.
    fn contextOf(a: std.mem.Allocator, value: usize, F: *const Skry.FnShape) error{ OutOfMemory, Unsupported }!hook.Hook.Context {
        const params = try a.alloc(hook.Hook.Value, F.params.len);
        defer a.free(params);
        for (F.params.slice(), params) |p, *v| v.* = valueOf(p);
        return .init(value, .{
            .convention = switch (F.convention) {
                .c => .c,
                .stdcall => .stdcall,
                .thiscall => .thiscall,
                .fastcall => .fastcall,
                .vectorcall => .vectorcall,
                _ => return error.Unsupported,
            },
            .params = params,
            .result = valueOf(F.result),
            .variadic = F.variadic,
        });
    }

    fn valueOf(v: Skry.ValueShape) hook.Hook.Value {
        return .{ .kind = switch (v.kind) {
            .none => .none,
            .int => .int,
            .float => .float,
            .aggregate, _ => .aggregate,
        }, .size = v.size };
    }

    fn reached(h: *Hooks, address: usize, callback: Game.MidCallback, o: W.MidHookOptions) Error!W.Hook {
        const g = h.game();
        if (callback.table == null) return rt.explain(g.runtime, error.InvalidAddress, "no callback given", .{});
        if (address == 0) {
            callback.drop();
            return rt.explain(g.runtime, error.NotFound, "the code to hook wasn't found", .{});
        }
        const c = g.newChange() catch |err| {
            callback.drop();
            return h.explained(err, address);
        };
        c.* = .{ .game = g, .what = undefined, .callback = callback };
        const made = hook.Hook.createMid(address, .{ .ctx = c, .call = call }, o.replace, .{ .direct = h.direct(o.direct, address), .enabled = o.enabled, .by = g.by() }) catch |err| {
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
        return asked or !h.game().tasks.usesFibers() or h.game().names.managed.isManaged(address);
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

const tests = struct {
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
    var hooked: W.Detour(Target) = undefined;
    var fibers: *@import("host_fibers").Fibers = undefined;
    var as_task = false;

    fn twice(a: u32, b: u32) u32 {
        as_task = fibers.inTask();
        return 2 * hooked.original(a, b);
    }

    /// A detour with data, which it gets first.
    const Counter = struct {
        calls: u32 = 0,
        dropped: bool = false,

        fn call(c: *Counter, a: u32, b: u32) u32 {
            c.calls += 1;
            return hooked.original(a, b) + 100;
        }

        fn drop(c: *Counter) void {
            c.dropped = true;
        }
    };

    test "a detour runs as a task, calls on, and goes with its hook" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        fibers = &h.fibers;
        try h.check(h.game.hooks().add(Target, &sum, .from(twice), &hooked, .{}));
        try testing.expectEqual(14, called(3, 4));
        try testing.expect(as_task);
        hooked.hook.setEnabled(false);
        try testing.expectEqual(7, called(3, 4));
        hooked.hook.setEnabled(true);
        hooked.hook.drop();
        try testing.expectEqual(7, called(3, 4));

        try h.check(h.game.hooks().add(Target, &sum, .from(twice), &hooked, .{ .direct = true }));
        try testing.expectEqual(14, called(3, 4));
        try testing.expect(!as_task);
        hooked.hook.drop();

        var slot: ?*const Target = &sum;
        try h.check(h.game.hooks().addSlot(Target, &slot, .from(twice), &hooked, .{}));
        try testing.expectEqual(14, @as(*const volatile ?*const Target, &slot).*.?(3, 4));
        try testing.expectEqual(7, called(3, 4));
        hooked.hook.drop();
        try testing.expectEqual(&sum, slot.?);
    }

    test "a detour gets its data first, starts off if asked, and is dropped with its hook or when there's none" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        var counter: Counter = .{};
        try h.check(h.game.hooks().add(Target, &sum, .owned(&counter, Counter.call, Counter.drop), &hooked, .{ .enabled = false }));
        try testing.expectEqual(7, called(3, 4));
        hooked.hook.setEnabled(true);
        try testing.expectEqual(107, called(3, 4));
        try testing.expect(counter.calls == 1 and !counter.dropped);
        hooked.hook.drop();
        try testing.expect(counter.dropped);

        var missing: Counter = .{};
        try testing.expectError(error.NotFound, h.game.hooks().add(Target, null, .owned(&missing, Counter.call, Counter.drop), &hooked, .{}));
        try testing.expect(missing.dropped);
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
        const made = try h.get(h.game.hooks().mid(@ptrCast(@constCast(&product)), .owned(&adder, Adder.call, Adder.drop), .{}));
        const f: *const volatile *const Target = &struct {
            var at: *const Target = &product;
        }.at;
        try testing.expectEqual(40, f.*(3, 4));
        try testing.expectEqual(1, adder.reached);
        try testing.expect(!adder.dropped);
        made.drop();
        try testing.expect(adder.dropped);
        try testing.expectEqual(12, f.*(3, 4));

        var later: Adder = .{};
        const off = try h.get(h.game.hooks().mid(@ptrCast(@constCast(&product)), .owned(&later, Adder.call, Adder.drop), .{ .enabled = false }));
        defer off.drop();
        try testing.expectEqual(12, f.*(3, 4));
        try testing.expectEqual(0, later.reached);
        off.setEnabled(true);
        try testing.expectEqual(40, f.*(3, 4));

        try testing.expectError(error.NotFound, h.game.hooks().mid(null, .init(&later, Adder.call), .{ .without = .from("nothing's added") }));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const said = (try h.log.since(arena.allocator(), 0)).entries.slice();
        try testing.expectEqualStrings("can't hook the game, so nothing's added: the code to hook wasn't found", said[said.len - 1].message.slice());

        var other: Adder = .{};
        try testing.expectError(error.InvalidAddress, h.game.hooks().mid(@ptrFromInt(0x10), .owned(&other, Adder.call, Adder.drop), .{}));
        try testing.expectEqualStrings("nothing to hook at 0x10", rt.explanation(h.runtime, error.InvalidAddress));
        try testing.expect(other.dropped);
        var missing: Adder = .{};
        try testing.expectError(error.NotFound, h.game.hooks().mid(null, .owned(&missing, Adder.call, Adder.drop), .{}));
        try testing.expect(missing.dropped);
    }

    test "closing takes hooks out, newest first, and dropping one after does nothing" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        fibers = &h.fibers;
        const hooks = h.game.hooks();
        try h.check(hooks.add(Target, &sum, .from(twice), &hooked, .{}));
        const first = hooked;
        var other: W.Detour(Target) = undefined;
        try h.check(hooks.add(Target, &product, .from(sum), &other, .{}));
        h.game.close();
        try testing.expectEqual(7, called(3, 4));
        first.hook.setEnabled(true);
        first.hook.drop();
        try testing.expectError(error.Failed, hooks.add(Target, &sum, .from(twice), &other, .{}));
        try testing.expectEqual(7, called(3, 4));
        try testing.expect(!h.game.stuck);
    }

    /// A detour that waits forever, until it's cancelled.
    const Waiter = struct {
        var tasks: W.Tasks = undefined;
        var in: os.atomic.Value(bool) = .init(false);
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
        var waits: W.Detour(Target) = undefined;
        try h.check(h.game.hooks().add(Target, &sum, .from(Waiter.detour), &waits, .{}));
        var none: u32 = 0;
        const thread = try os.thread.spawn("test", &none, Waiter.run);
        while (!Waiter.in.load(.acquire)) os.thread.sleepMs(1);
        h.tasks.cancel();
        h.game.close();
        thread.join();
        try testing.expect(Waiter.told);
        try testing.expect(!h.game.stuck);
    }
};

test {
    _ = tests;
}
