//! `require(name)`: `./x` runs `x.js` beside the file, a plain id runs that plugin's `lib.js`. Each runs once per script, and its `module.exports` is reused.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Call = values.Call;
const Fail = script.Fail;
const Required = script.Required;

/// A `require` for code in `from`.
pub fn make(ctx: qjs.Context, from: Required) Value {
    var data = [2]Value{ qjs.string(ctx, from.plugin), qjs.string(ctx, from.path) };
    defer for (data) |v| c.JS_FreeValue(ctx, v);
    return c.JS_NewCFunctionData(ctx, require, 1, 0, data.len, &data);
}

fn require(ctx: ?*c.JSContext, _: Value, argc: c_int, argv: [*c]Value, _: c_int, data: [*c]Value) callconv(.c) Value {
    return values.guarded(ctx, load, .{ qjs.arg(qjs.args(argc, argv), 0), data[0..2].* });
}

fn load(cx: *Call, name: Value, data: [2]Value) Fail!Value {
    const ctx = cx.on;
    const core = cx.core;
    const e = Engine.of(core);
    const a = cx.scratch;
    if (!c.JS_IsString(name)) return cx.fail("require takes a name, like \"./util\" or \"example.library\"", .{});
    const from: Required = .{ .plugin = qjs.textOf(ctx, data[0], a), .path = qjs.textOf(ctx, data[1], a) };
    const r = try Required.of(a, from, qjs.textOf(ctx, name, a), ".js");
    const key = try r.key(a);
    const loaded = qjs.get(ctx, e.modules, key);
    if (!c.JS_IsUndefined(loaded)) return loaded;

    if (core.requiring.contains(key)) return cx.fail("{s} requires itself", .{key});
    try core.requiring.put(core.gpa, key, {});
    defer _ = core.requiring.remove(key);
    const blob = e.source.read(.from(r.plugin), .from(r.path)).get() catch |err| return cx.fail("{s}: {s}", .{ key, try script.whyOf(a, core.runtime, err) });
    defer blob.owner.drop();
    // Wrapped on its first line, so lines still match
    const source = try std.mem.concat(a, u8, &.{ "(function (module, exports, require) {", blob.bytes.slice(), "\n})" });
    const f = try e.evaluate(a, key, source, 0);
    if (c.JS_IsException(f)) return f;
    defer c.JS_FreeValue(ctx, f);
    const module = c.JS_NewObject(ctx);
    const exports = c.JS_NewObject(ctx);
    qjs.set(ctx, module, "exports", c.JS_DupValue(ctx, exports));
    var args = [3]Value{ module, exports, make(ctx, r) };
    defer for (args) |v| c.JS_FreeValue(ctx, v);
    const ran = c.JS_Call(ctx, f, qjs.undefined_value, args.len, &args);
    if (c.JS_IsException(ran)) return ran;
    c.JS_FreeValue(ctx, ran);
    const given = qjs.get(ctx, module, "exports");
    qjs.set(ctx, e.modules, key, c.JS_DupValue(ctx, given));
    return given;
}
