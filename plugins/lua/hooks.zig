//! Hooks in Lua: `wraith:hooks():hook(Game.spawn, function(n) ... end)` and `hookAt(address, Game.spawn, handler, options)`.
//! A hook has `original(...)`, `enable()`, `disable()` and `remove()`.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");

const Call = values.Call;
const Fail = script.Fail;
const H = values.S.Hooks;
const State = *c.lua_State;

const meta = "wraith.hook";
const Ref = struct { hk: *H.Hooked };
const Method = enum { original, enable, disable, remove };

pub fn install(L: State) void {
    _ = c.luaL_newmetatable(L, meta);
    c.lua_createtable(L, 0, 4);
    for (std.enums.values(Method)) |m| {
        c.lua_pushinteger(L, @backingInt(m));
        c.lua_pushcclosure(L, method, 1);
        c.lua_setfield(L, -2, @tagName(m));
    }
    // Each hook's `original` is its own, so it's called with `.`
    c.lua_pushcclosure(L, index, 1);
    c.lua_setfield(L, -2, "__index");
    c.lua_settop(L, -2);
}

/// `wraith:hooks()`'s own for scripts, into the table of methods on top.
pub fn addExtras(L: State) void {
    for (std.enums.values(H.Extra)) |e| {
        c.lua_pushinteger(L, @backingInt(e));
        c.lua_pushcclosure(L, addHook, 1);
        c.lua_setfield(L, -2, @tagName(e));
    }
}

pub fn hookObject(L: State, hk: *H.Hooked) c_int {
    const r: *Ref = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(Ref), 0).?));
    r.* = .{ .hk = hk };
    _ = c.luaL_setmetatable(L, meta);
    return c.lua_gettop(L);
}

/// The names of the function at `at`'s parameters.
pub fn paramNames(cx: *Call, at: c_int) Fail![]const []const u8 {
    const L = cx.on;
    var out: std.ArrayList([]const u8) = .empty;
    c.lua_pushvalue(L, at);
    defer c.lua_settop(L, -2);
    var i: c_int = 1;
    while (c.lua_getlocal(L, null, i)) |n| : (i += 1) try out.append(cx.scratch, try cx.scratch.dupe(u8, std.mem.span(n)));
    return out.items;
}

/// `hooks:hook(target, handler, options)` or `hooks:hookAt(address, target, handler, options)`.
fn addHook(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const e: H.Extra = @fromBackingInt(@intCast(c.lua_tointegerx(L, values.upvalue(1), null)));
    return values.guarded(L, struct {
        fn run(cx: *Call, extra: H.Extra) Fail!c_int {
            const self = values.Lang.objectAt(cx.on, 1);
            const hk = try switch (extra) {
                .hook => H.add(cx, self, 2, null, 3, 4),
                .hookAt => H.add(cx, self, 3, 2, 4, 5),
            };
            _ = hookObject(cx.on, hk);
            return 1;
        }
    }.run, .{e});
}

fn index(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const r: *Ref = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, meta)));
    var len: usize = 0;
    if (c.lua_type(L, 2) == c.LUA_TSTRING) {
        const key = c.lua_tolstring(L, 2, &len)[0..len];
        if (std.mem.eql(u8, key, "original")) {
            c.lua_pushlightuserdata(L, r.hk);
            c.lua_pushcclosure(L, original, 1);
            return 1;
        }
    }
    c.lua_pushvalue(L, 2);
    _ = c.lua_rawget(L, values.upvalue(1));
    return 1;
}

fn method(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const r: *Ref = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, meta)));
    const which: Method = @fromBackingInt(@intCast(c.lua_tointegerx(L, values.upvalue(1), null)));
    return values.guarded(L, struct {
        fn run(cx: *Call, hk: *H.Hooked, m: Method) Fail!c_int {
            switch (m) {
                .original => unreachable,
                .enable => H.enable(hk, true),
                .disable => H.enable(hk, false),
                .remove => H.remove(cx, hk),
            }
            return 0;
        }
    }.run, .{ r.hk, which });
}

fn original(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const hk: *H.Hooked = @ptrCast(@alignCast(c.lua_touserdata(L, values.upvalue(1))));
    // `hook:original(...)` is the same
    const first: c_int = if (c.luaL_testudata(L, 1, meta) != null) 2 else 1;
    return values.guarded(L, H.callOriginal, .{ hk, first });
}
