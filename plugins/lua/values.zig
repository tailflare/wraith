//! Converts Wraith's values to and from Lua. Enums are names, structs and lists are tables, optionals are nil and traits are userdata called with `:`.
//! Errors are raised. An async call yields its coroutine, or parks its task, and returns the value. Lua functions and tables work as functions and traits.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const Engine = @import("Engine.zig");
const game = @import("game.zig");
const hooks = @import("hooks.zig");
const parts = @import("parts.zig");
const require = @import("require.zig");
const runs = @import("runs.zig");
const serve = @import("serve.zig");
const typed = @import("typed.zig");

const Fail = script.Fail;
const Object = script.Object;
const State = *c.lua_State;

/// Lua for `shared_script`. Values are stack indices, each pushed on top.
pub const Lang = struct {
    pub const name = "Lua";
    pub const list_name = "a table";
    pub const record_name = "a table";
    pub const On = State;
    pub const Value = c_int;

    /// A registry ref.
    pub const Held = c_int;

    /// Where the arguments start.
    pub const Args = c_int;

    /// How many values it returns.
    pub const Ret = c_int;

    pub const Result = c_int;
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
    pub const functionAt = game.functionAt;
    pub const paramNames = hooks.paramNames;
    pub const hookObject = hooks.hookObject;
    pub const viewAt = game.viewAt;

    /// The struct or trait itself, like `Example.Weather`.
    pub fn typeAt(L: On, at: c_int) ?script.DeclId {
        const known = game.knownAt(L, at) orelse return null;
        return if (known == .type) known.type else null;
    }
    pub const language = Engine.language;
    pub const PartWriter = parts.Writer;
    pub const newPart = parts.new;
    pub const runPart = parts.run;
    pub const partChanged = parts.changed;
    pub const endPart = parts.end;
    pub const separators = typed.separators;
    pub const method_separator = typed.method_separator;
    pub const keywords = typed.keywords;
    pub const unordered = typed.unordered;
    pub const evaluate = typed.evaluate;
    pub const isComplete = typed.isComplete;
    pub const knownOf = typed.knownOf;
    pub const partOf = typed.partOf;
    pub const hasMore = typed.hasMore;
    pub const described = typed.described;
    pub const eachIn = typed.eachIn;
    pub const global = typed.global;
    pub const replaced = typed.replaced;
    pub const rawIn = typed.rawIn;
    pub const namesIn = typed.namesIn;

    /// Null for one it isn't called by, as Lua waits in place.
    pub fn methodName(_: *const Core, m: script.Method) ?[]const u8 {
        return if (m.method.async_of != null) null else m.method.name;
    }

    /// Whether what it calls can yield its coroutine.
    pub fn canYield(cx: *Call) bool {
        return runs.yieldable(cx) != null;
    }

    pub fn enter(core: *Core) void {
        Engine.of(core).enter();
    }

    /// For what ends some of it: Lua that runs on hands it over anyway.
    pub const enterOver = enter;

    pub fn leave(core: *Core) void {
        Engine.of(core).leave();
    }
    pub fn letGo(core: *Core) void {
        Engine.of(core).leave();
    }
    pub fn takeBack(core: *Core, _: void) void {
        Engine.of(core).enter();
    }

    /// Waits for the promise at `promise` without the lock, and returns its result.
    pub fn awaited(cx: *Call, what: []const u8, inner: ?script.TypeId, promise: *const anyopaque) Fail!c_int {
        const p: *const script.AnyPromise = @ptrCast(@alignCast(promise));
        if (p.table == null) return cx.fail("{s}: out of memory", .{what});
        if (runs.yieldable(cx)) |run| return runs.await(cx, run, what, inner, promise);
        letGo(cx.core);
        const settled = script.sync.settled(cx.core.tasks, p.*);
        takeBack(cx.core, {});
        if (!settled) return S.raise(cx, what, script.cancelled);
        defer p.drop();
        return ret(cx.on, try S.taken(cx, what, inner, promise));
    }

    fn top(L: On) c_int {
        return c.lua_gettop(L);
    }
    pub fn nil(L: On) c_int {
        c.lua_pushnil(L);
        return top(L);
    }
    pub fn boolean(L: On, v: bool) c_int {
        c.lua_pushboolean(L, @intFromBool(v));
        return top(L);
    }
    pub fn int(L: On, v: i64) c_int {
        c.lua_pushinteger(L, v);
        return top(L);
    }
    pub fn uint(L: On, v: u64) c_int {
        return int(L, @bitCast(v));
    }
    pub fn float(L: On, v: f64) c_int {
        c.lua_pushnumber(L, v);
        return top(L);
    }
    pub fn text(L: On, s: []const u8) c_int {
        _ = c.lua_pushlstring(L, s.ptr, s.len);
        return top(L);
    }
    pub fn bytes(L: On, s: []const u8) c_int {
        return text(L, s);
    }
    pub fn list(L: On, len: usize) c_int {
        c.luaL_checkstack(L, 8, null);
        c.lua_createtable(L, @intCast(@min(len, std.math.maxInt(c_int))), 0);
        return top(L);
    }
    /// The item's on top.
    pub fn listPut(L: On, l: c_int, i: usize, _: c_int) void {
        c.lua_rawseti(L, l, @intCast(i + 1));
    }
    pub fn record(L: On, n: usize) c_int {
        c.luaL_checkstack(L, 8, null);
        c.lua_createtable(L, 0, @intCast(@min(n, 64)));
        return top(L);
    }
    pub fn recordPut(L: On, r: c_int, key: [*:0]const u8, _: c_int) void {
        c.lua_setfield(L, r, key);
    }
    /// The error unwinds the stack.
    pub fn discard(_: On, _: c_int) void {}
    pub fn newObject(L: On, o: Object) c_int {
        const at: *Object = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(Object), 0).?));
        at.* = o;
        pushMeta(L, o.type);
        _ = c.lua_setmetatable(L, -2);
        return top(L);
    }
    pub fn fromHeld(L: On, ref: c_int) c_int {
        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, ref);
        return top(L);
    }
    pub fn view(L: On, v: script.View) c_int {
        game.pushView(L, v);
        return top(L);
    }
    /// It's on top.
    pub fn ret(_: On, v: ?c_int) c_int {
        return @intFromBool(v != null);
    }

    pub fn arg(_: On, first: c_int, i: usize) c_int {
        return first + @as(c_int, @intCast(i));
    }
    pub fn isNil(L: On, at: c_int) bool {
        return c.lua_type(L, at) <= c.LUA_TNIL;
    }
    pub fn isBoolean(L: On, at: c_int) bool {
        return c.lua_type(L, at) == c.LUA_TBOOLEAN;
    }
    pub fn isString(L: On, at: c_int) bool {
        return c.lua_type(L, at) == c.LUA_TSTRING;
    }
    pub fn truthy(L: On, at: c_int) bool {
        return c.lua_toboolean(L, at) != 0;
    }
    pub fn toInt(L: On, at: c_int) ?i64 {
        if (c.lua_type(L, at) != c.LUA_TNUMBER) return null;
        var ok: c_int = 0;
        const v = c.lua_tointegerx(L, at, &ok);
        return if (ok != 0) v else null;
    }
    pub fn toFloat(L: On, at: c_int) ?f64 {
        return if (c.lua_type(L, at) == c.LUA_TNUMBER) c.lua_tonumberx(L, at, null) else null;
    }
    /// A string's or number's, copied to `a`.
    pub fn toText(L: On, at: c_int, a: std.mem.Allocator) error{OutOfMemory}!?[:0]const u8 {
        const kind = c.lua_type(L, at);
        if (kind != c.LUA_TSTRING and kind != c.LUA_TNUMBER) return null;
        // A copy, as a number's turned into text where it is
        c.lua_pushvalue(L, at);
        defer c.lua_settop(L, -2);
        return try a.dupeSentinel(u8, textAt(L, -1), 0);
    }
    pub fn toBytes(L: On, at: c_int, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        return toText(L, at, a);
    }
    pub fn isList(L: On, at: c_int) bool {
        return c.lua_type(L, at) == c.LUA_TTABLE;
    }
    pub fn isRecord(L: On, at: c_int) bool {
        return c.lua_type(L, at) == c.LUA_TTABLE;
    }
    pub fn isCallable(L: On, at: c_int) bool {
        return c.lua_type(L, at) == c.LUA_TFUNCTION;
    }
    pub fn listLen(L: On, at: c_int) usize {
        return @intCast(c.lua_rawlen(L, at));
    }
    pub fn listGet(L: On, at: c_int, i: usize) c_int {
        _ = c.lua_rawgeti(L, at, @intCast(i + 1));
        return top(L);
    }
    pub fn recordGet(L: On, at: c_int, key: [*:0]const u8) c_int {
        field(L, at, key);
        return top(L);
    }
    /// Pops the last value made.
    pub fn drop(L: On, _: c_int) void {
        c.lua_settop(L, -2);
    }
    pub fn objectAt(L: On, at: c_int) ?*Object {
        const p = c.lua_touserdata(L, at) orelse return null;
        if (c.lua_getmetatable(L, at) == 0) return null;
        const marked = c.lua_rawgetp(L, -1, &object_mark) != c.LUA_TNIL;
        c.lua_settop(L, -3);
        return if (marked) @ptrCast(@alignCast(p)) else null;
    }
    pub fn typeName(L: On, at: c_int) []const u8 {
        if (objectAt(L, at)) |o| return Engine.extra(L).*.core.objectName(o);
        return std.mem.span(c.lua_typename(L, c.lua_type(L, at)));
    }
    pub fn identity(L: On, at: c_int) usize {
        return @intFromPtr(c.lua_topointer(L, at));
    }
    pub fn hold(L: On, at: c_int) error{OutOfMemory}!c_int {
        c.lua_pushvalue(L, at);
        return c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    }
    pub fn unhold(core: *Core, ref: c_int) void {
        c.luaL_unref(Engine.of(core).maker, c.LUA_REGISTRYINDEX, ref);
    }
};

pub const S = script.Script(Lang);
pub const Core = S.Core;
pub const Call = S.Call;

/// In each object's metatable, by address.
const object_mark: u8 = 0;

pub fn upvalue(i: c_int) c_int {
    return c.LUA_REGISTRYINDEX - i;
}

/// The string at `at`.
pub fn textAt(L: State, at: c_int) []const u8 {
    var len: usize = 0;
    const p = c.lua_tolstring(L, at, &len) orelse return "";
    return p[0..len];
}

/// The top of the stack as text, for an error.
pub fn topText(L: State) []const u8 {
    return if (c.lua_type(L, -1) == c.LUA_TSTRING) textAt(L, -1) else "an error with no text";
}

/// Pushes `key` of table `at`, or nil if that fails. Uses a protected call, as metatables can throw.
pub fn field(L: State, at: c_int, key: [*:0]const u8) void {
    const abs = c.lua_absindex(L, at);
    c.luaL_checkstack(L, 8, null);
    if (c.lua_getmetatable(L, abs) == 0) {
        _ = c.lua_getfield(L, abs, key);
        return;
    }
    c.lua_settop(L, -2);
    c.lua_pushcclosure(L, getField, 0);
    c.lua_pushvalue(L, abs);
    _ = c.lua_pushstring(L, key);
    if (c.lua_pcallk(L, 2, 1, 0, 0, null) == c.LUA_OK) return;
    c.lua_settop(L, -2);
    c.lua_pushnil(L);
}

fn getField(state: ?*c.lua_State) callconv(.c) c_int {
    _ = c.lua_gettable(state.?, 1);
    return 1;
}

/// A message handler: the error as text, with its stack. One by name is held for `thrownError`.
pub fn traced(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    if (isError(L, 1)) {
        c.lua_pushvalue(L, 1);
        c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &thrown_mark);
    }
    c.lua_pushcclosure(L, describe, 0);
    c.lua_pushvalue(L, 1);
    c.lua_callk(L, 1, 1, 0, null);
    c.luaL_traceback(L, L, c.lua_tolstring(L, -1, null), 1);
    return 1;
}

/// The error at 1 as text. One by name thrown by Lua's own code has no `__tostring`.
pub fn describe(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    if (isError(L, 1) and c.luaL_getmetafield(L, 1, "__tostring") == c.LUA_TNIL) return errorText(L);
    _ = c.luaL_tolstring(L, 1, null);
    return 1;
}

/// `source` as a function on top, named `file` in errors, or why not.
pub fn compile(L: State, file: []const u8, source: []const u8) bool {
    _ = c.lua_pushlstring(L, "@", 1);
    _ = c.lua_pushlstring(L, file.ptr, file.len);
    c.lua_concat(L, 2);
    const status = c.luaL_loadbufferx(L, source.ptr, source.len, c.lua_tolstring(L, -1, null), "t");
    c.lua_rotate(L, -2, 1);
    c.lua_settop(L, -2);
    return status == c.LUA_OK;
}

/// `wraith`, each namespace the script sees, `print` and `require`.
pub fn install(L: State, e: *Engine) void {
    const core = &e.core;
    game.install(L, core);
    hooks.install(L);
    _ = core.api(L, &core.life);
    c.lua_setglobal(L, "wraith");
    c.lua_pushcclosure(L, print, 0);
    c.lua_setglobal(L, "print");
    c.lua_createtable(L, 0, 1);
    c.lua_pushcclosure(L, errorText, 0);
    c.lua_setfield(L, -2, "__tostring");
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &error_mark);
    runs.install(L);
    require.push(L, e.source.file());
    c.lua_setglobal(L, "require");
}

/// Runs `run(cx, args...)` in its own call, and raises its errors after freeing its memory.
pub fn guarded(L: State, comptime run: anytype, args: anytype) c_int {
    const core = &Engine.extra(L).*.core;
    c.luaL_checkstack(L, 16, null);
    var cx = core.begin(L) catch return c.luaL_error(L, "out of memory");
    const given = @call(.auto, run, .{&cx} ++ args) catch |err| {
        if (err == error.Raise) if (cx.raised) |r| {
            pushError(L, r);
            core.end(&cx);
            return c.lua_error(L);
        };
        const text = if (err == error.Raise) cx.message else "out of memory";
        c.luaL_where(L, 1);
        _ = c.lua_pushlstring(L, text.ptr, text.len);
        c.lua_concat(L, 2);
        core.end(&cx);
        // We have nothing left to clean up when it unwinds
        return c.lua_error(L);
    };
    core.end(&cx);
    return if (given == runs.yielding) runs.yieldNow(L) else given;
}

/// Raises that its task was cancelled.
pub fn cancel(L: State) c_int {
    pushError(L, .{ .in = "its task", .err = script.cancelled, .said = "" });
    return c.lua_error(L);
}

pub fn isCancelled(L: State, at: c_int) bool {
    if (!isError(L, at)) return false;
    _ = c.lua_getfield(L, at, "error");
    defer c.lua_settop(L, -2);
    return std.mem.eql(u8, textAt(L, -1), script.cancelled);
}

/// An error of a set as Lua has it: `{ error = "NotFound", message = "no apple", where = "main.lua:3: Example.find" }`.
/// `message` is the error's name if it has no explanation.
fn pushError(L: State, r: script.Raised) void {
    c.lua_createtable(L, 0, 3);
    _ = c.lua_pushlstring(L, r.err.ptr, r.err.len);
    c.lua_setfield(L, -2, "error");
    const said = if (r.said.len > 0) r.said else r.err;
    _ = c.lua_pushlstring(L, said.ptr, said.len);
    c.lua_setfield(L, -2, "message");
    c.luaL_where(L, 1);
    _ = c.lua_pushlstring(L, r.in.ptr, r.in.len);
    c.lua_concat(L, 2);
    c.lua_setfield(L, -2, "where");
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &error_mark);
    _ = c.lua_setmetatable(L, -2);
}

/// Marks the metatable of errors, and holds the last one thrown in a call from native code.
var error_mark: u8 = 0;
var thrown_mark: u8 = 0;

/// `where: error: message`, as Lua's own errors read.
fn errorText(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    _ = c.lua_getfield(L, 1, "where");
    _ = c.lua_getfield(L, 1, "error");
    _ = c.lua_getfield(L, 1, "message");
    const same = c.lua_rawequal(L, -1, -2) != 0;
    if (same) c.lua_settop(L, -2);
    var pieces: c_int = 0;
    const top = c.lua_gettop(L);
    var i: c_int = 2;
    while (i <= top) : (i += 1) {
        if (c.lua_type(L, i) != c.LUA_TSTRING) continue;
        if (pieces > 0) _ = c.lua_pushstring(L, ": ");
        c.lua_pushvalue(L, i);
        pieces += 1;
    }
    c.lua_concat(L, @max(0, 2 * pieces - 1));
    return 1;
}

/// Whether the value at `at` is an error by name: a table with a text `error`.
fn isError(L: State, at: c_int) bool {
    if (c.lua_type(L, at) != c.LUA_TTABLE) return false;
    defer c.lua_settop(L, -2);
    return c.lua_getfield(L, at, "error") == c.LUA_TSTRING;
}

/// The error by name thrown since `forgetThrown`, with what it says, in `a`.
pub fn thrownError(L: State, a: std.mem.Allocator) ?script.Named {
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &thrown_mark);
    defer c.lua_settop(L, -2);
    return namedError(L, -1, a);
}

/// The error by name at `at`, with what it says, in `a`.
pub fn namedError(L: State, at: c_int, a: std.mem.Allocator) ?script.Named {
    if (!isError(L, at)) return null;
    const abs = c.lua_absindex(L, at);
    defer c.lua_settop(L, -3);
    _ = c.lua_getfield(L, abs, "error");
    _ = c.lua_getfield(L, abs, "message");
    const name = a.dupe(u8, textAt(L, -2)) catch return null;
    const said = if (c.lua_type(L, -1) == c.LUA_TSTRING and c.lua_rawequal(L, -1, -2) == 0) a.dupe(u8, textAt(L, -1)) catch return null else "";
    return .{ .name = name, .said = said };
}

pub fn forgetThrown(L: State) void {
    c.lua_pushnil(L);
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &thrown_mark);
}

/// The metatable for objects of `t`, with a trait's functions, made once.
fn pushMeta(L: State, t: Object.Type) void {
    const core = &Engine.extra(L).*.core;
    const key: *const anyopaque = switch (t) {
        .trait => |d| core.unit.decl(d),
        .function => &object_mark,
    };
    if (c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, key) != c.LUA_TNIL) return;
    c.lua_settop(L, -2);
    c.lua_createtable(L, 0, 6);
    c.lua_pushboolean(L, 1);
    c.lua_rawsetp(L, -2, &object_mark);
    const functions = [_]struct { [*:0]const u8, c.lua_CFunction }{ .{ "__gc", collect }, .{ "__tostring", toString }, .{ "__eq", equal }, .{ "__call", callFunction } };
    for (functions[0..if (t == .function) 4 else 3]) |f| {
        c.lua_pushcclosure(L, f[1], 0);
        c.lua_setfield(L, -2, f[0]);
    }
    if (t == .trait) {
        pushMethods(L, core, t.trait);
        const drops = c.lua_getfield(L, -1, "drop") == c.LUA_TFUNCTION;
        c.lua_settop(L, -2);
        c.lua_setfield(L, -2, "__index");
        if (drops) {
            c.lua_pushcclosure(L, close, 0);
            c.lua_setfield(L, -2, "__close");
        }
    }
    c.lua_pushvalue(L, -1);
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, key);
}

fn pushMethods(L: State, core: *Core, d: script.DeclId) void {
    const a = core.arena.allocator();
    const methods = script.methodsOf(a, core.unit, d, core.variant) catch &.{};
    c.lua_createtable(L, 0, @intCast(methods.len));
    // Its own last, over its bases'
    var i = methods.len;
    while (i > 0) {
        i -= 1;
        const called = Lang.methodName(core, methods[i]) orelse continue;
        _ = c.lua_pushlstring(L, called.ptr, called.len);
        c.lua_pushlightuserdata(L, @constCast(&methods[i]));
        c.lua_pushinteger(L, @backingInt(d));
        c.lua_pushcclosure(L, callMethod, 2);
        c.lua_rawset(L, -3);
    }
    const name = core.unit.decl(d).name;
    if (std.mem.eql(u8, name, "Wraith.Hooks")) hooks.addExtras(L);
    if (std.mem.eql(u8, name, "Wraith.Api")) {
        c.lua_pushcclosure(L, runs.async, 0);
        c.lua_setfield(L, -2, "async");
    }
}

/// `local x <close>` drops it as it goes out of scope.
fn close(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    _ = c.lua_getfield(L, 1, "drop");
    c.lua_pushvalue(L, 1);
    c.lua_callk(L, 1, 0, 0, null);
    return 0;
}

fn self(L: State) *Object {
    return Lang.objectAt(L, 1).?;
}

fn toString(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return @intFromBool(Lang.text(L, Engine.extra(L).*.core.objectName(self(L))) > 0);
}

fn collect(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    Core.collected(self(L));
    return 0;
}

fn equal(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const x = Lang.objectAt(L, 1);
    const y = Lang.objectAt(L, 2);
    _ = Lang.boolean(L, x != null and y != null and std.mem.eql(usize, &x.?.pair, &y.?.pair));
    return 1;
}

/// `object:name(...)`.
fn callMethod(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const m: *const script.Method = @ptrCast(@alignCast(c.lua_touserdata(L, upvalue(1)).?));
    const d: script.DeclId = @fromBackingInt(@intCast(c.lua_tointegerx(L, upvalue(2), null)));
    return guarded(L, struct {
        fn run(cx: *Call, method: *const script.Method, trait: script.DeclId) Fail!c_int {
            const o = Lang.objectAt(cx.on, 1);
            if (o == null or o.?.type != .trait or o.?.type.trait != trait) return cx.fail("call {s} with ':'", .{method.method.name});
            return S.callObject(cx, o.?, method.*, 2);
        }
    }.run, .{ m, d });
}

/// `f(...)` for a function of Wraith's or another plugin's.
fn callFunction(state: ?*c.lua_State) callconv(.c) c_int {
    return guarded(state.?, struct {
        fn run(cx: *Call) Fail!c_int {
            return S.callObject(cx, self(cx.on), null, 2);
        }
    }.run, .{});
}

/// Its arguments to the log, as info.
fn print(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const n = c.lua_gettop(L);
    c.luaL_checkstack(L, n * 2 + 2, null);
    var i: c_int = 1;
    while (i <= n) : (i += 1) {
        if (i > 1) _ = c.lua_pushstring(L, "\t");
        _ = c.luaL_tolstring(L, i, null);
    }
    c.lua_concat(L, @max(0, 2 * n - 1));
    Engine.extra(L).*.core.log(.info, textAt(L, -1));
    return 0;
}
