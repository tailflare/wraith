//! A script's Lua state, in its plugin's heap, with only safe libraries: base, coroutine, math, string, table and utf8.
//! Runs under its lock, one task at a time, and unlocks for every call out.
//! A count hook stops code when the script stops or its task is cancelled, and lets waiting tasks run.

const std = @import("std");
const atomic = @import("lib_atomic");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const runs = @import("runs.zig");
const require = @import("require.zig");

const Engine = @This();
const Core = values.Core;
const State = *c.lua_State;

pub const language = "lua";
pub const Repl = values.S.Repl;
pub const Parts = values.S.Parts;
const parts = @import("parts.zig");

core: Core,
source: script.W.ScriptSource,
L: State,

/// Makes the threads stand-ins run on and lets refs go, running nothing itself.
maker: State,

/// Held while Lua runs.
lock: script.sync.Lock,

/// Tasks waiting for it, and how often it's been taken, so Lua that runs long hands it over.
waiting: atomic.Value(u32) = .init(0),
turns: atomic.Value(u32) = .init(0),
yielding: atomic.Value(bool) = .init(false),

/// Nothing more of it runs.
stopping: atomic.Value(bool) = .init(false),

/// Threads stand-ins run on, idle.
idle: std.ArrayList(State) = .empty,

/// Coroutines that haven't finished, by thread.
running: std.AutoHashMapUnmanaged(State, *runs.Run) = .empty,

pub fn of(core: *Core) *Engine {
    return @fieldParentPtr("core", core);
}

pub fn open(e: *Engine, o: script.Options) error{OutOfMemory}!void {
    e.* = .{ .core = undefined, .source = o.source, .L = undefined, .maker = undefined, .lock = .{ .tasks = o.wraith.tasks() } };
    try e.core.init(o.gpa, o.wraith, o.source, o.arena, o.unit, o.variant);
    errdefer e.core.deinit();
    e.L = c.lua_newstate(alloc, e, 0) orelse return error.OutOfMemory;
    errdefer c.lua_close(e.L);
    // What it makes as it opens can run out of memory, which only a protected call survives
    c.lua_pushcclosure(e.L, setUp, 0);
    c.lua_pushlightuserdata(e.L, e);
    if (c.lua_pcallk(e.L, 1, 0, 0, 0, null) != c.LUA_OK) return error.OutOfMemory;
}

fn setUp(state: ?*c.lua_State) callconv(.c) c_int {
    const L = state.?;
    const e: *Engine = @ptrCast(@alignCast(c.lua_touserdata(L, 1)));
    // Before any thread is made, as threads copy both from their parent
    extra(e.L).* = e;
    c.lua_sethook(e.L, checkTurn, c.LUA_MASKCOUNT, 10_000);
    e.maker = c.lua_newthread(e.L).?;
    _ = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    openLibraries(L);
    values.install(L, e);
    return 0;
}

/// Only what can't reach past the game: no `io`, `os`, `package` or `debug`.
fn openLibraries(L: State) void {
    const libraries = [_]struct { [*:0]const u8, c.lua_CFunction }{
        .{ "_G", c.luaopen_base },
        .{ "coroutine", c.luaopen_coroutine },
        .{ "math", c.luaopen_math },
        .{ "string", c.luaopen_string },
        .{ "table", c.luaopen_table },
        .{ "utf8", c.luaopen_utf8 },
    };
    for (libraries) |l| {
        c.luaL_requiref(L, l[0], l[1], 1);
        c.lua_settop(L, -2);
    }
    // Neither reads files from here
    for ([_][*:0]const u8{ "dofile", "loadfile" }) |n| {
        c.lua_pushnil(L);
        c.lua_setglobal(L, n);
    }
}

/// Its globals are the script's: `start` runs once it has, and `tick` before each of the game's ticks.
pub fn run(e: *Engine, a: std.mem.Allocator, file: []const u8, text: []const u8) error{OutOfMemory}!?[]const u8 {
    e.enter();
    defer e.leave();
    const L = e.L;
    defer c.lua_settop(L, 0);
    c.lua_pushcclosure(L, values.traced, 0);
    if (!values.compile(L, file, text) or c.lua_pcallk(L, 0, 0, 1, 0, null) != c.LUA_OK) return try a.dupe(u8, values.topText(L));
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    return if (parts.callOwn(L, 1, 2, "start") and parts.startTicking(L, 1, 2)) null else try a.dupe(u8, values.topText(L));
}

/// The globals it sets are the script's.
pub fn prelude(e: *Engine, a: std.mem.Allocator, file: []const u8) error{OutOfMemory}!?[]const u8 {
    e.enter();
    defer e.leave();
    const L = e.L;
    defer c.lua_settop(L, 0);
    c.lua_pushcclosure(L, require.prelude, 0);
    _ = c.lua_pushlstring(L, file.ptr, file.len);
    return if (c.lua_pcallk(L, 1, 0, 0, 0, null) == c.LUA_OK) null else try a.dupe(u8, values.topText(L));
}

/// A plugin's code, which returns its `PluginMain`.
pub fn main(e: *Engine, file: []const u8, text: []const u8) error{ OutOfMemory, Failed }!script.W.PluginMain {
    e.enter();
    defer e.leave();
    const L = e.L;
    defer c.lua_settop(L, 0);
    c.lua_pushcclosure(L, values.traced, 0);
    if (!values.compile(L, file, text) or c.lua_pcallk(L, 0, 1, 1, 0, null) != c.LUA_OK) {
        e.core.log(.err, values.topText(L));
        return error.Failed;
    }
    var cx = try e.core.begin(L);
    defer e.core.end(&cx);
    const pair = e.core.standIn(&cx, c.lua_gettop(L), .{ .trait = e.core.names.get("Wraith.PluginMain").? }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        e.core.log(.err, cx.message);
        return error.Failed;
    };
    cx.handOver();
    return .{ .self = @ptrFromInt(pair[0]), .table = @ptrFromInt(pair[1]) };
}

/// Its global `stop`, if it has one, once it isn't ticking.
pub fn stop(e: *Engine) void {
    e.enter();
    defer e.leave();
    defer e.stopping.store(true, .release);
    const L = e.L;
    defer c.lua_settop(L, 0);
    c.lua_pushcclosure(L, values.traced, 0);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    parts.stopTicking(L, 1, 2);
    if (c.lua_getglobal(L, "stop") != c.LUA_TFUNCTION) return;
    if (c.lua_pcallk(L, 0, 0, 1, 0, null) != c.LUA_OK) e.core.log(.err, values.topText(L));
}

pub fn close(e: *Engine) void {
    Repl.closeAll(&e.core);
    runs.freeAll(e);
    c.lua_close(e.L);
    e.idle.deinit(e.core.gpa);
    e.core.deinit();
}

/// Before running Lua.
pub fn enter(e: *Engine) void {
    _ = e.waiting.fetchAdd(1, .monotonic);
    e.lock.lock();
    _ = e.waiting.fetchSub(1, .monotonic);
    _ = e.turns.fetchAdd(1, .release);
    if (e.yielding.load(.acquire)) e.core.tasks.futexWake(&e.turns.raw, 1);
    e.core.reap();
}

pub fn leave(e: *Engine) void {
    e.lock.unlock();
}

/// Called after Lua has run for a while, so a waiting task gets a turn.
fn yieldTurn(e: *Engine) void {
    if (e.waiting.load(.monotonic) == 0) return;
    const turn = e.turns.load(.acquire);
    e.yielding.store(true, .release);
    e.leave();
    // Bounded, in case the one waiting gave up
    _ = e.core.tasks.futexWait(&e.turns.raw, turn, 10_000_000, false);
    e.enter();
    e.yielding.store(false, .release);
}

fn checkTurn(state: ?*c.lua_State, _: ?*c.lua_Debug) callconv(.c) void {
    const L = state.?;
    const e = extra(L).*;
    if (e.stopping.load(.acquire)) {
        _ = c.lua_pushstring(L, "stopping");
        _ = c.lua_error(L);
    }
    // It's only interrupted once, so end the next thing it runs too
    const tasks = e.core.tasks;
    if (tasks.checkCancel()) {
        tasks.recancel();
        _ = values.cancel(L);
    }
    e.yieldTurn();
}

/// A thread to run a stand-in's call on, under the lock.
pub fn takeThread(e: *Engine) State {
    if (e.idle.pop()) |T| return T;
    const T = c.lua_newthread(e.maker).?;
    // Pooled forever, so keep it referenced
    _ = c.luaL_ref(e.maker, c.LUA_REGISTRYINDEX);
    return T;
}

pub fn giveThread(e: *Engine, T: State) void {
    c.lua_settop(T, 0);
    // Out of memory it's only not reused
    e.idle.append(e.core.gpa, T) catch {};
}

/// The engine a Lua thread's of.
pub fn extra(L: State) **Engine {
    return @ptrFromInt(@intFromPtr(L) - @sizeOf(*Engine));
}

/// Lua's memory, aligned for anything.
pub fn alloc(ud: ?*anyopaque, ptr: ?*anyopaque, old: usize, new: usize) callconv(.c) ?*anyopaque {
    const e: *Engine = @ptrCast(@alignCast(ud.?));
    const a = e.core.gpa;
    const alignment: std.mem.Alignment = .@"16";
    const memory = if (ptr) |p| @as([*]u8, @ptrCast(p))[0..old] else {
        return if (new == 0) null else a.rawAlloc(new, alignment, @returnAddress());
    };
    if (new == 0) {
        a.rawFree(memory, alignment, @returnAddress());
        return null;
    }
    if (a.rawRemap(memory, alignment, new, @returnAddress())) |moved| return moved;
    const fresh = a.rawAlloc(new, alignment, @returnAddress()) orelse return null;
    const n = @min(old, new);
    @memcpy(fresh[0..n], memory[0..n]);
    a.rawFree(memory, alignment, @returnAddress());
    return fresh;
}
