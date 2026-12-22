//! Game code in Lua. Each namespace is a global: `Game.spawn(3)` calls, `Game.count` reads and `Game.count = 2` writes.
//! `Game.Mob.at(address)` views memory as a struct, through Wraith's guarded memory.
//! `Game.addresses.spawn()` gives an address.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const Call = values.Call;
const Fail = script.Fail;
const View = script.View;
const DeclId = script.DeclId;
const G = values.S.Game;
const State = *c.lua_State;

const view_meta = "wraith.view";
const function_meta = "wraith.function";
const space_meta = "wraith.space";
const struct_meta = "wraith.struct";
const addresses_meta = "wraith.addresses";
const data_meta = "wraith.data";

const Declared = struct { d: DeclId };

/// A namespace, or its `addresses`. Its name's the core's.
const Space = struct { name: []const u8 };

/// What a `.wrs`'s part has as `data`.
const Data = struct { part: u32 };

const Field = struct { [*:0]const u8, c.lua_CFunction };

pub fn install(L: State, core: *values.Core) void {
    const metas = [_]struct { [*:0]const u8, []const Field }{
        .{ view_meta, &.{ .{ "__index", viewIndex }, .{ "__newindex", viewSet }, .{ "__eq", viewEqual }, .{ "__tostring", viewString } } },
        .{ function_meta, &.{ .{ "__call", callGame }, .{ "__tostring", declString } } },
        .{ space_meta, &.{ .{ "__index", spaceIndex }, .{ "__newindex", spaceSet }, .{ "__tostring", spaceString } } },
        .{ struct_meta, &.{ .{ "__index", structIndex }, .{ "__tostring", declString } } },
        .{ addresses_meta, &.{.{ "__index", addressIndex }} },
        .{ data_meta, &.{ .{ "__index", dataIndex }, .{ "__newindex", dataSet } } },
    };
    for (metas) |m| {
        _ = c.luaL_newmetatable(L, m[0]);
        for (m[1]) |f| {
            c.lua_pushcclosure(L, f[1], 0);
            c.lua_setfield(L, -2, f[0]);
        }
        c.lua_settop(L, -2);
    }
    for (G.tops(core, core.arena.allocator()) catch &.{}) |name| {
        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
        _ = c.lua_pushlstring(L, name.ptr, name.len);
        new(Space, L, .{ .name = name }, space_meta);
        c.lua_rawset(L, -3);
        c.lua_settop(L, -2);
    }
}

pub fn pushView(L: State, v: View) void {
    new(View, L, v, view_meta);
}

pub fn pushData(L: State, part: u32) void {
    new(Data, L, .{ .part = part }, data_meta);
}

/// The function at `at`, if it's one of the game's.
pub fn functionAt(L: State, at: c_int) ?DeclId {
    const r: *Declared = @ptrCast(@alignCast(c.luaL_testudata(L, at, function_meta) orelse return null));
    return r.d;
}

pub fn viewAt(L: State, at: c_int) ?View {
    const v: *View = @ptrCast(@alignCast(c.luaL_testudata(L, at, view_meta) orelse return null));
    return v.*;
}

pub fn knownAt(L: State, at: c_int) ?values.S.Names.Known {
    if (viewAt(L, at)) |v| return .{ .view = v.type };
    if (c.luaL_testudata(L, at, space_meta)) |p| return .{ .space = @as(*Space, @ptrCast(@alignCast(p))).name };
    if (c.luaL_testudata(L, at, struct_meta)) |p| return .{ .structure = @as(*Declared, @ptrCast(@alignCast(p))).d };
    return null;
}

fn new(comptime T: type, L: State, v: T, meta: [*:0]const u8) void {
    const u: *T = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(T), 0).?));
    u.* = v;
    _ = c.luaL_setmetatable(L, meta);
}

fn self(comptime T: type, L: State, meta: [*:0]const u8) T {
    const p: *T = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, meta)));
    return p.*;
}

/// What `G` found, pushed.
pub fn pushPart(L: State, part: ?G.Part) c_int {
    switch (part orelse return 0) {
        .value => {},
        .function => |d| new(Declared, L, .{ .d = d }, function_meta),
        .structure => |d| new(Declared, L, .{ .d = d }, struct_meta),
        .space => |name| new(Space, L, .{ .name = name }, space_meta),
        .addresses => |name| new(Space, L, .{ .name = name }, addresses_meta),
        .at => |d| {
            c.lua_pushinteger(L, @backingInt(d));
            c.lua_pushcclosure(L, viewOf, 1);
        },
    }
    return 1;
}

/// The name being indexed with, if it's one.
fn keyOf(L: State) ?[]const u8 {
    return if (c.lua_type(L, 2) == c.LUA_TSTRING) values.textAt(L, 2) else null;
}

fn declAt(L: State) DeclId {
    return @fromBackingInt(@intCast(c.lua_tointegerx(L, values.upvalue(1), null)));
}

fn text(L: State, s: []const u8) c_int {
    _ = c.lua_pushlstring(L, s.ptr, s.len);
    return 1;
}

// Namespaces

fn spaceIndex(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const s = self(Space, L, space_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, space: []const u8, key: []const u8) Fail!c_int {
            return pushPart(cx.on, try G.inSpace(cx, space, key));
        }
    }.run, .{ s.name, keyOf(L) orelse return 0 });
}

fn spaceSet(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const s = self(Space, L, space_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, space: []const u8, key: []const u8) Fail!c_int {
            try G.setInSpace(cx, space, key, 3);
            return 0;
        }
    }.run, .{ s.name, keyOf(L) orelse "" });
}

fn spaceString(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return text(L, self(Space, L, space_meta).name);
}

fn dataIndex(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return values.guarded(L, struct {
        fn run(cx: *Call, part: u32, key: []const u8) Fail!c_int {
            return pushPart(cx.on, try values.S.Parts.data(cx, part, key));
        }
    }.run, .{ self(Data, L, data_meta).part, keyOf(L) orelse return 0 });
}

fn dataSet(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return values.guarded(L, struct {
        fn run(cx: *Call, part: u32, key: []const u8) Fail!c_int {
            try values.S.Parts.setData(cx, part, key, 3);
            return 0;
        }
    }.run, .{ self(Data, L, data_meta).part, keyOf(L) orelse "" });
}

// Structs

fn structIndex(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const s = self(Declared, L, struct_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, d: DeclId, key: []const u8) Fail!c_int {
            return pushPart(cx.on, try G.inStruct(cx, d, key));
        }
    }.run, .{ s.d, keyOf(L) orelse return 0 });
}

/// A struct's or function's name.
fn declString(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const r: *Declared = @ptrCast(@alignCast(c.lua_touserdata(L, 1).?));
    return text(L, Engine.extra(L).*.core.unit.decl(r.d).name);
}

/// `T.at(address)`: a view of a `T` there, nil for nil or 0.
fn viewOf(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return values.guarded(L, struct {
        fn run(cx: *Call, d: DeclId) Fail!c_int {
            pushView(cx.on, .{ .at = try G.viewOf(cx, 1) orelse return 0, .type = d });
            return 1;
        }
    }.run, .{declAt(L)});
}

// Views

fn viewIndex(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const v = self(View, L, view_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, view: View, key: []const u8) Fail!c_int {
            if (try G.inView(cx, view, key) != null) return 1;
            return pushPart(cx.on, .{ .function = try G.methodOf(cx, view, key) orelse return 0 });
        }
    }.run, .{ v, keyOf(L) orelse return 0 });
}

fn viewSet(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const v = self(View, L, view_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, view: View, key: []const u8) Fail!c_int {
            try G.setInView(cx, view, key, 3);
            return 0;
        }
    }.run, .{ v, keyOf(L) orelse "" });
}

fn viewEqual(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const x = viewAt(L, 1);
    const y = viewAt(L, 2);
    c.lua_pushboolean(L, @intFromBool(x != null and y != null and x.?.at == y.?.at and x.?.type == y.?.type));
    return 1;
}

fn viewString(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const core = &Engine.extra(L).*.core;
    const view = self(View, L, view_meta);
    // Made by Lua, as running out of its memory leaves here at once
    var buf: [20]u8 = undefined;
    const at = std.fmt.bufPrint(&buf, " 0x{x}", .{view.at}) catch unreachable;
    _ = text(L, core.unit.decl(view.type).name);
    _ = text(L, at);
    c.lua_concat(L, 2);
    return 1;
}

// Functions

fn callGame(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return values.guarded(L, G.callFunction, .{ self(Declared, L, function_meta).d, 2 });
}

/// `addresses.name`: a function giving where it is, for what can be found.
fn addressIndex(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const s = self(Space, L, addresses_meta);
    return values.guarded(L, struct {
        fn run(cx: *Call, space: []const u8, key: []const u8) Fail!c_int {
            const d = try G.located(cx, space, key) orelse return 0;
            c.lua_pushinteger(cx.on, @backingInt(d));
            c.lua_pushcclosure(cx.on, addressOf, 1);
            return 1;
        }
    }.run, .{ s.name, keyOf(L) orelse return 0 });
}

fn addressOf(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    return values.guarded(L, struct {
        fn run(cx: *Call, d: DeclId) Fail!c_int {
            _ = values.Lang.uint(cx.on, try G.addressOf(cx, d));
            return 1;
        }
    }.run, .{declAt(L)});
}
