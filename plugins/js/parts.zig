//! A `.wrs`'s JS. Each part is an async function inside its parent's scope.
//! `data` has the statics in scope, and functions are called by name. A hook's code has `original`.
//! `start` runs after its code, `tick` before each game tick, `changed` as a value changes and `stop` when the part stops. Each part has its own `wraith`, so what it makes goes with it.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const game = @import("game.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Call = values.Call;
const Fail = script.Fail;
const Parts = values.S.Parts;
const H = values.S.Hooks;

pub const Writer = struct {
    unit: *const script.Unit,

    /// The functions it calls that it doesn't write.
    names: []const []const u8,

    pub const tail = "\n}})";
    pub const after_block = ";";

    /// Its own code is in a block, so it can redeclare names from outside.
    pub fn head(how: Writer, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("(async function($part){const data=$part.data,wraith=$part.wraith,{");
        for (how.names) |n| try w.print("{s},", .{n});
        try w.writeAll("}=$part.functions;{$part.run=$code=>eval($code);");
        inline for (.{ "start", "tick", "changed", "stop" }) |n| try w.writeAll("$part." ++ n ++ "=()=>typeof " ++ n ++ "===\"function\"?" ++ n ++ ":undefined;");
    }

    pub fn open(how: Writer, w: *std.Io.Writer, f: script.PartFunction) std.Io.Writer.Error!void {
        if (f.is_hook) try w.print("$part.hook(\"{s}\",function(hook", .{f.name}) else {
            // What gives nothing can wait for things
            if (how.unit.resolved(f.signature.ret) == .void) try w.writeAll("async ");
            try w.print("function {s}(", .{f.name});
        }
        for (f.signature.params, 0..) |p, i| {
            if (i > 0 or f.is_hook) try w.writeByte(',');
            try w.writeAll(p.name);
            if (p.default) |v| {
                try w.writeByte('=');
                if (!try script.literal(w, how.unit, p.type, v)) try w.writeAll("undefined");
            }
        }
        try w.writeAll(if (f.is_hook) "){const original=(...$given)=>hook.original(...$given);" else "){");
    }

    pub fn close(_: Writer, w: *std.Io.Writer, f: script.PartFunction) std.Io.Writer.Error!void {
        if (f.is_hook) try w.writeAll("});") else try w.print("}}$part.made(\"{s}\",{s});", .{ f.name, f.name });
    }
};

/// What its code has as `$part`.
pub fn new(cx: *Call, part: u32) Fail!Value {
    const ctx = cx.on;
    const o = c.JS_NewObject(ctx);
    errdefer c.JS_FreeValue(ctx, o);
    qjs.set(ctx, o, "wraith", cx.core.api(ctx, cx.life));
    qjs.set(ctx, o, "data", game.make(ctx, .{ .data = part }));
    // It has no prototype, so only they're in it
    const functions = c.JS_NewObjectProto(ctx, qjs.null_value);
    qjs.set(ctx, o, "functions", functions);
    for (try Parts.callable(cx, part)) |d| {
        const name = try cx.scratch.dupeSentinel(u8, script.lastName(cx.core.unit.decl(d).name), 0);
        qjs.set(ctx, functions, name, game.valueOf(ctx, .{ .function = d }));
    }
    inline for (.{ "hook", "made" }) |name| qjs.set(ctx, o, name, c.JS_NewCClosure(ctx, give, name, null, 2, @intCast(part), @ptrCast(@constCast(name))));
    return o;
}

/// `$part.hook(name, function)` and `$part.made(name, function)`.
fn give(ctx: ?*c.JSContext, _: Value, argc: c_int, argv: [*c]Value, part: c_int, which: ?*anyopaque) callconv(.c) Value {
    return values.guarded(ctx, struct {
        fn run(cx: *Call, in: u32, args: []const Value, is_hook: bool) Fail!Value {
            const name = (try values.Lang.toText(cx.on, qjs.arg(args, 0), cx.scratch)).?;
            try (if (is_hook) H.hookPart(cx, in, name, qjs.arg(args, 1)) else H.make(cx, in, name, qjs.arg(args, 1)));
            return qjs.undefined_value;
        }
    }.run, .{ @as(u32, @intCast(part)), qjs.args(argc, argv), @as([*]const u8, @ptrCast(which.?))[0] == 'h' });
}

/// Runs `text`, from `Writer`, for `held`.
pub fn run(cx: *Call, held: Value, parent: ?Value, file: []const u8, text: []const u8) Fail!void {
    const ctx = cx.on;
    const e = Engine.from(ctx);
    const function = if (parent) |p| blk: {
        const given = qjs.string(ctx, text);
        defer c.JS_FreeValue(ctx, given);
        break :blk call(ctx, p, "run", &.{given});
    } else try e.evaluate(cx.scratch, file, text, 0);
    defer c.JS_FreeValue(ctx, function);
    if (c.JS_IsException(function)) return thrown(cx, file);
    var given = [_]Value{held};
    const promise = c.JS_Call(ctx, function, qjs.undefined_value, 1, &given);
    defer c.JS_FreeValue(ctx, promise);
    if (c.JS_IsException(promise)) return thrown(cx, file);
    try settle(cx, promise, file);
    try callOwn(cx, held, parent, "start");
    try startTicking(cx, held, parent);
}

pub fn changed(cx: *Call, held: Value, parent: ?Value) Fail!void {
    return callOwn(cx, held, parent, "changed");
}

/// Calls its own `name`, if it has one, and waits for the Promise it may give.
fn callOwn(cx: *Call, held: Value, parent: ?Value, name: [*:0]const u8) Fail!void {
    const ctx = cx.on;
    const function = functionOf(ctx, held, parent, name) orelse return;
    defer c.JS_FreeValue(ctx, function);
    const given = c.JS_Call(ctx, function, qjs.undefined_value, 0, null);
    defer c.JS_FreeValue(ctx, given);
    if (c.JS_IsException(given)) return thrown(cx, "");
    if (c.JS_IsPromise(given)) try settle(cx, given, "");
}

pub fn end(cx: *Call, held: Value, parent: ?Value) Fail!void {
    const ctx = cx.on;
    const ticking = qjs.get(ctx, held, "ticking");
    defer c.JS_FreeValue(ctx, ticking);
    untick(ctx, ticking);
    try callOwn(cx, held, parent, "stop");
}

/// Its own function `name`, not one from the code around it.
fn functionOf(ctx: qjs.Context, held: Value, parent: ?Value, name: [*:0]const u8) ?Value {
    const f = functionIn(ctx, held, name) orelse return null;
    const outer = functionIn(ctx, parent orelse return f, name) orelse return f;
    defer c.JS_FreeValue(ctx, outer);
    if (qjs.pointer(outer) != qjs.pointer(f)) return f;
    c.JS_FreeValue(ctx, f);
    return null;
}

fn functionIn(ctx: qjs.Context, held: Value, name: [*:0]const u8) ?Value {
    const f = qjs.got(ctx, call(ctx, held, name, &.{}));
    if (c.JS_IsFunction(ctx, f)) return f;
    c.JS_FreeValue(ctx, f);
    return null;
}

fn startTicking(cx: *Call, held: Value, parent: ?Value) Fail!void {
    const ctx = cx.on;
    const tick = functionOf(ctx, held, parent, "tick") orelse return;
    defer c.JS_FreeValue(ctx, tick);
    const wraith = qjs.get(ctx, held, "wraith");
    defer c.JS_FreeValue(ctx, wraith);
    const ticking = try ticked(ctx, cx.scratch, tick, wraith);
    if (c.JS_IsException(ticking)) return thrown(cx, "");
    qjs.set(ctx, held, "ticking", ticking);
}

/// Runs `tick` on each of `wraith`'s ticks from now on. Returns what stops it, or an exception.
pub fn ticked(ctx: qjs.Context, scratch: std.mem.Allocator, tick: Value, wraith: Value) error{OutOfMemory}!Value {
    const source =
        \\((tick,wraith)=>{let on=wraith.phases().before(Wraith.Update,()=>{try{tick()}catch(e){console.error(`tick failed, so it's stopped: ${e}\n${e.stack??""}`);on?.drop();on=null}});return{drop(){on?.drop();on=null}}})
    ;
    const start = try Engine.from(ctx).evaluate(scratch, "tick", source, 0);
    defer c.JS_FreeValue(ctx, start);
    if (c.JS_IsException(start)) return start;
    var given = [_]Value{ tick, wraith };
    return c.JS_Call(ctx, start, qjs.undefined_value, given.len, &given);
}

pub fn untick(ctx: qjs.Context, ticking: Value) void {
    if (c.JS_IsObject(ticking)) c.JS_FreeValue(ctx, qjs.got(ctx, call(ctx, ticking, "drop", &.{})));
}

fn call(ctx: qjs.Context, o: Value, name: [*:0]const u8, args: []const Value) Value {
    const f = qjs.get(ctx, o, name);
    defer c.JS_FreeValue(ctx, f);
    if (!c.JS_IsFunction(ctx, f)) return qjs.undefined_value;
    return c.JS_Call(ctx, f, o, @intCast(args.len), @constCast(args.ptr));
}

/// Waits for `promise`, and throws if it's rejected.
fn settle(cx: *Call, promise: Value, file: []const u8) Fail!void {
    const ctx = cx.on;
    c.JS_PromiseMarkAsHandled(ctx, promise);
    if (!Engine.from(ctx).settled(promise)) return cx.fail("it was stopped", .{});
    if (c.JS_PromiseState(ctx, promise) != c.JS_PROMISE_REJECTED) return;
    const why = c.JS_PromiseResult(ctx, promise);
    defer c.JS_FreeValue(ctx, why);
    return said(cx, why, file);
}

fn thrown(cx: *Call, file: []const u8) Fail {
    const why = c.JS_GetException(cx.on);
    defer c.JS_FreeValue(cx.on, why);
    return said(cx, why, file);
}

/// The file name for a nested part's lines, as its parent runs it.
const evaluated = "<input>";

fn said(cx: *Call, why: Value, file: []const u8) Fail {
    const text = qjs.thrownText(cx.on, why, cx.scratch, true);
    if (file.len == 0) return cx.fail("{s}", .{text});
    const size = std.mem.replacementSize(u8, text, evaluated, file);
    const out = try cx.scratch.alloc(u8, size);
    _ = std.mem.replace(u8, text, evaluated, file, out);
    return cx.fail("{s}", .{out});
}
