//! `require(name)`: `./x` runs `x.lua` beside the file, a plain id runs that plugin's `lib.lua`. Each runs once per script, and its result is reused.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const Call = values.Call;
const Fail = script.Fail;
const Required = script.Required;
const State = *c.lua_State;

/// What each gave, in the registry, by key.
const modules = "wraith.modules";

/// A `require` for code in `from`, on top.
pub fn push(L: State, from: Required) void {
    _ = c.lua_pushlstring(L, from.plugin.ptr, from.plugin.len);
    _ = c.lua_pushlstring(L, from.path.ptr, from.path.len);
    c.lua_pushcclosure(L, require, 2);
}

fn require(state: ?*c.lua_State) callconv(.c) c_int {
    return values.guarded(state.?, load, .{});
}

fn load(cx: *Call) Fail!c_int {
    const L = cx.on;
    const core = cx.core;
    const e = Engine.of(core);
    const a = cx.scratch;
    if (c.lua_type(L, 1) != c.LUA_TSTRING) return cx.fail("require takes a name, like \"./util\" or \"example.library\"", .{});
    const from: Required = .{ .plugin = values.textAt(L, values.upvalue(1)), .path = values.textAt(L, values.upvalue(2)) };
    const r = try Required.of(a, from, values.textAt(L, 1), ".lua");
    const key = try r.key(a);
    _ = c.luaL_getsubtable(L, c.LUA_REGISTRYINDEX, modules);
    const loaded = c.lua_gettop(L);
    _ = c.lua_pushstring(L, key.ptr);
    if (c.lua_rawget(L, loaded) != c.LUA_TNIL) return 1;

    if (core.requiring.contains(key)) return cx.fail("{s} requires itself", .{key});
    try core.requiring.put(core.gpa, key, {});
    defer _ = core.requiring.remove(key);
    const blob = e.source.read(.from(r.plugin), .from(r.path)).get() catch |err| return cx.fail("{s}: {s}", .{ key, try script.whyOf(a, core.runtime, err) });
    defer blob.owner.drop();
    c.lua_pushcclosure(L, values.traced, 0);
    const handler = c.lua_gettop(L);
    if (!values.compile(L, key, blob.bytes.slice())) return cx.fail("{s}", .{values.topText(L)});
    // Its own `require` over the global one
    c.lua_createtable(L, 0, 1);
    push(L, r);
    c.lua_setfield(L, -2, "require");
    c.lua_createtable(L, 0, 2);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    c.lua_pushvalue(L, -1);
    c.lua_setfield(L, -3, "__index");
    c.lua_setfield(L, -2, "__newindex");
    _ = c.lua_setmetatable(L, -2);
    _ = c.lua_setupvalue(L, -2, 1);
    if (c.lua_pcallk(L, 0, 1, handler, 0, null) != c.LUA_OK) return cx.fail("{s}", .{values.topText(L)});
    if (c.lua_type(L, -1) == c.LUA_TNIL) c.lua_pushboolean(L, 1);
    _ = c.lua_pushstring(L, key.ptr);
    c.lua_pushvalue(L, -2);
    c.lua_rawset(L, loaded);
    return 1;
}
