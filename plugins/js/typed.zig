//! Code typed for a script: runs it as global code, including `await`, and looks into JS values.

const std = @import("std");
const script = @import("shared_script");
const game = @import("game.zig");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Context = qjs.Context;
const Call = values.Call;
const Core = values.Core;
const Fail = script.Fail;
const Known = values.S.Names.Known;

pub const separators = ".";
pub const keywords: []const []const u8 = &.{ "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else", "extends", "false", "finally", "for", "function", "if", "in", "instanceof", "let", "new", "null", "return", "super", "switch", "this", "throw", "true", "try", "typeof", "undefined", "var", "void", "while", "yield" };

/// They're in the order they were put there.
pub const unordered = false;

const name = "console";

pub fn evaluate(cx: *Call, code: []const u8) Fail!script.Outcome(Value) {
    const ctx = cx.on;
    const e = Engine.from(ctx);
    const promise = blk: {
        if (try asObject(cx.scratch, code)) |object| {
            const promise = try e.evaluate(cx.scratch, name, object, c.JS_EVAL_FLAG_ASYNC);
            if (!c.JS_IsException(promise)) break :blk promise;
            qjs.forget(ctx);
        }
        break :blk try e.evaluate(cx.scratch, name, code, c.JS_EVAL_FLAG_ASYNC);
    };
    if (c.JS_IsException(promise)) {
        const thrown = c.JS_GetException(ctx);
        defer c.JS_FreeValue(ctx, thrown);
        return .{ .raised = qjs.thrownText(ctx, thrown, cx.scratch, true) };
    }
    defer c.JS_FreeValue(ctx, promise);
    // What it throws is told here, not logged
    c.JS_PromiseMarkAsHandled(ctx, promise);
    if (!e.settled(promise)) return .{ .raised = "cancelled" };
    const result = c.JS_PromiseResult(ctx, promise);
    defer c.JS_FreeValue(ctx, result);
    if (c.JS_PromiseState(ctx, promise) == c.JS_PROMISE_REJECTED) return .{ .raised = qjs.thrownText(ctx, result, cx.scratch, true) };
    const value = qjs.get(ctx, result, "value");
    if (c.JS_IsUndefined(value)) return .{ .gave = &.{} };
    return .{ .gave = try cx.scratch.dupe(Value, &.{value}) };
}

/// What starts like a block's an object if it can be, else null.
fn asObject(a: std.mem.Allocator, code: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, code, " \t\r\n"), "{")) return null;
    return try std.mem.concat(a, u8, &.{ "(", code, "\n)" });
}

/// Uses its own engine, so it never waits for running code.
pub fn isComplete(core: *Core, code: []const u8) bool {
    const jrt = c.JS_NewRuntime2(&Engine.malloc_functions, Engine.of(core)) orelse return true;
    defer c.JS_FreeRuntime(jrt);
    const ctx = c.JS_NewContextRaw(jrt) orelse return true;
    defer c.JS_FreeContext(ctx);
    // Nothing compiles without both
    _ = c.JS_AddIntrinsicBaseObjects(ctx);
    _ = c.JS_AddIntrinsicEval(ctx);
    var arena: std.heap.ArenaAllocator = .init(core.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    return isWhole(ctx, a, code) catch true;
}

fn isWhole(ctx: Context, a: std.mem.Allocator, code: []const u8) error{OutOfMemory}!bool {
    const as_code = try compiles(ctx, a, code);
    if (as_code == .whole) return true;
    const object = try asObject(a, code) orelse return as_code != .ends_early;
    if (try compiles(ctx, a, object) == .whole) return true;
    const open = object[0 .. object.len - ")".len];
    return as_code != .ends_early and try compiles(ctx, a, open) != .ends_early;
}

fn compiles(ctx: Context, a: std.mem.Allocator, code: []const u8) error{OutOfMemory}!enum { whole, ends_early, wrong } {
    const source = try a.dupeSentinel(u8, code, 0);
    const compiled = c.JS_Eval(ctx, source.ptr, source.len, name, c.JS_EVAL_TYPE_GLOBAL | c.JS_EVAL_FLAG_COMPILE_ONLY | c.JS_EVAL_FLAG_ASYNC);
    defer c.JS_FreeValue(ctx, compiled);
    if (!c.JS_IsException(compiled)) return .whole;
    const thrown = c.JS_GetException(ctx);
    defer c.JS_FreeValue(ctx, thrown);
    const why = qjs.thrownText(ctx, thrown, a, false);
    for ([_][]const u8{ "end of input", "token in expression: ''", "end of comment", "got ''" }) |early| if (std.mem.indexOf(u8, why, early) != null) return .ends_early;
    return .wrong;
}

pub fn knownOf(ctx: Context, v: Value) ?Known {
    if (values.Lang.objectAt(ctx, v)) |o| return if (o.type == .trait) .{ .trait = o.type.trait } else null;
    const t = game.thingAt(ctx, v) orelse return null;
    return switch (t.*) {
        .space => |space| .{ .space = space },
        .structure => |d| .{ .structure = d },
        .view => |x| .{ .view = x.type },
        .addresses, .data => null,
    };
}

pub fn hasMore(ctx: Context, v: Value) bool {
    return c.JS_IsArray(v) or values.Lang.isRecord(ctx, v);
}

/// Text as JSON, an error's message, arrays by how many they have, and objects as JSON if they can be.
pub fn described(cx: *Call, v: Value) Fail![]const u8 {
    const ctx = cx.on;
    const a = cx.scratch;
    if (c.JS_IsString(v)) return script.quoted(a, qjs.textOf(ctx, v, a));
    if (c.JS_IsError(v)) return qjs.thrownText(ctx, v, a, false);
    if (c.JS_IsFunction(ctx, v)) return qjs.partOf(ctx, v, "name", a);
    if (c.JS_IsArray(v)) return std.fmt.allocPrint(a, "{d} items", .{values.Lang.listLen(ctx, v)});
    if (values.Lang.isRecord(ctx, v)) {
        const json = qjs.got(ctx, c.JS_JSONStringify(ctx, v, qjs.undefined_value, qjs.undefined_value));
        defer c.JS_FreeValue(ctx, json);
        return if (c.JS_IsString(json)) qjs.textOf(ctx, json, a) else "";
    }
    return qjs.textOf(ctx, v, a);
}

/// Each of `v`'s own properties, by `to.add`.
pub fn eachIn(cx: *Call, v: Value, to: anytype) Fail!void {
    const ctx = cx.on;
    const is_array = c.JS_IsArray(v);
    const keys: Keys = .of(ctx, v, c.JS_GPN_STRING_MASK | c.JS_GPN_ENUM_ONLY);
    defer keys.free();
    for (keys.all) |p| {
        const key = try keys.name(p, cx.scratch);
        const item = c.JS_GetProperty(ctx, v, p.atom);
        if (c.JS_IsException(item)) {
            qjs.forget(ctx);
            continue;
        }
        defer c.JS_FreeValue(ctx, item);
        try to.add(if (is_array) try std.fmt.allocPrint(cx.scratch, "[{s}]", .{key}) else key, item);
    }
}

/// An object's own keys.
const Keys = struct {
    ctx: Context,

    /// Called when it's freed.
    tab: [*c]c.JSPropertyEnum,
    all: []const c.JSPropertyEnum,

    fn of(ctx: Context, v: Value, flags: c_int) Keys {
        var tab: [*c]c.JSPropertyEnum = null;
        var len: u32 = 0;
        if (c.JS_GetOwnPropertyNames(ctx, &tab, &len, v, flags) != 0) qjs.forget(ctx);
        return .{ .ctx = ctx, .tab = tab, .all = if (tab) |_| tab[0..len] else &.{} };
    }

    fn free(k: Keys) void {
        if (k.tab) |_| c.JS_FreePropertyEnum(k.ctx, k.tab, @intCast(k.all.len));
    }

    fn name(k: Keys, p: c.JSPropertyEnum, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const text = c.JS_AtomToCString(k.ctx, p.atom) orelse {
            qjs.forget(k.ctx);
            return "";
        };
        defer c.JS_FreeCString(k.ctx, text);
        return a.dupe(u8, std.mem.span(text));
    }
};

pub fn global(ctx: Context) Value {
    return c.JS_GetGlobalObject(ctx);
}

/// `next`, in place of `at`.
pub fn replaced(ctx: Context, at: Value, next: Value) Value {
    c.JS_FreeValue(ctx, at);
    return next;
}

/// `o`'s `key`, or its prototype's, with no getter run.
pub fn rawIn(cx: *Call, o: Value, key: []const u8) Fail!?Value {
    const ctx = cx.on;
    if (!isPlain(o) or !isName(key)) return null;
    const atom = c.JS_NewAtomLen(ctx, key.ptr, key.len);
    defer c.JS_FreeAtom(ctx, atom);
    var at = c.JS_DupValue(ctx, o);
    defer c.JS_FreeValue(ctx, at);
    while (isPlain(at)) {
        var d: c.JSPropertyDescriptor = undefined;
        const found = c.JS_GetOwnProperty(ctx, &d, at, atom);
        if (found < 0) qjs.forget(ctx);
        if (found > 0) {
            if (d.flags & c.JS_PROP_GETSET == 0) return d.value;
            for ([_]Value{ d.getter, d.setter, d.value }) |v| c.JS_FreeValue(ctx, v);
            return null;
        }
        at = replaced(ctx, at, c.JS_GetPrototype(ctx, at));
    }
    const all = global(ctx);
    defer c.JS_FreeValue(ctx, all);
    if (qjs.pointer(all) != qjs.pointer(o)) return null;
    // `let` and `const` variables aren't in any object, so read them by name
    const v = qjs.got(ctx, try Engine.from(ctx).evaluate(cx.scratch, name, key, 0));
    return if (c.JS_IsUndefined(v)) null else v;
}

/// The names in `o` and its prototypes.
pub fn namesIn(cx: *Call, o: Value, _: bool, names: *std.ArrayList([]const u8)) Fail!void {
    const ctx = cx.on;
    var at = c.JS_DupValue(ctx, o);
    defer c.JS_FreeValue(ctx, at);
    while (isPlain(at)) {
        const keys: Keys = .of(ctx, at, c.JS_GPN_STRING_MASK);
        defer keys.free();
        for (keys.all) |p| {
            const key = try keys.name(p, cx.scratch);
            if (isName(key)) try names.append(cx.scratch, key);
        }
        at = replaced(ctx, at, c.JS_GetPrototype(ctx, at));
    }
}

/// An object that runs no code when its contents are read.
fn isPlain(v: Value) bool {
    return c.JS_IsObject(v) and !c.JS_IsProxy(v);
}

fn isName(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |x| if (!std.ascii.isAlphanumeric(x) and x != '_' and x != '$' and x < 0x80) return false;
    return true;
}
