//! Coroutines whose async calls yield instead of parking their task, resumed as tasks once what they wait for settles.
//! `wraith:async(f)` runs `f` as one and gives a `Promise`, and a Lua implementation of an async function runs as one.
//! Elsewhere, like in a call that has to answer at once or in the script's own coroutines, async calls park the task.
//! `[Parks]` calls do the same, and one that moves its caller resumes the coroutine where it ends up.

const std = @import("std");
const atomic = @import("lib_atomic");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const Call = values.Call;
const Fail = script.Fail;
const State = *c.lua_State;
const Pending = values.S.Serve.Pending;

/// What `awaited` gives back to say its call yields.
pub const yielding: c_int = -1;

const promise_meta = "Wraith.Promise";

/// A coroutine of the script's, while it hasn't finished.
pub const Run = struct {
    e: *Engine,
    T: State,
    life: *script.Life,
    ends: Ends,

    /// The Skry promise it yielded for.
    awaiting: ?Awaiting = null,

    /// It yielded in a `Promise`'s `await`.
    on_promise: bool = false,

    /// Its task ran, so it isn't left waiting.
    resumed: bool = false,

    pub const Ends = union(enum) {
        /// A registry ref to the `Promise` it settles.
        promise: c_int,
        serve: Pending,
    };
};

const Awaiting = struct {
    promise: script.AnyPromise,
    what: []const u8,
    inner: ?script.TypeId,
    life: *script.Life,
    of: ?script.DeclId,

    /// Where it resumes. Null for where the promise settled.
    queue: script.Skry.Queue,

    /// Its arguments, if they're used until it settles.
    room: ?*script.Room,
};

/// What `wraith:async` gives.
const Promise = struct {
    /// 0 pending, 1 done, 2 failed. A futex for tasks parked on it.
    state: atomic.Value(u32) = .init(0),

    /// A registry ref to a table of what it gave, or to what it raised.
    value: c_int = c.LUA_NOREF,

    /// What it raised, with its stack, for when nothing awaits it.
    trace: c_int = c.LUA_NOREF,

    /// Runs that yielded in `await` for it.
    waiters: std.ArrayList(*Run) = .empty,

    /// Something awaited it, so its error was seen.
    seen: bool = false,
};

/// The run `cx` is on, if its call can yield.
pub fn yieldable(cx: *Call) ?*Run {
    const run = Engine.of(cx.core).running.get(cx.on) orelse return null;
    return if (c.lua_isyieldable(cx.on) != 0) run else null;
}

/// From `awaited`: `cx`'s call yields until `promise` settles.
pub fn await(cx: *Call, run: *Run, what: []const u8, inner: ?script.TypeId, promise: *const anyopaque) c_int {
    const p: *const script.AnyPromise = @ptrCast(@alignCast(promise));
    run.awaiting = .{ .promise = p.*, .what = what, .inner = inner, .life = cx.life, .of = cx.of, .queue = cx.continuesOn(run.life.tasks), .room = cx.takeRoom() };
    return yielding;
}

/// From `guarded`, once its call has ended.
pub fn yieldNow(L: State) c_int {
    return c.lua_yieldk(L, 0, 0, awaitedResumed);
}

fn awaitedResumed(state: ?*c.lua_State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    const L = state.?;
    const run = Engine.extra(L).*.running.get(L).?;
    const w = run.awaiting.?;
    run.awaiting = null;
    giveRoom(run.e, w);
    return values.guarded(L, struct {
        fn take(cx: *Call, a: Awaiting) Fail!c_int {
            cx.life = a.life;
            cx.of = a.of;
            defer a.promise.drop();
            return values.Lang.ret(cx.on, try values.S.taken(cx, a.what, a.inner, &a.promise));
        }
    }.take, .{w});
}

fn giveRoom(e: *Engine, w: Awaiting) void {
    if (w.room) |room| e.core.rooms.give(room);
}

/// Starts a run of what's on `T`: a function and its `n` arguments.
pub fn start(e: *Engine, T: State, life: *script.Life, ends: Run.Ends, from: ?State, n: c_int) error{OutOfMemory}!void {
    const run = try e.core.gpa.create(Run);
    errdefer e.core.gpa.destroy(run);
    run.* = .{ .e = e, .T = T, .life = life, .ends = ends };
    try e.running.put(e.core.gpa, T, run);
    drive(run, from, n);
}

/// Resumes `run` with `n` values on its thread, under the lock, until it waits or ends.
fn drive(run: *Run, from: ?State, n: c_int) void {
    const T = run.T;
    var got: c_int = 0;
    const status = c.lua_resume(T, from, n, &got);
    if (status == c.LUA_YIELD) {
        c.lua_settop(T, -got - 1);
        if (run.awaiting) |w| return w.promise.then(.owned(run, ready, gone), w.queue);
        if (run.on_promise) return;
        _ = c.lua_pushstring(T, "coroutine.yield() outside of a coroutine of its own");
        return finish(run, from, c.LUA_ERRRUN, 1);
    }
    finish(run, from, status, got);
}

/// Once the promise it awaits has settled.
fn ready(run: *Run) void {
    run.resumed = true;
    const e = run.e;
    e.enter();
    defer e.leave();
    if (e.stopping.load(.acquire) or run.life.is_over) {
        if (run.awaiting) |w| {
            w.promise.drop();
            giveRoom(e, w);
        }
        run.awaiting = null;
        _ = c.lua_pushstring(run.T, "its script has stopped");
        return finish(run, null, c.LUA_ERRRUN, 1);
    }
    drive(run, null, 0);
}

/// One whose task never ran is freed with the engine.
fn gone(_: *Run) void {}

/// Settles what it ends, frees it, and pools its thread.
fn finish(run: *Run, from: ?State, status: c_int, got: c_int) void {
    const e = run.e;
    const T = run.T;
    switch (run.ends) {
        .serve => |pending| serve(e, T, pending, status, got),
        .promise => |ref| settle(e, T, ref, from, status, got),
    }
    _ = e.running.remove(T);
    e.core.gpa.destroy(run);
    if (status != c.LUA_OK) _ = c.lua_closethread(T, from);
    e.giveThread(T);
}

fn serve(e: *Engine, T: State, pending: Pending, status: c_int, got: c_int) void {
    var cx = e.core.begin(T) catch return pending.fail();
    defer e.core.end(&cx);
    if (status == c.LUA_OK) {
        if (got == 0) c.lua_pushnil(T);
        const at = c.lua_gettop(T) - @max(got, 1) + 1;
        return values.S.Serve.settle(&cx, pending, .{ .ok = at });
    }
    values.S.Serve.settle(&cx, pending, .{ .thrown = failure(e, T, cx.scratch) });
}

/// What the dead thread `T` raised, read with `e.maker`, as the thread can't run code.
fn failure(e: *Engine, T: State, a: std.mem.Allocator) script.Thrown {
    const M = e.maker;
    const base = c.lua_gettop(M);
    defer c.lua_settop(M, base);
    c.lua_xmove(T, M, 1);
    const named = values.namedError(M, -1, a);
    trace(M, T);
    const full = a.dupe(u8, values.textAt(M, -1)) catch "out of memory";
    const message = if (std.mem.indexOf(u8, full, "\nstack traceback:")) |end| full[0..end] else full;
    return .{ .message = script.withoutPosition(message), .full = full, .err = if (named) |n| .{ .name = n.name, .said = n.said } else null };
}

/// Pushes the error on top of `M`, which `T` raised, as text with `T`'s stack.
fn trace(M: State, T: State) void {
    c.lua_pushcclosure(M, values.describe, 0);
    c.lua_pushvalue(M, -2);
    if (c.lua_pcallk(M, 1, 1, 0, 0, null) != c.LUA_OK) {
        c.lua_settop(M, -2);
        _ = c.lua_pushstring(M, "an error that can't be described");
    }
    c.luaL_traceback(M, T, c.lua_tolstring(M, -1, null), 0);
    c.lua_copy(M, -1, -2);
    c.lua_settop(M, -2);
}

fn settle(e: *Engine, T: State, ref: c_int, from: ?State, status: c_int, got: c_int) void {
    const M = e.maker;
    const base = c.lua_gettop(M);
    defer c.lua_settop(M, base);
    _ = c.lua_rawgeti(M, c.LUA_REGISTRYINDEX, ref);
    c.luaL_unref(M, c.LUA_REGISTRYINDEX, ref);
    const p: *Promise = @ptrCast(@alignCast(c.lua_touserdata(M, -1).?));
    c.luaL_checkstack(M, got + 4, null);
    if (status == c.LUA_OK) {
        c.lua_xmove(T, M, got);
        c.lua_createtable(M, got, 1);
        c.lua_rotate(M, -got - 1, 1);
        var i = got;
        while (i > 0) : (i -= 1) c.lua_rawseti(M, -i - 1, i);
        c.lua_pushinteger(M, got);
        c.lua_setfield(M, -2, "n");
        p.value = c.luaL_ref(M, c.LUA_REGISTRYINDEX);
        p.state.store(1, .release);
    } else {
        c.lua_xmove(T, M, 1);
        c.lua_pushvalue(M, -1);
        p.value = c.luaL_ref(M, c.LUA_REGISTRYINDEX);
        trace(M, T);
        p.trace = c.luaL_ref(M, c.LUA_REGISTRYINDEX);
        p.state.store(2, .release);
    }
    e.core.tasks.futexWake(&p.state.raw, std.math.maxInt(u32));
    var waiters = p.waiters;
    p.waiters = .empty;
    defer waiters.deinit(e.core.gpa);
    for (waiters.items) |w| {
        w.on_promise = false;
        drive(w, from, 0);
    }
}

/// `wraith:async(f, ...)`: runs `f(...)` as a coroutine of its own, and gives its `Promise`.
pub fn async(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const o = values.Lang.objectAt(L, 1) orelse return c.luaL_error(L, "call async with ':'");
    c.luaL_checktype(L, 2, c.LUA_TFUNCTION);
    const e = Engine.extra(L).*;
    const n = c.lua_gettop(L) - 2;
    const p: *Promise = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(Promise), 0).?));
    p.* = .{};
    c.luaL_setmetatable(L, promise_meta);
    c.lua_pushvalue(L, -1);
    const ref = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    const T = e.takeThread();
    c.luaL_checkstack(T, n + 1, null);
    for (0..@intCast(n + 1)) |i| c.lua_pushvalue(L, 2 + @as(c_int, @intCast(i)));
    c.lua_xmove(L, T, n + 1);
    start(e, T, o.life, .{ .promise = ref }, L, n) catch {
        c.luaL_unref(L, c.LUA_REGISTRYINDEX, ref);
        e.giveThread(T);
        return c.luaL_error(L, "out of memory");
    };
    return 1;
}

/// `promise:await()`: what its function gave, or its error raised.
fn awaitPromise(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const p: *Promise = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, promise_meta)));
    p.seen = true;
    if (p.state.load(.acquire) != 0) return settled(L, p);
    const e = Engine.extra(L).*;
    if (e.running.get(L)) |run| if (c.lua_isyieldable(L) != 0) {
        p.waiters.append(e.core.gpa, run) catch return c.luaL_error(L, "out of memory");
        run.on_promise = true;
        return c.lua_yieldk(L, 0, 0, promiseResumed);
    };
    // Parked, as what called this needs the answer now
    const tasks = e.core.tasks;
    e.leave();
    while (p.state.load(.acquire) == 0) {
        if (tasks.futexWait(&p.state.raw, 0, -1, true)) continue;
        tasks.recancel();
        e.enter();
        return values.cancel(L);
    }
    e.enter();
    return settled(L, p);
}

fn promiseResumed(state: ?*c.lua_State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
    const L = state.?;
    return settled(L, @ptrCast(@alignCast(c.lua_touserdata(L, 1).?)));
}

fn settled(L: State, p: *Promise) c_int {
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, p.value);
    if (p.state.load(.acquire) == 2) return c.lua_error(L);
    const t = c.lua_gettop(L);
    _ = c.lua_getfield(L, t, "n");
    const n: c_int = @intCast(c.lua_tointegerx(L, -1, null));
    c.lua_settop(L, -2);
    c.luaL_checkstack(L, n, null);
    var i: c_int = 1;
    while (i <= n) : (i += 1) _ = c.lua_rawgeti(L, t, i);
    return n;
}

/// Says what failed when nothing awaited it.
fn collect(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const p: *Promise = @ptrCast(@alignCast(c.lua_touserdata(L, 1).?));
    const e = Engine.extra(L).*;
    if (p.state.load(.acquire) == 2 and !p.seen) {
        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, p.value);
        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, p.trace);
        if (!values.isCancelled(L, -2)) e.core.log(.err, values.textAt(L, -1));
        c.lua_settop(L, -3);
    }
    c.luaL_unref(L, c.LUA_REGISTRYINDEX, p.value);
    c.luaL_unref(L, c.LUA_REGISTRYINDEX, p.trace);
    p.waiters.deinit(e.core.gpa);
    return 0;
}

fn toString(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const p: *Promise = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, promise_meta)));
    _ = c.lua_pushstring(L, switch (p.state.load(.acquire)) {
        0 => "Promise (pending)",
        1 => "Promise (done)",
        else => "Promise (failed)",
    });
    return 1;
}

/// The `Promise` metatable.
pub fn install(L: State) void {
    _ = c.luaL_newmetatable(L, promise_meta);
    c.lua_createtable(L, 0, 1);
    c.lua_pushcclosure(L, awaitPromise, 0);
    c.lua_setfield(L, -2, "await");
    c.lua_setfield(L, -2, "__index");
    c.lua_pushcclosure(L, collect, 0);
    c.lua_setfield(L, -2, "__gc");
    c.lua_pushcclosure(L, toString, 0);
    c.lua_setfield(L, -2, "__tostring");
    c.lua_settop(L, -2);
}

/// Runs still waiting as the engine closes: their promises are dropped and what they serve fails.
pub fn freeAll(e: *Engine) void {
    var it = e.running.valueIterator();
    while (it.next()) |run| {
        if (run.*.awaiting) |w| if (!run.*.resumed) {
            w.promise.drop();
            giveRoom(e, w);
        };
        if (run.*.ends == .serve) run.*.ends.serve.fail();
        e.core.gpa.destroy(run.*);
    }
    e.running.deinit(e.core.gpa);
}
