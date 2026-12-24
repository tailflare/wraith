//! Turns host promises into JS ones, each settled by its own task. After whoever's code is waiting has stopped, nothing continues.

const std = @import("std");
const atomic = @import("lib_atomic");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Call = values.Call;
const Fail = script.Fail;

/// A Promise for the result of the promise at `promise`, which the script now owns.
pub fn awaited(cx: *Call, name: []const u8, inner: ?script.TypeId, promise: *const anyopaque) Fail!Value {
    const e = Engine.of(cx.core);
    const ctx = cx.on;
    const host = @as(*const script.AnyPromise, @ptrCast(@alignCast(promise))).*;
    var settle: [2]Value = undefined;
    const given = c.JS_NewPromiseCapability(ctx, &settle);
    if (c.JS_IsException(given)) {
        qjs.forget(ctx);
        if (host.table != null) _ = host.cancel();
        return error.OutOfMemory;
    }
    if (host.table == null) {
        settleWith(cx, settle, cx.fail("{s}: out of memory", .{name}));
        return given;
    }
    const w = cx.core.gpa.create(Waiter) catch {
        for (settle) |v| c.JS_FreeValue(ctx, v);
        c.JS_FreeValue(ctx, given);
        _ = host.cancel();
        return error.OutOfMemory;
    };
    w.* = .{ .e = e, .life = cx.life, .name = name, .inner = inner, .promise = host, .settle = settle, .moves = cx.moves() };
    _ = e.waiting.fetchAdd(1, .acq_rel);
    if (host.settled()) {
        w.finish(cx);
        w.gone();
        return given;
    }
    e.waiters.append(&w.node);
    w.listed = true;
    w.room = cx.takeRoom();
    host.then(.owned(w, Waiter.run, Waiter.gone), cx.continuesOn(cx.core.tasks));
    return given;
}

/// Gives up on all of them, and waits for ones being settled.
pub fn giveUp(e: *Engine) void {
    while (true) {
        e.lock.lock();
        const node = e.waiters.popFirst() orelse {
            e.lock.unlock();
            break;
        };
        const w: *Waiter = @alignCast(@fieldParentPtr("node", node));
        w.listed = false;
        for (w.settle) |v| c.JS_FreeValue(e.ctx, v);
        const promise = w.promise;
        e.lock.unlock();
        _ = promise.cancel();
    }
    while (true) {
        const n = e.waiting.load(.acquire);
        if (n == 0) return;
        _ = e.core.tasks.futexWait(&e.waiting.raw, n, 100_000, false);
    }
}

/// Resolves a Promise with its result, or rejects it with the reason, and frees `settle`.
fn settleWith(cx: *Call, settle: [2]Value, outcome: Fail!?Value) void {
    const ctx = cx.on;
    var which: usize = 0;
    const v = if (outcome) |given| values.Lang.ret(ctx, given) else |err| blk: {
        which = 1;
        break :blk if (err == error.Raise) values.failure(cx) else qjs.newError(ctx, "out of memory");
    };
    c.JS_FreeValue(ctx, qjs.got(ctx, c.JS_Call(ctx, settle[which], qjs.undefined_value, 1, @constCast(&v))));
    c.JS_FreeValue(ctx, v);
    for (settle) |f| c.JS_FreeValue(ctx, f);
}

const Waiter = struct {
    e: *Engine,

    /// Whose code waits.
    life: *script.Life,

    name: []const u8,

    /// Null for a `Done`.
    inner: ?script.TypeId,

    promise: script.AnyPromise,

    /// Resolves its Promise, and rejects it.
    settle: [2]Value,

    node: std.DoublyLinkedList.Node = .{},

    /// False once it's settled or given up on.
    listed: bool = false,

    /// It carries on where the host's was settled.
    moves: bool,

    /// Its arguments, if they're used until it settles.
    room: ?*script.Room = null,

    /// Held by native code, and by its task that will continue.
    refs: atomic.Value(u32) = .init(1),

    /// That hasn't yet.
    is_moving: bool = false,

    fn run(w: *Waiter) void {
        if (w.moves or w.life == &w.e.core.life) return w.settled();
        const e = w.e;
        {
            e.enter();
            defer e.leave();
            if (!w.listed) return;
            if (w.life.is_over) return w.abandon();
            w.is_moving = true;
        }
        _ = w.refs.fetchAdd(1, .monotonic);
        _ = w.life.tasks.spawn(.owned(w, settled, gone));
    }

    fn settled(w: *Waiter) void {
        const e = w.e;
        e.enter();
        defer e.leave();
        w.is_moving = false;
        if (!w.listed) return;
        if (w.life.is_over) return w.abandon();
        e.waiters.remove(&w.node);
        w.listed = false;
        var cx = e.core.begin(e.ctx) catch return w.letGo();
        defer e.core.end(&cx);
        w.finish(&cx);
    }

    /// Call with the lock held. Its Promise never settles, so nothing continues.
    fn abandon(w: *Waiter) void {
        w.e.waiters.remove(&w.node);
        w.listed = false;
        w.letGo();
    }

    fn letGo(w: *Waiter) void {
        for (w.settle) |v| c.JS_FreeValue(w.e.ctx, v);
        w.promise.drop();
    }

    /// Call with the lock held. Its Promise is settled and the host's released.
    fn finish(w: *Waiter, cx: *Call) void {
        cx.life = w.life;
        defer w.promise.drop();
        settleWith(cx, w.settle, values.S.taken(cx, w.name, w.inner, &w.promise));
    }

    /// Native code is done with it. Must be the last use of the script here, as it may already be closing.
    fn gone(w: *Waiter) void {
        const e = w.e;
        if (w.refs.fetchSub(1, .acq_rel) > 1) return;
        if (w.is_moving) {
            // Its task couldn't start
            e.enter();
            defer e.leave();
            if (w.listed) w.abandon();
        }
        if (w.room) |room| e.core.rooms.give(room);
        e.core.gpa.destroy(w);
        _ = e.waiting.fetchSub(1, .release);
    }
};
