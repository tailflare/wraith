//! Converts Wraith's values to and from JS. 64-bit integers past 2^53 are BigInt, bytes are Uint8Array, enums are names, structs are objects and optionals are null.
//! Errors are thrown, and async calls return a Promise. JS functions and objects work as functions and traits.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const Engine = @import("Engine.zig");
const game = @import("game.zig");
const hooks = @import("hooks.zig");
const modules = @import("modules.zig");
const parts = @import("parts.zig");
const promises = @import("promises.zig");
const serve = @import("serve.zig");
const typed = @import("typed.zig");

const c = qjs.c;
const JSValue = qjs.Value;
const Fail = script.Fail;
const Object = script.Object;

/// JS for `shared_script`. Each value made must be freed or passed on.
pub const Lang = struct {
    pub const name = "JS";
    pub const list_name = "an array";
    pub const record_name = "an object";
    pub const On = qjs.Context;
    pub const Value = JSValue;
    pub const Held = JSValue;
    pub const Args = []const JSValue;
    pub const Ret = JSValue;
    pub const Result = JSValue;
    pub const Callee = serve.Callee;
    pub const closed = serve.closed;
    pub const serveOn = serve.serveOn;
    pub const serveOff = serve.serveOff;
    pub const callee = serve.callee;
    pub const dropCallee = serve.dropCallee;
    pub const invoke = serve.invoke;
    pub const returned = serve.returned;
    pub const dropResult = serve.dropResult;
    pub const serveAsync = serve.serveAsync;
    pub const awaited = promises.awaited;
    pub const functionAt = game.functionAt;
    pub const viewAt = game.viewAt;

    /// The struct or trait itself, like `Example.Weather`.
    pub fn typeAt(ctx: On, v: JSValue) ?script.DeclId {
        const t = game.thingAt(ctx, v) orelse return null;
        return if (t.* == .type) t.type else null;
    }
    pub const paramNames = hooks.paramNames;
    pub const hookObject = hooks.hookObject;
    pub const separators = typed.separators;
    pub const method_separator = typed.separators;
    pub const keywords = typed.keywords;
    pub const unordered = typed.unordered;
    pub const evaluate = typed.evaluate;
    pub const isComplete = typed.isComplete;
    pub const knownOf = typed.knownOf;
    pub const partOf = game.valueOf;
    pub const hasMore = typed.hasMore;
    pub const described = typed.described;
    pub const eachIn = typed.eachIn;
    pub const global = typed.global;
    pub const language = Engine.language;
    pub const PartWriter = parts.Writer;
    pub const newPart = parts.new;
    pub const runPart = parts.run;
    pub const partChanged = parts.changed;
    pub const endPart = parts.end;
    pub const replaced = typed.replaced;
    pub const rawIn = typed.rawIn;
    pub const namesIn = typed.namesIn;

    /// Null if it can't be called by name. JS can't wait mid-call, so a name that parks means its async version.
    pub fn methodName(core: *const Core, m: script.Method) ?[]const u8 {
        if (m.method.async_version != null) return null;
        return if (m.method.async_of) |of| core.unit.decl(m.trait).kind.trait.functions[of].name else m.method.name;
    }

    /// `methodName` picks async versions already.
    pub fn canYield(_: *Call) bool {
        return false;
    }

    pub fn enter(core: *Core) void {
        Engine.of(core).enter();
    }

    /// For what ends some of it: JS that runs on hands it over.
    pub fn enterOver(core: *Core) void {
        Engine.of(core).enterOver();
    }
    pub fn leave(core: *Core) void {
        Engine.of(core).leave();
    }
    pub fn letGo(core: *Core) Engine.Frames {
        return Engine.of(core).lend();
    }
    pub fn takeBack(core: *Core, frames: Engine.Frames) void {
        Engine.of(core).reclaim(frames);
    }

    pub fn nil(_: On) JSValue {
        return qjs.null_value;
    }
    pub fn boolean(ctx: On, v: bool) JSValue {
        return c.JS_NewBool(ctx, v);
    }
    /// A number while it's exact, else a BigInt.
    pub fn int(ctx: On, v: i64) JSValue {
        const exact = 1 << 53;
        return if (v > -exact and v < exact) c.JS_NewInt64(ctx, v) else c.JS_NewBigInt64(ctx, v);
    }
    pub fn uint(ctx: On, v: u64) JSValue {
        return if (v < 1 << 53) c.JS_NewInt64(ctx, @intCast(v)) else c.JS_NewBigUint64(ctx, v);
    }
    pub fn float(ctx: On, v: f64) JSValue {
        return c.JS_NewFloat64(ctx, v);
    }
    pub fn text(ctx: On, s: []const u8) JSValue {
        return qjs.string(ctx, s);
    }
    pub fn bytes(ctx: On, s: []const u8) JSValue {
        return c.JS_NewUint8ArrayCopy(ctx, if (s.len == 0) null else s.ptr, s.len);
    }
    pub fn list(ctx: On, _: usize) JSValue {
        return c.JS_NewArray(ctx);
    }
    pub fn listPut(ctx: On, l: JSValue, i: usize, item: JSValue) void {
        _ = c.JS_SetPropertyUint32(ctx, l, @intCast(i), item);
    }
    pub fn record(ctx: On, _: usize) JSValue {
        return c.JS_NewObject(ctx);
    }
    pub fn recordPut(ctx: On, r: JSValue, key: [*:0]const u8, item: JSValue) void {
        qjs.set(ctx, r, key, item);
    }
    pub fn discard(ctx: On, v: JSValue) void {
        c.JS_FreeValue(ctx, v);
    }
    pub fn newObject(ctx: On, o: Object) JSValue {
        const e = Engine.from(ctx);
        const v = switch (o.type) {
            .trait => |d| c.JS_NewObjectProtoClass(ctx, protoOf(e, d) catch return c.JS_ThrowOutOfMemory(ctx), e.classes.object),
            .function => c.JS_NewObjectClass(ctx, e.classes.function),
        };
        if (!c.JS_IsException(v)) attach(Object, e, v, o) catch {
            c.JS_FreeValue(ctx, v);
            return c.JS_ThrowOutOfMemory(ctx);
        };
        return v;
    }
    pub fn fromHeld(ctx: On, v: JSValue) JSValue {
        return c.JS_DupValue(ctx, v);
    }
    pub fn view(ctx: On, v: script.View) JSValue {
        return game.make(ctx, .{ .view = v });
    }
    pub fn ret(_: On, v: ?JSValue) JSValue {
        return v orelse qjs.undefined_value;
    }

    pub fn arg(_: On, given: Args, i: usize) JSValue {
        return qjs.arg(given, i);
    }
    pub fn isNil(_: On, v: JSValue) bool {
        return c.JS_IsUndefined(v) or c.JS_IsNull(v);
    }
    pub fn isBoolean(_: On, v: JSValue) bool {
        return c.JS_IsBool(v);
    }
    pub fn isString(_: On, v: JSValue) bool {
        return c.JS_IsString(v);
    }
    pub fn truthy(ctx: On, v: JSValue) bool {
        return c.JS_ToBool(ctx, v) > 0;
    }
    /// A whole number's or BigInt's, one past an i64 being its 64 bits.
    pub fn toInt(ctx: On, v: JSValue) ?i64 {
        if (c.JS_IsBigInt(v)) {
            var out: i64 = 0;
            if (c.JS_ToBigInt64(ctx, &out, v) != 0) {
                qjs.forget(ctx);
                return null;
            }
            // It wraps, so a number that's too big doesn't come out the same
            for ([_]JSValue{ c.JS_NewBigInt64(ctx, out), c.JS_NewBigUint64(ctx, @bitCast(out)) }, 0..) |same, i| {
                defer c.JS_FreeValue(ctx, same);
                if (c.JS_IsSameValue(ctx, same, v)) return if (i == 0 or out < 0) out else null;
            }
            return null;
        }
        const f = number(ctx, v) orelse return null;
        // NaN is neither
        if (!(f >= -0x1p63 and f < 0x1p63) or @trunc(f) != f) return null;
        return @intFromFloat(f);
    }
    pub fn toFloat(ctx: On, v: JSValue) ?f64 {
        if (c.JS_IsBigInt(v)) return @floatFromInt(toInt(ctx, v) orelse return null);
        return number(ctx, v);
    }
    fn number(ctx: On, v: JSValue) ?f64 {
        if (!c.JS_IsNumber(v)) return null;
        var out: f64 = 0;
        return if (c.JS_ToFloat64(ctx, &out, v) == 0) out else null;
    }
    /// A string's or number's, copied to `a`.
    pub fn toText(ctx: On, v: JSValue, a: std.mem.Allocator) error{OutOfMemory}!?[:0]const u8 {
        if (!c.JS_IsString(v) and !c.JS_IsNumber(v)) return null;
        const s = qjs.toString(ctx, v) orelse return null;
        defer s.free();
        return try a.dupeSentinel(u8, s.slice(), 0);
    }
    /// A Uint8Array's or ArrayBuffer's bytes, or a string's UTF-8, copied.
    pub fn toBytes(ctx: On, v: JSValue, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        if (c.JS_IsString(v)) return try toText(ctx, v, a);
        if (!c.JS_IsObject(v)) return null;
        // An empty one may have no address, without throwing
        for ([_]*const @TypeOf(c.JS_GetUint8Array){ &c.JS_GetUint8Array, &c.JS_GetArrayBuffer }) |get| {
            var len: usize = 0;
            if (get(ctx, &len, v)) |ptr| return try a.dupe(u8, ptr[0..len]);
            if (!c.JS_HasException(ctx)) return "";
            qjs.forget(ctx);
        }
        return null;
    }
    pub fn isList(_: On, v: JSValue) bool {
        return c.JS_IsArray(v);
    }
    /// A plain JS object, not one of ours.
    pub fn isRecord(ctx: On, v: JSValue) bool {
        if (!c.JS_IsObject(v) or c.JS_IsArray(v) or c.JS_IsFunction(ctx, v)) return false;
        return !Engine.from(ctx).classes.has(c.JS_GetClassID(v));
    }
    pub fn isCallable(ctx: On, v: JSValue) bool {
        return c.JS_IsFunction(ctx, v);
    }
    pub fn listLen(ctx: On, v: JSValue) usize {
        const n = qjs.get(ctx, v, "length");
        defer c.JS_FreeValue(ctx, n);
        return @intCast(@max(toInt(ctx, n) orelse 0, 0));
    }
    pub fn listGet(ctx: On, v: JSValue, i: usize) JSValue {
        return qjs.got(ctx, c.JS_GetPropertyUint32(ctx, v, @intCast(i)));
    }
    pub fn recordGet(ctx: On, v: JSValue, key: [*:0]const u8) JSValue {
        return qjs.get(ctx, v, key);
    }
    pub fn drop(ctx: On, v: JSValue) void {
        c.JS_FreeValue(ctx, v);
    }
    pub fn objectAt(ctx: On, v: JSValue) ?*Object {
        const classes = &Engine.from(ctx).classes;
        return attached(Object, v, classes.object) orelse attached(Object, v, classes.function);
    }
    /// As `typeof` gives it, arrays and null told apart.
    pub fn typeName(ctx: On, v: JSValue) []const u8 {
        if (objectAt(ctx, v)) |o| return Engine.from(ctx).core.objectName(o);
        if (c.JS_IsUndefined(v)) return "undefined";
        if (c.JS_IsNull(v)) return "null";
        if (c.JS_IsBool(v)) return "boolean";
        if (c.JS_IsNumber(v)) return "number";
        if (c.JS_IsBigInt(v)) return "bigint";
        if (c.JS_IsString(v)) return "string";
        if (c.JS_IsSymbol(v)) return "symbol";
        if (c.JS_IsFunction(ctx, v)) return "function";
        if (c.JS_IsArray(v)) return "array";
        return "object";
    }
    pub fn identity(_: On, v: JSValue) usize {
        return qjs.pointer(v);
    }
    pub fn hold(ctx: On, v: JSValue) error{OutOfMemory}!JSValue {
        return c.JS_DupValue(ctx, v);
    }
    pub fn unhold(core: *Core, v: JSValue) void {
        c.JS_FreeValue(Engine.of(core).ctx, v);
    }
};

pub const S = script.Script(Lang);
pub const Core = S.Core;
pub const Call = S.Call;

/// QuickJS's classes for Wraith's objects.
pub const Classes = struct {
    /// Trait objects.
    object: c.JSClassID = 0,

    /// Function values.
    function: c.JSClassID = 0,

    /// Game code's namespaces, structs and views.
    thing: c.JSClassID = 0,
    game_function: c.JSClassID = 0,

    fn has(x: *const Classes, id: c.JSClassID) bool {
        return id == x.object or id == x.function or id == x.thing or id == x.game_function;
    }
};

/// What `v` of `class` holds.
pub fn attached(comptime T: type, v: JSValue, class: c.JSClassID) ?*T {
    if (!c.JS_IsObject(v) or c.JS_GetClassID(v) != class) return null;
    return @ptrCast(@alignCast(c.JS_GetOpaque(v, class) orelse return null));
}

/// Makes `v` hold `x`, until its class's finalizer.
pub fn attach(comptime T: type, e: *Engine, v: JSValue, x: T) error{OutOfMemory}!void {
    const at = try e.core.gpa.create(T);
    at.* = x;
    _ = c.JS_SetOpaque(v, at);
}

/// `wraith`, each namespace the script sees, `print`, `console` and what `import` does.
pub fn install(e: *Engine) error{OutOfMemory}!void {
    const core = &e.core;
    const ctx = e.ctx;
    const x = &e.classes;
    const classes = [_]struct { *c.JSClassID, c.JSClassDef }{
        .{ &x.object, .{ .class_name = "WraithObject", .finalizer = finalize } },
        .{ &x.function, .{ .class_name = "WraithFunction", .finalizer = finalize, .call = callFunction } },
        .{ &x.thing, game.thing_class },
        .{ &x.game_function, game.function_class },
    };
    for (classes) |d| {
        _ = c.JS_NewClassID(e.jrt, d[0]);
        if (c.JS_NewClass(e.jrt, d[0].*, &d[1]) != 0) return error.OutOfMemory;
    }
    // Both are functions to JS too, with `bind` and the rest
    for ([_]c.JSClassID{ x.function, x.game_function }) |id| c.JS_SetClassProto(ctx, id, c.JS_GetFunctionProto(ctx));

    const global = c.JS_GetGlobalObject(ctx);
    defer c.JS_FreeValue(ctx, global);
    qjs.set(ctx, global, "wraith", core.api(ctx, &core.life));
    try game.install(e, global);
    installPrint(ctx, global);
    modules.install(e);
}

/// Runs `run(cx, args...)` in its own call, with the lock JS runs under, and throws its errors.
pub fn guarded(context: ?*c.JSContext, comptime run: anytype, args: anytype) JSValue {
    const ctx = context.?;
    const core = &Engine.from(ctx).core;
    var cx = core.begin(ctx) catch return c.JS_ThrowOutOfMemory(ctx);
    defer core.end(&cx);
    return @call(.auto, run, .{&cx} ++ args) catch |err| switch (err) {
        error.OutOfMemory => c.JS_ThrowOutOfMemory(ctx),
        error.Raise => c.JS_Throw(ctx, failure(&cx)),
    };
}

/// Why a call failed, as an Error. One of a set has its `name`, `message` and `where`, the call it's from.
pub fn failure(cx: *Call) JSValue {
    const r = cx.raised orelse return qjs.newError(cx.on, cx.message);
    const e = qjs.newError(cx.on, if (r.said.len > 0) r.said else r.err);
    qjs.set(cx.on, e, "name", qjs.string(cx.on, r.err));
    qjs.set(cx.on, e, "where", qjs.string(cx.on, r.in));
    return e;
}

fn finalize(jrt: ?*c.JSRuntime, v: JSValue) callconv(.c) void {
    const e = Engine.ofRuntime(jrt);
    const o = attached(Object, v, e.classes.object) orelse attached(Object, v, e.classes.function) orelse return;
    Core.collected(o);
    e.core.gpa.destroy(o);
}

/// The prototype for trait `d`, with its and its bases' functions, made once.
fn protoOf(e: *Engine, d: script.DeclId) error{OutOfMemory}!JSValue {
    if (e.protos.get(d)) |p| return p;
    const ctx = e.ctx;
    const a = e.core.arena.allocator();
    try e.protos.ensureUnusedCapacity(e.core.gpa, 1);
    const methods = try script.methodsOf(a, e.core.unit, d, e.core.variant);
    const proto = c.JS_NewObject(ctx);
    errdefer c.JS_FreeValue(ctx, proto);
    qjs.set(ctx, proto, "toString", c.JS_NewCFunction(ctx, toString, "toString", 0));
    qjs.set(ctx, proto, "valueOf", c.JS_NewCFunction(ctx, valueOf, "valueOf", 0));
    // Its own last, over its bases'
    var i = methods.len;
    while (i > 0) {
        i -= 1;
        const m = &methods[i];
        const name = try a.dupeSentinel(u8, Lang.methodName(&e.core, m.*) orelse continue, 0);
        qjs.set(ctx, proto, name, c.JS_NewCClosure(ctx, callMethod, name, null, @intCast(m.method.signature.params.len), @intCast(@backingInt(d)), @constCast(m)));
    }
    if (std.mem.eql(u8, e.core.unit.decl(d).name, "Wraith.Hooks")) hooks.addExtras(ctx, proto);
    addDispose(ctx, proto);
    e.protos.putAssumeCapacity(d, proto);
    return proto;
}

/// `using x = ...` drops it as it goes out of scope.
fn addDispose(ctx: qjs.Context, proto: JSValue) void {
    const drop = qjs.get(ctx, proto, "drop");
    if (!c.JS_IsFunction(ctx, drop)) return c.JS_FreeValue(ctx, drop);
    const global = c.JS_GetGlobalObject(ctx);
    defer c.JS_FreeValue(ctx, global);
    const symbols = qjs.get(ctx, global, "Symbol");
    defer c.JS_FreeValue(ctx, symbols);
    const dispose = qjs.get(ctx, symbols, "dispose");
    defer c.JS_FreeValue(ctx, dispose);
    const atom = c.JS_ValueToAtom(ctx, dispose);
    defer c.JS_FreeAtom(ctx, atom);
    if (c.JS_SetProperty(ctx, proto, atom, drop) < 0) qjs.forget(ctx);
}

/// `object.name(...)`.
fn callMethod(ctx: ?*c.JSContext, this: JSValue, argc: c_int, argv: [*c]JSValue, magic: c_int, user: ?*anyopaque) callconv(.c) JSValue {
    const m: *const script.Method = @ptrCast(@alignCast(user.?));
    const d: script.DeclId = @fromBackingInt(@intCast(magic));
    return guarded(ctx, struct {
        fn run(cx: *Call, self: JSValue, method: *const script.Method, trait: script.DeclId, args: []const JSValue) Fail!JSValue {
            const o = Lang.objectAt(cx.on, self);
            if (o == null or o.?.type != .trait or o.?.type.trait != trait) return cx.fail("call {s} on its object", .{method.method.name});
            return S.callObject(cx, o.?, method.*, args);
        }
    }.run, .{ this, m, d, qjs.args(argc, argv) });
}

/// `f(...)` for a function of Wraith's or another plugin's.
fn callFunction(ctx: ?*c.JSContext, function: JSValue, _: JSValue, argc: c_int, argv: [*c]JSValue, _: c_int) callconv(.c) JSValue {
    return guarded(ctx, struct {
        fn run(cx: *Call, f: JSValue, args: []const JSValue) Fail!JSValue {
            return S.callObject(cx, Lang.objectAt(cx.on, f).?, null, args);
        }
    }.run, .{ function, qjs.args(argc, argv) });
}

fn toString(context: ?*c.JSContext, this: JSValue, _: c_int, _: [*c]JSValue) callconv(.c) JSValue {
    const ctx = context.?;
    const o = Lang.objectAt(ctx, this) orelse return qjs.string(ctx, "[object]");
    return qjs.string(ctx, Engine.from(ctx).core.objectName(o));
}

/// Where it is, so `+a === +b` says two are the same.
fn valueOf(context: ?*c.JSContext, this: JSValue, _: c_int, _: [*c]JSValue) callconv(.c) JSValue {
    const ctx = context.?;
    const o = Lang.objectAt(ctx, this) orelse return c.JS_DupValue(ctx, this);
    return Lang.uint(ctx, o.pair[0]);
}

/// `print`, and `console`'s `log`, `info`, `debug`, `warn` and `error`, to the log at their levels.
fn installPrint(ctx: qjs.Context, global: JSValue) void {
    const console = c.JS_NewObject(ctx);
    const levels = [_]struct { [*:0]const u8, script.W.Level }{ .{ "log", .info }, .{ "info", .info }, .{ "debug", .debug }, .{ "warn", .warn }, .{ "error", .err } };
    for (levels) |l| qjs.set(ctx, console, l[0], printer(ctx, l[0], l[1]));
    qjs.set(ctx, global, "console", console);
    qjs.set(ctx, global, "print", printer(ctx, "print", .info));
}

fn printer(ctx: qjs.Context, name: [*:0]const u8, level: script.W.Level) JSValue {
    return c.JS_NewCClosure(ctx, print, name, null, 0, @intCast(@backingInt(level)), null);
}

fn print(ctx: ?*c.JSContext, _: JSValue, argc: c_int, argv: [*c]JSValue, magic: c_int, _: ?*anyopaque) callconv(.c) JSValue {
    return guarded(ctx, struct {
        fn run(cx: *Call, args: []const JSValue, level: script.W.Level) Fail!JSValue {
            var out: std.ArrayList(u8) = .empty;
            for (args, 0..) |v, i| {
                if (i > 0) try out.append(cx.scratch, ' ');
                try out.appendSlice(cx.scratch, shown(cx, v));
            }
            cx.core.log(level, out.items);
            return qjs.undefined_value;
        }
    }.run, .{ qjs.args(argc, argv), @as(script.W.Level, @fromBackingInt(@intCast(magic))) });
}

/// `v` as `print` shows it: an error with its stack, JS's own objects as JSON.
fn shown(cx: *Call, v: JSValue) []const u8 {
    const ctx = cx.on;
    if (c.JS_IsError(v)) return qjs.thrownText(ctx, v, cx.scratch, true);
    if (Lang.isRecord(ctx, v) or Lang.isList(ctx, v)) {
        const json = qjs.got(ctx, c.JS_JSONStringify(ctx, v, qjs.undefined_value, qjs.undefined_value));
        defer c.JS_FreeValue(ctx, json);
        if (!c.JS_IsUndefined(json)) return qjs.textOf(ctx, json, cx.scratch);
    }
    return qjs.textOf(ctx, v, cx.scratch);
}
