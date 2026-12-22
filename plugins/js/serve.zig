//! Native calls into JS. An async function can return a Promise, which settles the caller's.

const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Context = qjs.Context;
const Core = values.Core;
const Call = values.Call;
const Fail = script.Fail;
const Serve = values.S.Serve;

pub const Callee = struct { function: Value, this: Value };

pub fn closed(core: *Core) bool {
    return Engine.of(core).stopping.load(.acquire);
}

pub fn serveOn(core: *Core) Context {
    return Engine.of(core).ctx;
}

pub fn serveOff(_: *Core, _: Context) void {}

/// The function `held`, or its `method` with it as `this`. Null if it has none.
pub fn callee(cx: *Call, held: Value, method: ?[]const u8) Fail!?Callee {
    const ctx = cx.on;
    const name = method orelse return .{ .function = c.JS_DupValue(ctx, held), .this = qjs.undefined_value };
    const function = qjs.get(ctx, held, (try cx.scratch.dupeSentinel(u8, name, 0)).ptr);
    if (!c.JS_IsFunction(ctx, function)) {
        c.JS_FreeValue(ctx, function);
        return null;
    }
    return .{ .function = function, .this = c.JS_DupValue(ctx, held) };
}

pub fn dropCallee(ctx: Context, f: Callee) void {
    c.JS_FreeValue(ctx, f.function);
    c.JS_FreeValue(ctx, f.this);
}

/// Its result, or what it threw. Frees `f` and `args`.
pub fn invoke(cx: *Call, f: Callee, args: []const Value) Fail!script.Invoked(Value) {
    const ctx = cx.on;
    defer dropCallee(ctx, f);
    defer for (args) |v| c.JS_FreeValue(ctx, v);
    const given = c.JS_Call(ctx, f.function, f.this, @intCast(args.len), @constCast(args.ptr));
    if (!c.JS_IsException(given)) return .{ .ok = given };
    const exc = c.JS_GetException(ctx);
    defer c.JS_FreeValue(ctx, exc);
    return .{ .thrown = thrown(cx, exc) };
}

fn thrown(cx: *Call, exc: Value) script.Thrown {
    return .{
        .message = qjs.thrownText(cx.on, exc, cx.scratch, false),
        .full = qjs.thrownText(cx.on, exc, cx.scratch, true),
        .err = if (qjs.named(cx.on, exc, cx.scratch)) |n| .{ .name = n.name, .said = n.said } else null,
    };
}

pub fn returned(ctx: Context, given: Value) Value {
    return c.JS_DupValue(ctx, given);
}

pub fn dropResult(ctx: Context, given: Value) void {
    c.JS_FreeValue(ctx, given);
}

/// Runs it now. Its result, or its Promise's, settles `pending`.
pub fn serveAsync(cx: *Call, f: Callee, args: []const Value, pending: Serve.Pending) void {
    const ctx = cx.on;
    const outcome = invoke(cx, f, args) catch return pending.fail();
    if (outcome == .thrown or !c.JS_IsPromise(outcome.ok)) return Serve.settle(cx, pending, outcome);
    const promise = outcome.ok;
    defer c.JS_FreeValue(ctx, promise);
    const r = cx.core.gpa.create(Reactions) catch return pending.fail();
    r.* = .{ .core = cx.core, .pending = pending };
    var both = [2]Value{
        c.JS_NewCClosure(ctx, Reactions.run, "resolved", Reactions.release, 1, 0, r),
        c.JS_NewCClosure(ctx, Reactions.run, "rejected", Reactions.release, 1, 1, r),
    };
    defer for (both) |v| c.JS_FreeValue(ctx, v);
    const then = qjs.get(ctx, promise, "then");
    defer c.JS_FreeValue(ctx, then);
    c.JS_FreeValue(ctx, qjs.got(ctx, c.JS_Call(ctx, then, promise, both.len, &both)));
}

/// What a Promise an async function gave does as it settles.
const Reactions = struct {
    core: *Core,

    /// Null once it's settled.
    pending: ?Serve.Pending,

    /// One for each reaction. With both gone and nothing settled, nothing will be.
    refs: u32 = 2,

    fn run(ctx: ?*c.JSContext, _: Value, argc: c_int, argv: [*c]Value, failed: c_int, user: ?*anyopaque) callconv(.c) Value {
        const r: *Reactions = @ptrCast(@alignCast(user.?));
        const pending = r.pending orelse return qjs.undefined_value;
        r.pending = null;
        const v = qjs.arg(qjs.args(argc, argv), 0);
        var cx = r.core.begin(ctx.?) catch {
            pending.fail();
            return qjs.undefined_value;
        };
        defer r.core.end(&cx);
        Serve.settle(&cx, pending, if (failed != 0) .{ .thrown = thrown(&cx, v) } else .{ .ok = c.JS_DupValue(ctx, v) });
        return qjs.undefined_value;
    }

    fn release(user: ?*anyopaque) callconv(.c) void {
        const r: *Reactions = @ptrCast(@alignCast(user.?));
        r.refs -= 1;
        if (r.refs > 0) return;
        if (r.pending) |p| p.resolver.fail(.gone);
        r.core.gpa.destroy(r);
    }
};
