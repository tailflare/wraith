//! Code typed for a script: runs it as an expression if it can, and looks into Lua values.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const Engine = @import("Engine.zig");
const game = @import("game.zig");
const values = @import("values.zig");

const Call = values.Call;
const Core = values.Core;
const Fail = script.Fail;
const Known = values.S.Names.Known;
const State = *c.lua_State;

pub const separators = ".:";
pub const method_separator = ":";
pub const keywords: []const []const u8 = &.{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "global", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" };

/// A table's are in no order.
pub const unordered = true;

const name = "console";

pub fn evaluate(cx: *Call, code: []const u8) Fail!script.Outcome(c_int) {
    const L = cx.on;
    c.lua_pushcclosure(L, values.traced, 0);
    const handler = c.lua_gettop(L);
    if (!values.compile(L, name, try asValue(cx.scratch, code))) {
        c.lua_settop(L, handler);
        if (!values.compile(L, name, code)) return .{ .raised = values.topText(L) };
    }
    if (c.lua_pcallk(L, 0, c.LUA_MULTRET, handler, 0, null) != c.LUA_OK) return .{ .raised = values.topText(L) };
    const gave = try cx.scratch.alloc(c_int, @intCast(c.lua_gettop(L) - handler));
    for (gave, 1..) |*at, i| at.* = handler + @as(c_int, @intCast(i));
    return .{ .gave = gave };
}

fn asValue(a: std.mem.Allocator, code: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(a, u8, &.{ "return ", code });
}

/// Uses its own state, so it never waits for running code.
pub fn isComplete(core: *Core, code: []const u8) bool {
    const given = asValue(core.gpa, code) catch return true;
    defer core.gpa.free(given);
    const L = c.lua_newstate(Engine.alloc, Engine.of(core), 0) orelse return true;
    defer c.lua_close(L);
    var ends_early = false;
    for ([_][]const u8{ code, given }) |each| {
        if (values.compile(L, name, each)) return true;
        ends_early = ends_early or std.mem.endsWith(u8, values.topText(L), "near <eof>");
        c.lua_settop(L, 0);
    }
    return !ends_early;
}

pub fn knownOf(L: State, at: c_int) ?Known {
    if (values.Lang.objectAt(L, at)) |o| return if (o.type == .trait) .{ .trait = o.type.trait } else null;
    return game.knownAt(L, at);
}

/// What `G` found, pushed.
pub fn partOf(L: State, part: values.S.Game.Part) c_int {
    _ = game.pushPart(L, part);
    return c.lua_gettop(L);
}

pub fn hasMore(L: State, at: c_int) bool {
    if (c.lua_type(L, at) != c.LUA_TTABLE) return false;
    c.lua_pushnil(L);
    if (c.lua_next(L, at) == 0) return false;
    c.lua_settop(L, -3);
    return true;
}

/// As `tostring` gives it, or what that raised. Text is quoted.
pub fn described(cx: *Call, at: c_int) Fail![]const u8 {
    const L = cx.on;
    if (c.lua_type(L, at) == c.LUA_TSTRING) return script.quoted(cx.scratch, values.textAt(L, at));
    c.luaL_checkstack(L, 8, null);
    c.lua_pushcclosure(L, toText, 0);
    c.lua_pushvalue(L, at);
    defer c.lua_settop(L, -2);
    const ok = c.lua_pcallk(L, 1, 1, 0, 0, null) == c.LUA_OK;
    const text = values.topText(L);
    return if (ok) cx.scratch.dupe(u8, text) else std.fmt.allocPrint(cx.scratch, "<{s}>", .{text});
}

fn toText(state: ?*c.lua_State) callconv(.c) c_int {
    _ = c.luaL_tolstring(state.?, 1, null);
    return 1;
}

/// Each field of the table at `at`, by `to.add`.
pub fn eachIn(cx: *Call, at: c_int, to: anytype) Fail!void {
    const L = cx.on;
    if (c.lua_type(L, at) != c.LUA_TTABLE) return;
    c.luaL_checkstack(L, 8, null);
    // Listed first, as a `__tostring` could change the table
    c.lua_createtable(L, 0, 0);
    const list = c.lua_gettop(L);
    defer c.lua_settop(L, list - 1);
    var keys: std.ArrayList([]const u8) = .empty;
    c.lua_pushnil(L);
    while (c.lua_next(L, at) != 0) {
        c.lua_rawseti(L, list, @intCast(keys.items.len + 1));
        try keys.append(cx.scratch, try keyText(cx, c.lua_gettop(L)));
    }
    for (keys.items, 1..) |key, i| {
        _ = c.lua_rawgeti(L, list, @intCast(i));
        defer c.lua_settop(L, list);
        try to.add(key, c.lua_gettop(L));
    }
}

/// A name as it is, or anything else in brackets. Doesn't change the key.
fn keyText(cx: *Call, at: c_int) Fail![]const u8 {
    const L = cx.on;
    const a = cx.scratch;
    switch (c.lua_type(L, at)) {
        c.LUA_TSTRING => {
            const text = values.textAt(L, at);
            return if (isName(text)) a.dupe(u8, text) else std.fmt.allocPrint(a, "[{s}]", .{try script.quoted(a, text)});
        },
        c.LUA_TNUMBER, c.LUA_TBOOLEAN => {
            c.lua_pushvalue(L, at);
            defer c.lua_settop(L, -2);
            _ = c.luaL_tolstring(L, -1, null);
            defer c.lua_settop(L, -2);
            return std.fmt.allocPrint(a, "[{s}]", .{values.textAt(L, -1)});
        },
        else => return std.fmt.allocPrint(a, "[{s} 0x{x}]", .{ values.Lang.typeName(L, at), @intFromPtr(c.lua_topointer(L, at)) }),
    }
}

fn isName(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') return false;
    return true;
}

pub fn global(L: State) c_int {
    c.luaL_checkstack(L, 16, null);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    return c.lua_gettop(L);
}

/// `next`, where `at` was under it.
pub fn replaced(L: State, at: c_int, _: c_int) c_int {
    c.lua_copy(L, -1, at);
    c.lua_settop(L, at);
    return at;
}

/// Field `key` of the table at `at`, or of its class, with none of its metamethods run.
pub fn rawIn(cx: *Call, at: c_int, key: []const u8) Fail!?c_int {
    const L = cx.on;
    if (c.lua_type(L, at) != c.LUA_TTABLE) return null;
    _ = c.lua_pushlstring(L, key.ptr, key.len);
    if (c.lua_rawget(L, at) != c.LUA_TNIL) return c.lua_gettop(L);
    c.lua_settop(L, at);
    if (!pushClass(L, at)) return null;
    _ = c.lua_pushlstring(L, key.ptr, key.len);
    if (c.lua_rawget(L, -2) != c.LUA_TNIL) return c.lua_gettop(L);
    c.lua_settop(L, at);
    return null;
}

/// The names in the table at `at` and its class, only its functions' if `methods`.
pub fn namesIn(cx: *Call, at: c_int, methods: bool, names: *std.ArrayList([]const u8)) Fail!void {
    const L = cx.on;
    if (c.lua_type(L, at) != c.LUA_TTABLE) return;
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    try keysOf(cx, at, methods, names);
    if (pushClass(L, at)) try keysOf(cx, c.lua_gettop(L), methods, names);
}

/// The table that the one at `at` inherits from, if there is one.
fn pushClass(L: State, at: c_int) bool {
    const top = c.lua_gettop(L);
    if (c.lua_getmetatable(L, at) != 0) {
        _ = c.lua_pushlstring(L, "__index", 7);
        if (c.lua_rawget(L, -2) == c.LUA_TTABLE) return true;
    }
    c.lua_settop(L, top);
    return false;
}

fn keysOf(cx: *Call, at: c_int, methods: bool, names: *std.ArrayList([]const u8)) Fail!void {
    const L = cx.on;
    c.lua_pushnil(L);
    while (c.lua_next(L, at) != 0) {
        defer c.lua_settop(L, -2);
        if (c.lua_type(L, -2) != c.LUA_TSTRING or (methods and c.lua_type(L, -1) != c.LUA_TFUNCTION)) continue;
        const key = values.textAt(L, -2);
        if (isName(key)) try names.append(cx.scratch, try cx.scratch.dupe(u8, key));
    }
}
