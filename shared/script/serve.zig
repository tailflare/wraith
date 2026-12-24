//! Native calls into a script: functions as function values, and objects as traits. Thrown text like `Name: explanation` becomes an error.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const rt = @import("skry_rt_zig");
const script = @import("root.zig");

const Unit = lang.Unit;
const Value = dyn.Value;
const Fail = script.Fail;

/// The outcome of a script's call: its result, or what it threw.
pub fn Invoked(comptime Result: type) type {
    return union(enum) { ok: Result, thrown: Thrown };
}

/// What a script threw: its text with no position before it, and all of it with its stack.
pub const Thrown = struct {
    message: []const u8,
    full: []const u8,

    /// An error it threw by name, with what it says.
    err: ?struct { name: []const u8, said: []const u8 } = null,

    fn isCancelled(t: Thrown) bool {
        return std.mem.eql(u8, (t.err orelse return false).name, script.cancelled);
    }
};

/// Memory for what results point to. Valid for a few more calls.
pub const Answers = @import("lib_memory").Turns(8);

/// Serving `L`'s stand-ins, `S` being `Script(L)`.
pub fn Serve(comptime L: type, comptime S: type) type {
    return struct {
        /// Stand-ins of one type, and the table they share.
        pub const Kind = struct {
            core: *S.Core,
            type: script.Object.Type,
            name: []const u8,
            wrapper: *dyn.Wrapper,

            /// A trait's functions, by slot.
            methods: []const ?script.Method = &.{},

            /// The slot of an owned trait's `drop`.
            drop: ?u32 = null,
        };

        /// A trait's stand-in is the same one each time, by its value.
        pub const Identity = struct { value: usize, trait: Unit.DeclId, of: ?Unit.DeclId, life: *script.Life };

        /// One stand-in, its address the data pointer native code holds.
        pub const Callback = struct {
            /// The function or object it stands for.
            held: L.Held,

            kind: *Kind,

            /// What its `Skry.AnyValue`s are.
            of: ?Unit.DeclId,

            /// Whose it is.
            life: *script.Life,

            identity: ?Identity = null,

            /// How many times it was handed out and not released, under the script's lock.
            holders: usize = 1,

            /// Releases since then, under `dead_lock`.
            holders_gone: usize = 0,

            answers: Answers,
            prev: ?*Callback = null,
            next: ?*Callback = null,
            next_dead: ?*Callback = null,

            pub fn free(cb: *Callback, gpa: std.mem.Allocator) void {
                cb.answers.deinit();
                gpa.destroy(cb);
            }
        };

        /// An async function's promise, which what the script gives settles.
        pub const Pending = struct {
            core: *S.Core,
            life: *script.Life,
            name: []const u8,

            /// Null for a `Done`.
            type: ?Unit.TypeId,

            resolver: rt.Resolver,

            pub fn fail(p: Pending) void {
                p.resolver.fail(.internal);
            }
        };

        /// Every stand-in's calls, from any thread.
        pub fn handle(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            const kind: *Kind = @ptrCast(@alignCast(data));
            const core = kind.core;
            const cb: *Callback = @ptrFromInt(@as(*const usize, @ptrCast(@alignCast(args[0]))).*);
            if (kind.type == .function and slot == 0) return core.bury(cb);
            const dropped = kind.drop == slot;
            defer if (dropped) core.bury(cb);
            const name, const sig, const default = switch (kind.type) {
                .function => |t| .{ "a function", core.unit.resolved(t).function, null },
                .trait => blk: {
                    const m = kind.methods[slot] orelse return;
                    break :blk .{ m.method.name, m.method.signature, m.method.default };
                },
            };
            const x = core.valueAt(sig.ret, result);
            @memset(x.ptr[0..core.sizeOf(sig.ret)], 0);
            L.enter(core);
            defer L.leave(core);
            if (L.closed(core) or cb.life.is_over) return;
            const on = L.serveOn(core);
            var taken = false;
            defer if (!taken) L.serveOff(core, on);
            var cx = core.begin(on) catch return;
            defer core.end(&cx);
            cx.life = cb.life;
            cx.of = cb.of;
            const out = outOf(&cx, sig, args[1..]);
            serve(&cx, cb, .{ .name = name, .sig = sig, .args = args[1..], .out = out, .default = if (dropped) .{ .items = &.{} } else default }, x, &taken) catch |err| {
                @memset(x.ptr[0..core.sizeOf(sig.ret)], 0);
                if (out) |o| @memset(o.x.ptr[0..core.sizeOf(o.x.type)], 0);
                logFailure(&cx, err);
            };
        }

        const Calling = struct {
            name: []const u8,
            sig: Unit.Signature,
            args: []const *anyopaque,
            out: ?Out,

            /// What it gives if the script leaves it out, like `drop`. Null if it's needed.
            default: ?Unit.Value,
        };

        /// Where to write a generic's `T`.
        pub const Out = struct { x: Value, how: Unit.Result };

        /// What `sig` gives through its last parameter, zeroed.
        fn outOf(cx: *S.Call, sig: Unit.Signature, args: []const *anyopaque) ?Out {
            const how = sig.result orelse return null;
            const x = cx.lent(sig.params[sig.params.len - 1].type, args[args.len - 1]).?;
            @memset(x.ptr[0..cx.core.sizeOf(x.type)], 0);
            return .{ .x = x, .how = how };
        }

        /// `taken` once an async function's run has taken its arguments.
        fn serve(cx: *S.Call, cb: *Callback, c: Calling, result: Value, taken: *bool) Fail!void {
            const core = cx.core;
            const method: ?[]const u8 = if (cb.kind.type == .trait) c.name else null;
            if (script.promised(core.unit, c.sig.ret)) |inner| {
                const pending = try promise(cx, c.name, inner, result);
                const callee, const args = (prepare(cx, cb, method, c) catch |err| {
                    core.log(.err, if (err == error.Raise) cx.message else "out of memory");
                    return pending.fail();
                }) orelse {
                    core.log(.err, try std.fmt.allocPrint(cx.room.arena.allocator(), "its {s} has no {s}", .{ cb.kind.name, c.name }));
                    return pending.fail();
                };
                taken.* = true;
                return L.serveAsync(cx, callee, args, pending);
            }
            const callee, const args = try prepare(cx, cb, method, c) orelse {
                const v = c.default orelse return cx.fail("its {s} has no {s}", .{ cb.kind.name, c.name });
                return dyn.fill.result(cx.scratch, result, v) catch |err| cx.refuse(result, err);
            };
            const outcome = try L.invoke(cx, callee, args);
            cx.scratch = cb.answers.next();
            try answer(cx, c.name, outcome, result, c.out);
            cx.handOver();
        }

        /// Pushes the function and its arguments as script values, which the script owns from here.
        fn prepare(cx: *S.Call, cb: *Callback, method: ?[]const u8, c: Calling) Fail!?struct { L.Callee, []const L.Value } {
            const callee = try L.callee(cx, cb.held, method) orelse return null;
            errdefer L.dropCallee(cx.on, callee);
            const params = c.sig.params[0 .. c.sig.params.len - @intFromBool(c.out != null)];
            const args = try cx.scratch.alloc(L.Value, params.len);
            var made: usize = 0;
            errdefer for (args[0..made]) |v| L.discard(cx.on, v);
            cx.owned = true;
            defer cx.owned = false;
            for (params, c.args[0..params.len], args) |p, at, *arg| {
                // The caller still owns lent values
                cx.owned = !p.lent;
                arg.* = if (!p.lent) try S.push(cx, cx.core.valueAt(p.type, at)) else if (cx.lent(p.type, at)) |x| try S.push(cx, x) else L.nil(cx.on);
                made += 1;
            }
            return .{ callee, args };
        }

        /// An async function's promise, given back at once.
        fn promise(cx: *S.Call, name: []const u8, inner: ?Unit.TypeId, result: Value) Fail!Pending {
            const core = cx.core;
            var resolver: rt.Resolver = .none;
            const pair: [2]usize = if (inner) |t| blk: {
                const p = core.runtime.promise(@max(core.sizeOf(t), 1), &resolver);
                break :blk .{ @intFromPtr(p.self), @intFromPtr(p.table) };
            } else blk: {
                const p = core.runtime.done(&resolver);
                break :blk .{ @intFromPtr(p.self), @intFromPtr(p.table) };
            };
            if (pair[1] == 0) return error.OutOfMemory;
            // It's settled under the lock, which what taken could want
            resolver.carry_on(core.tasks.queue());
            result.setPair(.{ .self = pair[0], .table = pair[1] }) catch unreachable;
            return .{ .core = core, .life = cx.life, .name = name, .type = inner, .resolver = resolver };
        }

        /// Writes the script's result to `x`, or to `out` if given, or returns the error it threw.
        pub fn answer(cx: *S.Call, name: []const u8, outcome: Invoked(L.Result), x: Value, out: ?Out) Fail!void {
            const core = cx.core;
            const can_fail = x.kind() == .error_union;
            const gave = switch (outcome) {
                .ok => |r| r,
                .thrown => |t| {
                    if (!can_fail) return threw(cx, name, t);
                    const set = core.unit.resolved(x.type).error_union.set;
                    const e = if (t.err) |named| try script.errorNamed(cx.scratch, core.unit, set, named.name, named.said) else script.errorOf(core.unit, set, t.message);
                    if (e.said.len > 0) core.runtime.explain(e.name, e.said);
                    const f = x.failure() catch |err| return cx.refuse(x, err);
                    return f.setMember(e.name) catch |err| cx.refuse(x, err);
                },
            };
            defer L.dropResult(cx.on, gave);
            const to = if (can_fail) x.payload() catch |err| return cx.refuse(x, err) else x;
            if (to.kind() == .void and out == null) return;
            const v = L.returned(cx.on, gave);
            defer L.drop(cx.on, v);
            if (out) |o| if (o.how == .optional) {
                const is_there = !L.isNil(cx.on, v);
                to.setBool(is_there) catch |err| return cx.refuse(to, err);
                if (!is_there) return;
            };
            S.fetch(cx, v, if (out) |o| o.x else to) catch |err| return if (err == error.Raise) cx.fail("{s} returned the wrong type: {s}", .{ name, cx.message }) else err;
        }

        fn threw(cx: *S.Call, name: []const u8, t: Thrown) Fail {
            cx.was_cancelled = t.isCancelled();
            return cx.fail("{s}: {s}", .{ name, t.full });
        }

        /// Being stopped or cancelled is nothing wrong.
        fn logFailure(cx: *S.Call, err: Fail) void {
            if (L.closed(cx.core) or cx.life.is_over or cx.was_cancelled) return;
            cx.core.log(.err, if (err == error.Raise) cx.message else "out of memory");
        }

        /// Under the lock: the promise settled with what the script gave, or threw.
        pub fn settle(cx: *S.Call, p: Pending, outcome: Invoked(L.Result)) void {
            cx.life = p.life;
            settleWith(cx, p, outcome) catch |err| {
                logFailure(cx, err);
                p.resolver.fail(if (cx.was_cancelled) .cancelled else .internal);
            };
        }

        fn settleWith(cx: *S.Call, p: Pending, outcome: Invoked(L.Result)) Fail!void {
            const t = p.type orelse {
                if (outcome == .thrown) return threw(cx, p.name, outcome.thrown);
                L.dropResult(cx.on, outcome.ok);
                const none: u8 = 0;
                return p.resolver.resolve(&none);
            };
            const into = try script.zeroed(cx.scratch, cx.core.sizeOf(t));
            // Keeps everything it points to with it
            cx.scratch = rt.holding(&p.resolver);
            try answer(cx, p.name, outcome, cx.core.valueAt(t, into), null);
            cx.handOver();
            p.resolver.resolve(into);
        }
    };
}
