//! A `.wrs`'s Lua. Each part has its own environment inside its parent's, so it sees its parent's globals.
//! `data` has the statics in scope, and functions are called by name. A hook's code has `original`.
//! `start` runs after its code, `tick` before each game tick, `changed` as a value changes and `stop` when the part stops. Each part has its own `wraith`, so what it makes goes with it.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const game = @import("game.zig");

const State = *c.lua_State;
const Call = values.Call;
const Fail = script.Fail;
const Parts = values.S.Parts;
const H = values.S.Hooks;

pub const Writer = struct {
    unit: *const script.Unit,

    /// The functions it calls that it doesn't write, which its environment has.
    names: []const []const u8,

    pub const tail = "\nend";
    pub const after_block = " ";

    /// What it ends with can be a `return`, so the code's in a block.
    pub fn head(_: Writer, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("local __hook,__made=... do ");
    }

    pub fn open(how: Writer, w: *std.Io.Writer, f: script.PartFunction) std.Io.Writer.Error!void {
        if (f.is_hook) try w.print("__hook(\"{s}\",function(hook", .{f.name}) else try w.print("function {s}(", .{f.name});
        const params = f.signature.params;
        for (params, 0..) |p, i| {
            if (i > 0 or f.is_hook) try w.writeByte(',');
            try w.writeAll(p.name);
        }
        try w.writeAll(if (f.is_hook) ") local original=hook.original " else ") ");
        for (params) |p| if (p.default) |v| {
            try w.print("if {s}==nil then {s}=", .{ p.name, p.name });
            if (!try script.literal(w, how.unit, p.type, v)) try w.writeAll("nil");
            try w.writeAll(" end ");
        };
    }

    pub fn close(_: Writer, w: *std.Io.Writer, f: script.PartFunction) std.Io.Writer.Error!void {
        if (f.is_hook) try w.writeAll(" end) ") else try w.print(" end __made(\"{s}\",{s}) ", .{ f.name, f.name });
    }
};

/// Its environment, held.
pub fn new(cx: *Call, part: u32) Fail!c_int {
    const L = cx.on;
    c.luaL_checkstack(L, 16, null);
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    c.lua_createtable(L, 0, 8);
    const env = c.lua_gettop(L);
    // What it doesn't have is its parent's, or everyone's
    c.lua_createtable(L, 0, 1);
    if (Parts.parentOf(cx.core, part)) |p| _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, p) else _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    c.lua_setfield(L, -2, "__index");
    _ = c.lua_setmetatable(L, env);
    _ = cx.core.api(L, cx.life);
    c.lua_setfield(L, env, "wraith");
    game.pushData(L, part);
    c.lua_setfield(L, env, "data");
    for (try Parts.callable(cx, part)) |d| {
        const name = try cx.scratch.dupeSentinel(u8, script.lastName(cx.core.unit.decl(d).name), 0);
        _ = game.pushPart(L, .{ .function = d });
        c.lua_setfield(L, env, name);
    }
    // For what hands over its functions
    c.lua_pushinteger(L, part);
    c.lua_rawsetp(L, env, part_key);
    return values.Lang.hold(L, env);
}

/// In an environment, by address: its part, and what `tick` runs on.
const keys = [2]u8{ 0, 0 };
const part_key = &keys[0];
const ticking_key = &keys[1];

/// Runs `text`, from `Writer`, in `held`.
pub fn run(cx: *Call, held: c_int, _: ?c_int, file: []const u8, text: []const u8) Fail!void {
    const L = cx.on;
    c.luaL_checkstack(L, 16, null);
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    c.lua_pushcclosure(L, values.traced, 0);
    if (!values.compile(L, file, text)) return raised(cx);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, held);
    const env = c.lua_gettop(L);
    c.lua_pushvalue(L, env);
    _ = c.lua_setupvalue(L, env - 1, 1);
    for ([_]c.lua_Integer{ 1, 0 }) |is_hook| {
        _ = c.lua_rawgetp(L, env, part_key);
        c.lua_pushinteger(L, is_hook);
        c.lua_pushcclosure(L, give, 2);
    }
    // The function under its arguments
    c.lua_rotate(L, env, -1);
    c.lua_settop(L, -2);
    if (c.lua_pcallk(L, 2, 0, top + 1, 0, null) != c.LUA_OK) return raised(cx);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, held);
    if (!callOwn(L, top + 1, top + 2, "start") or !startTicking(L, top + 1, top + 2)) return raised(cx);
}

/// `__hook(name, function)` and `__made(name, function)`.
fn give(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const part: u32 = @intCast(c.lua_tointegerx(L, values.upvalue(1), null));
    const is_hook = c.lua_tointegerx(L, values.upvalue(2), null) == 1;
    return values.guarded(L, struct {
        fn do(cx: *Call, in: u32, hooks: bool) Fail!c_int {
            const name = values.textAt(cx.on, 1);
            try (if (hooks) H.hookPart(cx, in, name, 2) else H.make(cx, in, name, 2));
            return 0;
        }
    }.do, .{ part, is_hook });
}

const ticker =
    \\local tick, wraith = ...
    \\local on
    \\on = wraith:phases():before(Wraith.Update, function()
    \\  local ok, e = pcall(tick)
    \\  if ok then return end
    \\  print("tick failed, so it's stopped: " .. tostring(e))
    \\  if on then on:drop() end
    \\  on = nil
    \\end)
    \\return function()
    \\  if on then on:drop() end
    \\  on = nil
    \\end
;

/// Runs the `tick` of the environment at `env` each tick, if it has one, with `traced` at that index. On failure returns false with the error on the stack.
pub fn startTicking(L: State, traced: c_int, env: c_int) bool {
    if (!pushOwn(L, env, "tick")) return true;
    if (!values.compile(L, "tick", ticker)) return false;
    c.lua_rotate(L, -2, 1);
    _ = c.lua_getfield(L, env, "wraith");
    if (c.lua_pcallk(L, 2, 1, traced, 0, null) != c.LUA_OK) return false;
    c.lua_rawsetp(L, env, ticking_key);
    return true;
}

pub fn stopTicking(L: State, traced: c_int, env: c_int) void {
    const top = c.lua_gettop(L);
    if (c.lua_rawgetp(L, env, ticking_key) == c.LUA_TFUNCTION) _ = c.lua_pcallk(L, 0, 0, traced, 0, null);
    c.lua_settop(L, top);
}

pub fn changed(cx: *Call, held: c_int, _: ?c_int) Fail!void {
    const L = cx.on;
    c.luaL_checkstack(L, 16, null);
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    c.lua_pushcclosure(L, values.traced, 0);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, held);
    if (!callOwn(L, top + 1, top + 2, "changed")) return raised(cx);
}

/// Calls `stop`, whatever ticking returned.
pub fn end(cx: *Call, held: c_int, _: ?c_int) Fail!void {
    const L = cx.on;
    c.luaL_checkstack(L, 16, null);
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    c.lua_pushcclosure(L, values.traced, 0);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, held);
    stopTicking(L, top + 1, top + 2);
    if (!callOwn(L, top + 1, top + 2, "stop")) return raised(cx);
}

/// Calls the environment's own `name`, if it has one, with `traced` at that index. On failure returns false with the error on the stack.
pub fn callOwn(L: State, traced: c_int, env: c_int, name: [*:0]const u8) bool {
    return !pushOwn(L, env, name) or c.lua_pcallk(L, 0, 0, traced, 0, null) == c.LUA_OK;
}

/// The function `name` from the environment at `env` itself, not from one around it.
fn pushOwn(L: State, env: c_int, name: [*:0]const u8) bool {
    _ = c.lua_pushstring(L, name);
    if (c.lua_rawget(L, env) == c.LUA_TFUNCTION) return true;
    c.lua_settop(L, -2);
    return false;
}

fn raised(cx: *Call) Fail {
    return cx.fail("{s}", .{values.topText(cx.on)});
}
