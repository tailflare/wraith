//! A script's QuickJS runtime and context, in its plugin's heap. Only JS's own globals.
//! JS runs under its lock, one task at a time, and unlocks for every call out.
//! Each call out sets its part of the frame list aside, so they can finish in any order.
//! An interrupt handler stops code when the script stops or its task is cancelled.

const std = @import("std");
const builtin = @import("builtin");
const atomic = @import("lib_atomic");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const modules = @import("modules.zig");
const promises = @import("promises.zig");

const Engine = @This();
const c = qjs.c;
const Value = qjs.Value;
const Context = qjs.Context;
const Core = values.Core;

pub const language = "js";
pub const Repl = values.S.Repl;
pub const Parts = values.S.Parts;
const parts = @import("parts.zig");

/// Stack space reserved for host code that JS calls. JS throws if it goes past it.
const reserve = 128 << 10;

core: Core,
source: script.W.ScriptSource,
jrt: *c.JSRuntime,
ctx: Context,

/// Held while JS runs.
lock: script.sync.Lock,

/// Calls out that let it go and aren't back.
lent: atomic.Value(u32) = .init(0),

/// How often JS has left, for what waits on a Promise.
runs: atomic.Value(u32) = .init(0),
watched: atomic.Value(bool) = .init(false),

/// Something waits for the lock to end some of it, so running JS should let go.
ending: atomic.Value(bool) = .init(false),

/// Nothing more of it runs.
stopping: atomic.Value(bool) = .init(false),

classes: values.Classes = .{},

/// Each trait's prototype, its functions on it.
protos: std.hash_map.Auto(script.DeclId, Value) = .empty,

imports: modules.State = .{},

/// What stops its `tick`, if it has one and is whole.
ticking: Value = qjs.undefined_value,

/// Promises rejected with nothing to handle it yet, and why.
rejected: std.ArrayList([2]Value) = .empty,

/// What its Promises wait for, under the lock.
waiters: std.DoublyLinkedList = .{},

/// How many of them native code still holds.
waiting: atomic.Value(u32) = .init(0),

pub fn of(core: *Core) *Engine {
    return @alignCast(@fieldParentPtr("core", core));
}

pub fn from(ctx: ?*c.JSContext) *Engine {
    return @ptrCast(@alignCast(c.JS_GetContextOpaque(ctx)));
}

pub fn ofRuntime(jrt: ?*c.JSRuntime) *Engine {
    return @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(jrt)));
}

pub fn open(e: *Engine, o: script.Options) error{OutOfMemory}!void {
    e.* = .{ .core = undefined, .source = o.source, .jrt = undefined, .ctx = undefined, .lock = .{ .tasks = o.wraith.tasks() } };
    try e.core.init(o.gpa, o.wraith, o.source, o.arena, o.unit, o.variant);
    errdefer e.core.deinit();
    e.jrt = c.JS_NewRuntime2(&malloc_functions, e) orelse return error.OutOfMemory;
    errdefer c.JS_FreeRuntime(e.jrt);
    c.JS_SetRuntimeOpaque(e.jrt, e);
    e.fit();
    e.ctx = c.JS_NewContext(e.jrt) orelse return error.OutOfMemory;
    errdefer e.freeValues();
    c.JS_SetContextOpaque(e.ctx, e);
    c.JS_SetInterruptHandler(e.jrt, onInterrupt, e);
    c.JS_SetHostPromiseRejectionTracker(e.jrt, onRejection, e);
    try values.install(e);
}

/// A plugin's code, whose default export is its `PluginMain`.
pub fn main(e: *Engine, file: []const u8, text: []const u8) error{ OutOfMemory, Failed }!script.W.PluginMain {
    e.enter();
    defer e.leave();
    const ctx = e.ctx;
    var arena: std.heap.ArenaAllocator = .init(e.core.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const module = try modules.compile(e, a, file, text);
    if (c.JS_IsException(module)) return e.failed();
    const loaded: *c.JSModuleDef = @ptrFromInt(qjs.pointer(module));
    const promise = modules.run(e, module);
    if (c.JS_IsException(promise)) return e.failed();
    defer c.JS_FreeValue(ctx, promise);
    // What it throws is logged below
    c.JS_PromiseMarkAsHandled(ctx, promise);
    e.forgetRejected(promise);
    if (!e.settled(promise)) return error.Failed;
    if (c.JS_PromiseState(ctx, promise) == c.JS_PROMISE_REJECTED) {
        const why = c.JS_PromiseResult(ctx, promise);
        defer c.JS_FreeValue(ctx, why);
        e.logError(why);
        return error.Failed;
    }
    const exports = c.JS_GetModuleNamespace(ctx, loaded);
    if (c.JS_IsException(exports)) return e.failed();
    defer c.JS_FreeValue(ctx, exports);
    const given = qjs.get(ctx, exports, "default");
    defer c.JS_FreeValue(ctx, given);
    if (c.JS_IsUndefined(given)) {
        e.core.log(.err, try std.fmt.allocPrint(a, "{s} has no default export, which is its PluginMain, like export default {{ async start(wraith) {{}}, async stop() {{}} }}", .{file}));
        return error.Failed;
    }
    var cx = try e.core.begin(ctx);
    defer e.core.end(&cx);
    const pair = e.core.standIn(&cx, given, .{ .trait = e.core.names.get("Wraith.PluginMain").? }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        e.core.log(.err, cx.message);
        return error.Failed;
    };
    cx.handOver();
    return .{ .self = @ptrFromInt(pair[0]), .table = @ptrFromInt(pair[1]) };
}

/// The script sees what it sets on `globalThis`.
pub fn prelude(e: *Engine, a: std.mem.Allocator, file: []const u8) error{OutOfMemory}!?[]const u8 {
    e.enter();
    defer e.leave();
    const ctx = e.ctx;
    const blob = e.source.read(file) catch |err| return try std.fmt.allocPrint(a, "{s}: {s}", .{ file, try script.whyOf(a, e.core.runtime, err) });
    defer blob.owner.drop();
    // What it imports is beside it
    if (!e.imports.files.contains(file)) try e.imports.files.put(e.core.gpa, try e.core.arena.allocator().dupe(u8, file), {});
    const module = try modules.compile(e, a, file, blob.bytes.slice());
    if (c.JS_IsException(module)) return try e.takeThrown(a);
    const promise = modules.run(e, module);
    if (c.JS_IsException(promise)) return try e.takeThrown(a);
    defer c.JS_FreeValue(ctx, promise);
    c.JS_PromiseMarkAsHandled(ctx, promise);
    e.forgetRejected(promise);
    if (!e.settled(promise)) return "it's stopped";
    if (c.JS_PromiseState(ctx, promise) != c.JS_PROMISE_REJECTED) return null;
    const why = c.JS_PromiseResult(ctx, promise);
    defer c.JS_FreeValue(ctx, why);
    return try a.dupe(u8, qjs.thrownText(ctx, why, a, true));
}

/// Logs what was thrown.
fn failed(e: *Engine) error{Failed} {
    e.logThrown();
    return error.Failed;
}

/// Runs the script until its first await. Later errors are logged. Then its global `start` runs, and `tick` before each game tick.
pub fn run(e: *Engine, a: std.mem.Allocator, file: []const u8, text: []const u8) error{OutOfMemory}!?[]const u8 {
    e.enter();
    defer e.leave();
    const promise = try e.evaluate(a, file, text, c.JS_EVAL_FLAG_ASYNC);
    if (c.JS_IsException(promise)) return try e.takeThrown(a);
    defer c.JS_FreeValue(e.ctx, promise);
    e.runJobs();
    if (c.JS_PromiseState(e.ctx, promise) != c.JS_PROMISE_REJECTED) {
        const global = c.JS_GetGlobalObject(e.ctx);
        defer c.JS_FreeValue(e.ctx, global);
        const start = qjs.get(e.ctx, global, "start");
        defer c.JS_FreeValue(e.ctx, start);
        if (c.JS_IsFunction(e.ctx, start)) {
            const given = c.JS_Call(e.ctx, start, qjs.undefined_value, 0, null);
            if (c.JS_IsException(given)) return try e.takeThrown(a);
            c.JS_FreeValue(e.ctx, given);
            e.runJobs();
        }
        const tick = qjs.get(e.ctx, global, "tick");
        defer c.JS_FreeValue(e.ctx, tick);
        if (!c.JS_IsFunction(e.ctx, tick)) return null;
        const wraith = e.core.api(e.ctx, &e.core.life);
        defer c.JS_FreeValue(e.ctx, wraith);
        const ticking = try parts.ticked(e.ctx, a, tick, wraith);
        if (c.JS_IsException(ticking)) return try e.takeThrown(a);
        e.ticking = ticking;
        return null;
    }
    e.forgetRejected(promise);
    const why = c.JS_PromiseResult(e.ctx, promise);
    defer c.JS_FreeValue(e.ctx, why);
    return try a.dupe(u8, qjs.thrownText(e.ctx, why, a, true));
}

/// The thrown error with its location, in `a`.
fn takeThrown(e: *Engine, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const why = c.JS_GetException(e.ctx);
    defer c.JS_FreeValue(e.ctx, why);
    return a.dupe(u8, qjs.thrownText(e.ctx, why, a, true));
}

/// `text` run as global code, named `file` in errors.
pub fn evaluate(e: *Engine, a: std.mem.Allocator, file: []const u8, text: []const u8, flags: c_int) error{OutOfMemory}!Value {
    // QuickJS wants a 0 after it
    const source = try a.dupeSentinel(u8, text, 0);
    const name = try a.dupeSentinel(u8, file, 0);
    return c.JS_Eval(e.ctx, source.ptr, source.len, name.ptr, c.JS_EVAL_TYPE_GLOBAL | flags);
}

/// Its global `stop`, if it has one, once it isn't ticking, waiting for the Promise it may give.
pub fn stop(e: *Engine) void {
    e.enterOver();
    defer e.leave();
    defer e.stopping.store(true, .release);
    const ctx = e.ctx;
    const global = c.JS_GetGlobalObject(ctx);
    defer c.JS_FreeValue(ctx, global);
    parts.untick(ctx, e.ticking);
    const f = qjs.get(ctx, global, "stop");
    defer c.JS_FreeValue(ctx, f);
    if (!c.JS_IsFunction(ctx, f)) return;
    const given = c.JS_Call(ctx, f, qjs.undefined_value, 0, null);
    defer c.JS_FreeValue(ctx, given);
    if (c.JS_IsException(given)) return e.logThrown();
    if (c.JS_IsPromise(given)) _ = e.settled(given);
    e.report();
}

/// Waits for `promise` with the lock released. False if the task is cancelled or the script is stopping.
pub fn settled(e: *Engine, promise: Value) bool {
    e.watched.store(true, .release);
    while (true) {
        e.runJobs();
        if (c.JS_PromiseState(e.ctx, promise) != c.JS_PROMISE_PENDING) return true;
        if (e.stopping.load(.acquire)) return false;
        const seen = e.runs.load(.acquire);
        e.leave();
        const woken = e.core.tasks.futexWait(&e.runs.raw, seen +% 1, -1, true);
        e.enter();
        if (!woken) return false;
    }
}

pub fn close(e: *Engine) void {
    Repl.closeAll(&e.core);
    promises.giveUp(e);
    e.freeValues();
    c.JS_FreeRuntime(e.jrt);
    e.core.deinit();
}

/// Every value it holds, then its context.
fn freeValues(e: *Engine) void {
    const ctx = e.ctx;
    const gpa = e.core.gpa;
    var protos = e.protos.valueIterator();
    while (protos.next()) |v| c.JS_FreeValue(ctx, v.*);
    e.protos.deinit(gpa);
    for (e.rejected.items) |r| for (r) |v| c.JS_FreeValue(ctx, v);
    e.rejected.deinit(gpa);
    e.imports.deinit(e);
    c.JS_FreeValue(ctx, e.ticking);
    var callbacks = e.core.callbacks;
    while (callbacks) |cb| : (callbacks = cb.next) c.JS_FreeValue(ctx, cb.held);
    var started = e.core.parts.valueIterator();
    while (started.next()) |x| c.JS_FreeValue(ctx, x.held);
    var hooked = e.core.hooked;
    while (hooked) |hk| : (hooked = hk.next) {
        c.JS_FreeValue(ctx, hk.handler);
        if (hk.context) |v| c.JS_FreeValue(ctx, v);
        if (hk.object) |v| c.JS_FreeValue(ctx, v);
    }
    c.JS_FreeContext(ctx);
}

/// Before running JS.
pub fn enter(e: *Engine) void {
    e.lock.lock();
    // Whatever's below is another's, or is out on a call
    _ = wraith_js_frames(e.jrt, null);
    e.fit();
    e.core.reap();
}

/// The same, but on top of running JS, which continues after this.
pub fn enterOver(e: *Engine) void {
    e.ending.store(true, .release);
    e.enter();
    e.ending.store(false, .release);
}

/// The jobs its JS queued run first.
pub fn leave(e: *Engine) void {
    e.runJobs();
    // With a call out below, what handles one may still be to come
    if (e.lent.load(.monotonic) == 0) e.report();
    _ = e.runs.fetchAdd(1, .release);
    const watched = e.watched.load(.acquire);
    e.lock.unlock();
    if (watched) e.core.tasks.futexWake(&e.runs.raw, std.math.maxInt(u32));
}

/// The running JS frames below a call out.
pub const Frames = ?*anyopaque;

extern fn wraith_js_frames(rt: *c.JSRuntime, frames: Frames) Frames;

/// Lets the lock go for a call out, giving what `reclaim` takes.
pub fn lend(e: *Engine) Frames {
    const frames = wraith_js_frames(e.jrt, null);
    _ = e.lent.fetchAdd(1, .release);
    e.lock.unlock();
    return frames;
}

/// Back from a call out, whatever's run since.
pub fn reclaim(e: *Engine, frames: Frames) void {
    e.lock.lock();
    _ = wraith_js_frames(e.jrt, frames);
    _ = e.lent.fetchSub(1, .release);
    e.fit();
    e.core.reap();
}

/// JS's limit is this stack's, whichever task's it is.
fn fit(e: *Engine) void {
    const room = @frameAddress() -| stackEnd();
    c.JS_SetMaxStackSize(e.jrt, @max(room -| reserve, 16 << 10));
    c.JS_UpdateStackTop(e.jrt);
}

/// Where this thread's or fiber's stack ends, from its TEB's `DeallocationStack`.
fn stackEnd() usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm ("movq %%gs:0x1478, %[out]"
            : [out] "=r" (-> usize),
        ),
        .x86 => asm ("movl %%fs:0xE0C, %[out]"
            : [out] "=r" (-> usize),
        ),
        else => @compileError("no stack bounds here"),
    };
}

/// Runs promise reactions and imports, until there are none left.
fn runJobs(e: *Engine) void {
    while (!e.stopping.load(.acquire)) {
        var ctx: ?*c.JSContext = null;
        const ran = c.JS_ExecutePendingJob(e.jrt, &ctx);
        if (ran == 0 and !modules.importNext(e)) return;
        if (ran < 0) e.logThrown();
    }
}

/// What was thrown, logged with its stack.
fn logThrown(e: *Engine) void {
    const thrown = c.JS_GetException(e.ctx);
    defer c.JS_FreeValue(e.ctx, thrown);
    e.logError(thrown);
}

fn logError(e: *Engine, thrown: Value) void {
    if (e.stopping.load(.acquire)) return;
    var arena: std.heap.ArenaAllocator = .init(e.core.gpa);
    defer arena.deinit();
    if (qjs.named(e.ctx, thrown, arena.allocator())) |n| if (std.mem.eql(u8, n.name, script.cancelled)) return;
    e.core.log(.err, qjs.thrownText(e.ctx, thrown, arena.allocator(), true));
}

/// Ends what runs as it stops or its task's cancelled. `stop` runs over it first.
fn onInterrupt(_: ?*c.JSContext, user: ?*anyopaque) callconv(.c) c_int {
    const e: *Engine = @ptrCast(@alignCast(user.?));
    if (e.ending.load(.acquire)) {
        const frames = e.lend();
        while (e.ending.load(.acquire)) _ = e.core.tasks.futexWait(&e.lent.raw, e.lent.load(.monotonic), 1_000_000, false);
        e.reclaim(frames);
    }
    if (e.stopping.load(.acquire)) return 1;
    const tasks = e.core.tasks;
    if (!tasks.checkCancel()) return 0;
    // It's only interrupted once, so end the next thing it runs too
    tasks.recancel();
    return 1;
}

/// A Promise rejected before anything handled it, or handled since.
fn onRejection(ctx: ?*c.JSContext, promise: Value, reason: Value, handled: bool, user: ?*anyopaque) callconv(.c) void {
    const e: *Engine = @ptrCast(@alignCast(user.?));
    if (handled) return e.forgetRejected(promise);
    e.rejected.ensureUnusedCapacity(e.core.gpa, 1) catch return e.logError(reason);
    e.rejected.appendAssumeCapacity(.{ c.JS_DupValue(ctx, promise), c.JS_DupValue(ctx, reason) });
}

fn forgetRejected(e: *Engine, promise: Value) void {
    for (e.rejected.items, 0..) |r, i| if (qjs.pointer(r[0]) == qjs.pointer(promise)) {
        _ = e.rejected.swapRemove(i);
        for (r) |v| c.JS_FreeValue(e.ctx, v);
        return;
    };
}

/// Logs rejections that nothing handled.
fn report(e: *Engine) void {
    while (e.rejected.pop()) |r| {
        e.logError(r[1]);
        for (r) |v| c.JS_FreeValue(e.ctx, v);
    }
}

/// QuickJS's memory, each block's size in the 16 bytes before it.
pub const malloc_functions: c.JSMallocFunctions = .{ .js_calloc = jsCalloc, .js_malloc = jsMalloc, .js_free = jsFree, .js_realloc = jsRealloc, .js_malloc_usable_size = jsUsable };

const header = 16;

fn allocatorOf(user: ?*anyopaque) std.mem.Allocator {
    return @as(*Engine, @ptrCast(@alignCast(user.?))).core.gpa;
}

fn blockOf(p: *anyopaque) []align(header) u8 {
    const start: [*]align(header) u8 = @ptrFromInt(@intFromPtr(p) - header);
    return start[0 .. @as(*const usize, @ptrCast(start)).* + header];
}

fn sized(block: [*]u8, size: usize) *anyopaque {
    @as(*usize, @ptrCast(@alignCast(block))).* = size;
    return block + header;
}

fn jsMalloc(user: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.add(usize, size, header) catch return null;
    return sized(allocatorOf(user).rawAlloc(total, .@"16", @returnAddress()) orelse return null, size);
}

fn jsCalloc(user: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, count, size) catch return null;
    const p = jsMalloc(user, total) orelse return null;
    @memset(@as([*]u8, @ptrCast(p))[0..total], 0);
    return p;
}

fn jsFree(user: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
    allocatorOf(user).rawFree(blockOf(ptr orelse return), .@"16", @returnAddress());
}

fn jsRealloc(user: ?*anyopaque, ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const p = ptr orelse return jsMalloc(user, size);
    if (size == 0) {
        jsFree(user, p);
        return null;
    }
    const total = std.math.add(usize, size, header) catch return null;
    const old = blockOf(p);
    if (allocatorOf(user).rawRemap(old, .@"16", total, @returnAddress())) |moved| return sized(moved, size);
    const fresh = jsMalloc(user, size) orelse return null;
    const n = @min(old.len - header, size);
    @memcpy(@as([*]u8, @ptrCast(fresh))[0..n], old[header..][0..n]);
    jsFree(user, p);
    return fresh;
}

fn jsUsable(ptr: ?*const anyopaque) callconv(.c) usize {
    return blockOf(@constCast(ptr orelse return 0)).len - header;
}
