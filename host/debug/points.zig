//! Where threads stop: breakpoints and the ends of steps, as `int3`s or debug registers. Exceptions read them inside `reading`, without locks or allocating.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const hook = @import("host_hook");
const mem = @import("host_mem");
const W = @import("wraith").Wraith;
const context = @import("context.zig");
const exceptions = @import("exceptions.zig");
const reading = @import("reading.zig");
const registers = @import("registers.zig");
const stops = @import("stops.zig");
const By = @import("threads.zig").By;

const atomic = os.atomic;
const gpa = usage.heap.named("debugger");
const int3: u8 = 0xCC;

pub const Error = error{ OutOfMemory, AlreadyPatched, NoneFree, CantInstall, InvalidAddress };

/// Code with breakpoints. Stays writable, as changing protection each time would race with others.
const Page = struct {
    start: usize,
    unlocked: os.memory.Unlocked,
    users: u32,
};

/// An `int3` over the first byte of an instruction. Shared by every breakpoint at that address.
const Site = struct {
    address: usize,
    page: *Page,

    /// Keeps hooks and other patches off it.
    patch: *hook.Patch,

    /// The original byte.
    original: atomic.Value(u8),
    users: u32 = 1,

    /// Off as it's put in and taken out, while a thread that hits it tries again.
    on: atomic.Value(bool) = .init(false),

    /// No other's, even at the same address later.
    id: u32,

    /// Threads running the original instruction before the `int3` goes back.
    passing: atomic.Value(u32) = .init(0),
    next: atomic.Value(?*Site) = .init(null),

    fn put(s: *const Site, byte: u8) void {
        // Unless a hook on the same page has just locked it
        if (!mem.probe.write(s.address, &.{byte})) os.memory.writeCode(s.address, &.{byte}) catch {};
    }
};

const Point = struct {
    address: usize,

    /// Only for whoever has `changing`.
    at: union(enum) { nowhere, site: *Site, slot: registers.Slot } = .nowhere,
    on: atomic.Value(bool) = .init(false),
    what: union(enum) { breakpoint: Breakpoint, landing: Landing },
    next: atomic.Value(?*Point) = .init(null),
};

const Breakpoint = struct {
    id: u32,

    owner: *const anyopaque,

    /// The id of the plugin it's for.
    plugin: []const u8,
    kind: atomic.Value(W.BreakpointKind),
    mode: atomic.Value(W.StopMode),
    every: atomic.Value(u32),
    hits: atomic.Value(u64) = .init(0),

    /// Counts a hit. Why it stops, if it does.
    fn hit(b: *Breakpoint) ?stops.Why {
        const n = b.hits.fetchAdd(1, .monotonic) + 1;
        const mode = b.mode.load(.monotonic);
        if (mode == .none or n % @max(b.every.load(.monotonic), 1) != 0) return null;
        return .{ .reason = .breakpoint, .mode = mode, .breakpoint = b.id };
    }
};

/// Where a step stops one thread, once.
const Landing = struct {
    thread: u32,

    /// Only at this call depth, not in a deeper call with a lower stack pointer.
    sp: usize,
    mode: W.StopMode,
    done: atomic.Value(bool) = .init(false),
};

/// Held by whoever changes them, never in an exception.
var changing: os.sync.Mutex = .{};
var sites: atomic.Value(?*Site) = .init(null);
var points: atomic.Value(?*Point) = .init(null);
var pages: std.ArrayList(*Page) = .empty;
var next_id: u32 = 1;
var next_site: u32 = 1;

/// Recently removed ones, as a thread may have just hit one.
var gone: [64]atomic.Value(usize) = @splat(.init(0));
var gone_next: atomic.Value(u32) = .init(0);

// This thread's

/// The `int3` to restore after this instruction, or 0.
threadlocal var passed: usize = 0;

/// Its `Site.id`, as another may have replaced it.
threadlocal var passed_site: u32 = 0;

/// It's running one instruction, then stops as this says.
threadlocal var stepping: ?W.StopMode = null;

/// What a debug register's breakpoint found, for once nothing waits on its `hit`.
threadlocal var pending: ?stops.Why = null;

// Changing them

/// Puts one at `address`, or changes the one there.
pub fn set(address: usize, options: W.BreakpointOptions, by: By) Error!void {
    if (!os.memory.isExecutable(address)) return error.InvalidAddress;
    changing.lock();
    defer changing.unlock();
    if (breakpointAt(address)) |p| {
        const b = &p.what.breakpoint;
        const was = b.kind.load(.monotonic);
        const was_on = p.on.load(.monotonic);
        if (was != options.kind) {
            // Off can't fail
            turn(p, false) catch unreachable;
            b.kind.store(options.kind, .monotonic);
        }
        turn(p, options.on) catch |err| {
            b.kind.store(was, .monotonic);
            turn(p, was_on) catch {};
            return err;
        };
        b.mode.store(options.stop, .monotonic);
        b.every.store(options.every, .monotonic);
        return;
    }
    const name = try gpa.dupe(u8, by.plugin);
    errdefer gpa.free(name);
    const p = try gpa.create(Point);
    errdefer gpa.destroy(p);
    p.* = .{ .address = address, .what = .{ .breakpoint = .{
        .id = next_id,
        .owner = by.owner,
        .plugin = name,
        .kind = .init(options.kind),
        .mode = .init(options.stop),
        .every = .init(options.every),
    } } };
    try turn(p, options.on);
    link(Point, &points, p);
    next_id += 1;
}

pub fn remove(address: usize) void {
    changing.lock();
    defer changing.unlock();
    take(breakpointAt(address) orelse return);
}

/// Every one of `owner`'s.
pub fn removeAll(owner: *const anyopaque) void {
    changing.lock();
    defer changing.unlock();
    var it = points.load(.acquire);
    while (it) |p| {
        it = p.next.load(.acquire);
        if (p.what == .breakpoint and p.what.breakpoint.owner == owner) take(p);
    }
}

/// Stops `thread` at `address` once its stack pointer is back to `sp`. Uses a debug register if it can't use an `int3`.
pub fn land(address: usize, thread: u32, sp: usize, mode: W.StopMode) Error!void {
    if (!os.memory.isExecutable(address)) return error.InvalidAddress;
    changing.lock();
    defer changing.unlock();
    const p = try gpa.create(Point);
    errdefer gpa.destroy(p);
    p.* = .{ .address = address, .what = .{ .landing = .{ .thread = thread, .sp = sp, .mode = mode } } };
    turn(p, true) catch |err| {
        if (err != error.AlreadyPatched) return err;
        p.at = .{ .slot = try slotFor(p) };
        p.on.store(true, .release);
    };
    link(Point, &points, p);
}

/// Frees the landings that are done, or all of them.
pub fn sweep(all: bool) void {
    changing.lock();
    defer changing.unlock();
    var it = points.load(.acquire);
    while (it) |p| {
        it = p.next.load(.acquire);
        if (p.what == .landing and (all or p.what.landing.done.load(.acquire))) take(p);
    }
}

/// Once nothing stops any more.
pub fn clear() void {
    changing.lock();
    defer changing.unlock();
    while (points.load(.acquire)) |p| take(p);
    pages.clearAndFree(gpa);
}

/// By address, allocated with `a`.
pub fn list(a: std.mem.Allocator) error{OutOfMemory}![]W.Breakpoint {
    changing.lock();
    defer changing.unlock();
    var out: std.ArrayList(W.Breakpoint) = .empty;
    var it = points.load(.acquire);
    while (it) |p| : (it = p.next.load(.acquire)) if (p.what == .breakpoint) {
        const b = &p.what.breakpoint;
        try out.append(a, .{
            .id = b.id,
            .address = p.address,
            .options = .{
                .kind = b.kind.load(.monotonic),
                .stop = b.mode.load(.monotonic),
                .every = b.every.load(.monotonic),
                .on = p.on.load(.monotonic),
            },
            .hits = b.hits.load(.monotonic),
            .plugin = .from(try a.dupe(u8, b.plugin)),
        });
    };
    std.mem.sort(W.Breakpoint, out.items, {}, struct {
        fn before(_: void, x: W.Breakpoint, y: W.Breakpoint) bool {
            return x.address < y.address;
        }
    }.before);
    return out.items;
}

fn breakpointAt(address: usize) ?*Point {
    var it = points.load(.acquire);
    while (it) |p| : (it = p.next.load(.acquire)) if (p.address == address and p.what == .breakpoint) return p;
    return null;
}

fn link(comptime T: type, first: *atomic.Value(?*T), one: *T) void {
    one.next.store(first.load(.acquire), .release);
    first.store(one, .seq_cst);
}

/// Returns once no exception handler is using it.
fn unlink(comptime T: type, first: *atomic.Value(?*T), one: *T) void {
    var at = first;
    while (at.load(.acquire)) |x| : (at = &x.next) if (x == one) {
        at.store(one.next.load(.acquire), .seq_cst);
        return reading.settle();
    };
}

fn take(p: *Point) void {
    turn(p, false) catch unreachable;
    unlink(Point, &points, p);
    if (p.what == .breakpoint) gpa.free(p.what.breakpoint.plugin);
    gpa.destroy(p);
}

/// Enables or disables it in the game. Disabling can't fail.
fn turn(p: *Point, on: bool) Error!void {
    if (on == p.on.load(.monotonic)) return;
    if (!on) {
        p.on.store(false, .seq_cst);
        switch (p.at) {
            .nowhere => {},
            .site => |s| drop(s),
            .slot => |s| registers.release(s),
        }
        p.at = .nowhere;
        return;
    }
    const hardware = p.what == .breakpoint and p.what.breakpoint.kind.load(.monotonic) == .hardware;
    p.at = if (hardware) .{ .slot = try slotFor(p) } else .{ .site = try siteFor(p.address) };
    p.on.store(true, .release);
}

fn slotFor(p: *Point) Error!registers.Slot {
    return registers.take(.{ .address = p.address, .len = 1, .when = .execute, .ctx = p, .hit = onRegister });
}

/// `drop` it.
fn siteFor(address: usize) Error!*Site {
    var it = sites.load(.acquire);
    while (it) |s| : (it = s.next.load(.acquire)) if (s.address == address) {
        s.users += 1;
        return s;
    };
    const page = try pageOf(address);
    errdefer leavePage(page);
    var there: [1]u8 = undefined;
    if (!mem.probe.read(address, &there)) return error.InvalidAddress;
    const s = try gpa.create(Site);
    errdefer gpa.destroy(s);
    s.* = .{ .address = address, .page = page, .patch = undefined, .original = .init(there[0]), .id = next_site };
    next_site +%= 1;
    // Set before patching the code, as a thread can hit it immediately
    link(Site, &sites, s);
    errdefer unlink(Site, &sites, s);
    s.patch = hook.Patch.create(address, &.{int3}, .{}, .{ .name = "debugger" }) catch |err| return switch (err) {
        error.AlreadyHooked => error.AlreadyPatched,
        error.OutOfMemory => error.OutOfMemory,
        error.Unreadable => error.InvalidAddress,
        else => error.CantInstall,
    };
    s.original.store(s.patch.original[0], .seq_cst);
    s.on.store(true, .seq_cst);
    return s;
}

fn drop(s: *Site) void {
    s.users -= 1;
    if (s.users > 0) return;
    gone[gone_next.fetchAdd(1, .monotonic) % gone.len].store(s.address, .seq_cst);
    s.on.store(false, .seq_cst);
    // Handlers that saw it enabled have finished writing
    reading.settle();
    // It'll finish soon, unless it's blocked in a system call
    var tries: u32 = 0;
    while (s.passing.load(.seq_cst) != 0 and tries < 200) : (tries += 1) os.thread.sleepMs(1);
    // The patch only puts back what it wrote
    s.put(int3);
    s.patch.destroy();
    unlink(Site, &sites, s);
    leavePage(s.page);
    gpa.destroy(s);
}

fn pageOf(address: usize) Error!*Page {
    const start = address - address % os.memory.page_size;
    for (pages.items) |p| if (p.start == start) {
        p.users += 1;
        return p;
    };
    try pages.ensureUnusedCapacity(gpa, 1);
    const p = try gpa.create(Page);
    errdefer gpa.destroy(p);
    p.* = .{ .start = start, .users = 1, .unlocked = os.memory.unlockCode(start, os.memory.page_size) catch return error.CantInstall };
    pages.appendAssumeCapacity(p);
    return p;
}

fn leavePage(p: *Page) void {
    p.users -= 1;
    if (p.users > 0) return;
    p.unlocked.lock();
    _ = pages.swapRemove(std.mem.findScalar(*Page, pages.items, p).?);
    gpa.destroy(p);
}

// As the game's read and written

/// Replaces any `int3` in `out`, read from `address`, with the original byte.
pub fn hide(address: usize, out: []u8) void {
    if (sites.load(.acquire) == null) return;
    reading.enter();
    defer reading.leave();
    var it = sites.load(.seq_cst);
    while (it) |s| : (it = s.next.load(.acquire)) if (s.address >= address and s.address - address < out.len) {
        const byte = &out[s.address - address];
        // Being passed, it's there already
        if (byte.* == int3) byte.* = s.original.load(.seq_cst);
    };
}

/// Writes `bytes` at `address`, under any `int3` there. False if it can't be written.
pub fn write(address: usize, bytes: []const u8) bool {
    if (sites.load(.acquire) == null) return mem.probe.write(address, bytes);
    changing.lock();
    defer changing.unlock();
    var from: usize = 0;
    while (true) {
        // To the next one, then past it
        var next: ?*Site = null;
        var it = sites.load(.acquire);
        while (it) |s| : (it = s.next.load(.acquire)) {
            if (s.address < address + from or s.address - address >= bytes.len) continue;
            if (next == null or s.address < next.?.address) next = s;
        }
        const to = if (next) |s| s.address - address else bytes.len;
        if (to > from and !mem.probe.write(address + from, bytes[from..to])) return false;
        const s = next orelse return true;
        s.patch.original[0] = bytes[to];
        s.original.store(bytes[to], .seq_cst);
        from = to + 1;
    }
}

/// Whether one of our `int3`s is there.
pub fn isSite(address: usize) bool {
    reading.enter();
    defer reading.leave();
    return siteAt(address) != null;
}

/// Whether any thread still has to restore an `int3`.
pub fn isPassing() bool {
    reading.enter();
    defer reading.leave();
    var it = sites.load(.seq_cst);
    while (it) |s| : (it = s.next.load(.acquire)) if (s.passing.load(.seq_cst) != 0) return true;
    return false;
}

// In exceptions, on the thread at fault

/// Inside `reading`.
fn siteAt(address: usize) ?*Site {
    var it = sites.load(.seq_cst);
    while (it) |s| : (it = s.next.load(.acquire)) if (s.address == address) return s;
    return null;
}

/// How it got to where it is.
const Via = union(enum) { site, register, step: W.StopMode };

/// Counts the breakpoints at `ctx`. Returns why to stop, if any.
fn arrive(ctx: *const context.CONTEXT, via: Via) ?stops.Why {
    const at = context.ip(ctx);
    const me = os.thread.currentId();
    const games = stops.isGames();
    var why: ?stops.Why = null;
    reading.enter();
    defer reading.leave();
    var it = points.load(.seq_cst);
    while (it) |p| : (it = p.next.load(.acquire)) {
        if (p.address != at or !p.on.load(.acquire)) continue;
        switch (p.what) {
            .breakpoint => |*b| {
                const theirs: W.BreakpointKind = if (via == .site) .software else .hardware;
                if (via != .step and b.kind.load(.monotonic) != theirs) continue;
                if (games) if (b.hit()) |w| {
                    why = w;
                };
            },
            .landing => |*l| {
                if (l.thread != me or context.sp(ctx) < l.sp or l.done.swap(true, .acq_rel)) continue;
                if (why == null) why = .{ .reason = .step, .mode = l.mode };
            },
        }
    }
    if (why == null and via == .step) return .{ .reason = .step, .mode = via.step };
    return why;
}

/// Null if there isn't one there.
fn isOn(address: usize) ?bool {
    reading.enter();
    defer reading.leave();
    return if (siteAt(address)) |s| s.on.load(.seq_cst) else null;
}

/// Handles an `int3`. False if it isn't ours.
pub fn broke(ctx: *context.CONTEXT, nested: bool) bool {
    const at = context.ip(ctx);
    const on = isOn(at) orelse {
        // It was one as this thread hit it
        for (&gone) |*g| {
            if (g.load(.seq_cst) == at) break;
        } else return false;
        // Try again, unless the `int3` isn't ours. Another of ours may have come and gone since
        for (0..100) |_| {
            var byte: [1]u8 = undefined;
            if (!mem.probe.read(at, &byte)) return false;
            if (byte[0] != int3 or isOn(at) != null) {
                retry(ctx);
                return true;
            }
            os.thread.yield();
        }
        return false;
    };
    if (!on) {
        retry(ctx);
        os.thread.yield();
        return true;
    }
    // Another thread put it back before this one was past it
    const again = passed == at;
    go(ctx, if (nested or again) null else arrive(ctx, .site), null);
    return true;
}

/// Reruns an instruction whose `int3` is going away. Another thread may have already restored it.
fn retry(ctx: *context.CONTEXT) void {
    if (passed != 0) putBack();
    context.trap(ctx, stepping != null);
}

/// A breakpoint on a debug register. It can't stop in here.
fn onRegister(_: *anyopaque, e: *exceptions.Event) void {
    pending = arrive(e.ctx, .register);
}

/// After a step, if it `trapped`, and whatever a debug register found. False if the step wasn't ours.
pub fn raised(ctx: *context.CONTEXT, trapped: bool) bool {
    var why = pending;
    pending = null;
    const ours = trapped and (passed != 0 or stepping != null);
    if (!ours and why == null) return false;
    var from: ?W.StopMode = null;
    if (ours) {
        context.trap(ctx, false);
        if (passed != 0) putBack();
        if (stepping) |mode| {
            stepping = null;
            from = mode;
            why = why orelse arrive(ctx, .{ .step = mode });
        }
    }
    go(ctx, why, from);
    return ours;
}

/// Handles a crash nothing else did. True to continue from `ctx`.
pub fn crashed(ctx: *context.CONTEXT, why: stops.Why) bool {
    const how = stop(ctx, why, null) orelse return false;
    if (how == .crash) return false;
    leave(ctx);
    return true;
}

/// Stops if there's a `why`, then continues. `from` is as in `stops.pause`.
fn go(ctx: *context.CONTEXT, why: ?stops.Why, from: ?W.StopMode) void {
    if (why) |w| _ = stop(ctx, w, from);
    leave(ctx);
}

fn stop(ctx: *context.CONTEXT, why: stops.Why, from: ?W.StopMode) ?stops.Go {
    forget(os.thread.currentId());
    const how = stops.pause(ctx, why, from);
    if (how == .into) stepping = why.mode;
    return how;
}

/// Landings this thread never got to, like when something threw past them.
fn forget(thread: u32) void {
    reading.enter();
    defer reading.leave();
    var it = points.load(.seq_cst);
    while (it) |p| : (it = p.next.load(.acquire)) {
        if (p.what == .landing and p.what.landing.thread == thread) p.what.landing.done.store(true, .release);
    }
}

/// Steps past any `int3` or debug register at `ctx`, as they've been counted.
fn leave(ctx: *context.CONTEXT) void {
    const at = context.ip(ctx);
    if (passed != 0 and passed != at) putBack();
    {
        reading.enter();
        defer reading.leave();
        if (siteAt(at)) |s| if (s.on.load(.seq_cst)) {
            if (passed == 0) {
                _ = s.passing.fetchAdd(1, .seq_cst);
                passed = at;
                passed_site = s.id;
            }
            s.put(s.original.load(.seq_cst));
        };
        var it = points.load(.seq_cst);
        while (it) |p| : (it = p.next.load(.acquire)) if (p.address == at and p.on.load(.acquire)) context.passOnce(ctx);
    }
    if (passed != 0 or stepping != null) context.trap(ctx, true);
}

/// The `int3` this thread's past, unless it's been taken out since.
fn putBack() void {
    const at = passed;
    passed = 0;
    reading.enter();
    defer reading.leave();
    const s = siteAt(at) orelse return;
    if (s.on.load(.seq_cst)) s.put(int3);
    if (s.id == passed_site) _ = s.passing.fetchSub(1, .seq_cst);
}
