//! Hooks in JS: `wraith.hooks().hook(Game.spawn, (n) => ...)` and `hookAt(address, Game.spawn, handler, options)`.
//! A hook has `original(...)`, `enable()`, `disable()` and `remove()`. Handler parameter names come from its source.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");

const c = qjs.c;
const Value = qjs.Value;
const Call = values.Call;
const Fail = script.Fail;
const H = values.S.Hooks;

const Method = enum { original, enable, disable, remove };

/// `wraith.hooks()`'s own for scripts, on its prototype.
pub fn addExtras(ctx: qjs.Context, proto: Value) void {
    for (std.enums.values(H.Extra)) |e| qjs.set(ctx, proto, @tagName(e), c.JS_NewCClosure(ctx, addHook, @tagName(e), null, 3, @backingInt(e), null));
}

pub fn hookObject(ctx: qjs.Context, hk: *H.Hooked) Value {
    const o = c.JS_NewObject(ctx);
    for (std.enums.values(Method)) |m| qjs.set(ctx, o, @tagName(m), c.JS_NewCClosure(ctx, method, @tagName(m), null, 0, @backingInt(m), hk));
    return o;
}

pub fn paramNames(cx: *Call, f: Value) Fail![]const []const u8 {
    const s = qjs.toString(cx.on, f) orelse return &.{};
    defer s.free();
    return script.params.names(cx.scratch, s.slice());
}

/// `hooks.hook(target, handler, options)` or `hooks.hookAt(address, target, handler, options)`.
fn addHook(ctx: ?*c.JSContext, this: Value, argc: c_int, argv: [*c]Value, magic: c_int, _: ?*anyopaque) callconv(.c) Value {
    return values.guarded(ctx, struct {
        fn run(cx: *Call, on: Value, args: []const Value, extra: H.Extra) Fail!Value {
            const arg = qjs.arg;
            const self = values.Lang.objectAt(cx.on, on);
            return hookObject(cx.on, try switch (extra) {
                .hook => H.add(cx, self, arg(args, 0), null, arg(args, 1), arg(args, 2)),
                .hookAt => H.add(cx, self, arg(args, 1), arg(args, 0), arg(args, 2), arg(args, 3)),
            });
        }
    }.run, .{ this, qjs.args(argc, argv), @as(H.Extra, @fromBackingInt(@intCast(magic))) });
}

fn method(ctx: ?*c.JSContext, _: Value, argc: c_int, argv: [*c]Value, magic: c_int, user: ?*anyopaque) callconv(.c) Value {
    const hk: *H.Hooked = @ptrCast(@alignCast(user.?));
    return values.guarded(ctx, struct {
        fn run(cx: *Call, h: *H.Hooked, m: Method, args: []const Value) Fail!Value {
            switch (m) {
                .original => return H.callOriginal(cx, h, args),
                .enable => H.enable(h, true),
                .disable => H.enable(h, false),
                .remove => H.remove(cx, h),
            }
            return qjs.undefined_value;
        }
    }.run, .{ hk, @as(Method, @fromBackingInt(@intCast(magic))), qjs.args(argc, argv) });
}
