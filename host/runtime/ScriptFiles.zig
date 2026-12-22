//! Files that have been run, each with its own task. Failed ones stay so their errors can be read.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const folders = @import("shared_plugins");
const Fibers = @import("host_fibers").Fibers;
const Plugins = @import("Plugins.zig");
const ScriptFile = @import("ScriptFile.zig");
const Tweaks = @import("tweaks/Tweaks.zig");
const Uses = @import("Uses.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const ScriptFiles = @This();

const gpa = usage.heap.named("scripts");

plugins: *Plugins,

/// Guards the rest, and each file. Never held while a task waits.
lock: os.sync.Mutex = .{},
all: std.ArrayList(*ScriptFile) = .empty,
uses: Uses = .{},

/// How many times any has been run.
runs: u64 = 0,

/// The project's that have code or tweaks in Skry, sorted.
runnable: std.ArrayList([]const u8) = .empty,

/// No more of the project's are run.
closed: bool = false,

changed: os.atomic.Value(u32) = .init(0),

/// Once they're all done.
pub fn deinit(s: *ScriptFiles) void {
    for (s.all.items) |f| f.destroy();
    s.all.deinit(gpa);
    s.uses.deinit();
    for (s.runnable.items) |path| gpa.free(path);
    s.runnable.deinit(gpa);
}

/// Whether the file at `path` has anything to run. False can't fail.
pub fn setRunnable(s: *ScriptFiles, path: []const u8, runs: bool) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    const at = std.sort.lowerBound([]const u8, s.runnable.items, path, struct {
        fn order(a: []const u8, b: []const u8) std.math.Order {
            return std.mem.order(u8, a, b);
        }
    }.order);
    const has = at < s.runnable.items.len and std.mem.eql(u8, s.runnable.items[at], path);
    if (has == runs) return;
    if (runs) {
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        try s.runnable.insert(gpa, at, copy);
    } else gpa.free(s.runnable.orderedRemove(at));
    _ = s.changed.fetchAdd(1, .release);
}

fn fibers(s: *ScriptFiles) *Fibers {
    return s.plugins.host.fibers;
}

/// Something `list` or `listRunnable` has did.
pub fn moved(s: *ScriptFiles) void {
    _ = s.changed.fetchAdd(1, .release);
    s.fibers().futexWake(&s.changed.raw, std.math.maxInt(u32));
}

/// Parks until it changes after `seen`.
pub fn wait(s: *ScriptFiles, seen: u32, cancelable: bool) std.Io.Cancelable!void {
    return s.fibers().futexWait(&s.changed.raw, seen, cancelable, null);
}

/// Parks until it has started or had nothing to start. Returns whether it worked.
pub fn awaitStart(s: *ScriptFiles, key: []const u8) std.Io.Cancelable!bool {
    while (true) {
        const seen = s.changed.load(.acquire);
        {
            s.lock.lock();
            defer s.lock.unlock();
            const f = s.named(key) orelse return false;
            if (f.state == .failed) return false;
            if (f.state == .running or !f.busy) return true;
        }
        try s.wait(seen, true);
    }
}

/// What the first thing wrong with it is, with where, in `a`.
pub fn whyOf(s: *ScriptFiles, a: std.mem.Allocator, key: []const u8) error{OutOfMemory}![]const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    const f = s.named(key) orelse return "";
    if (f.problems.len == 0) return "";
    const p = f.problems[0];
    return if (p.line > 0) std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ p.file, p.line, p.message }) else std.fmt.allocPrint(a, "{s}: {s}", .{ p.file, p.message });
}

/// Stops all of a plugin's files and tweaks for good, newest first. Parks until they're gone.
pub fn endAll(s: *ScriptFiles, id: []const u8) void {
    s.close(id);
    s.tweaks().undefineAll(id);
    while (s.endLast(id)) |f| {
        while (true) {
            const seen = s.changed.load(.acquire);
            {
                s.lock.lock();
                defer s.lock.unlock();
                if (!f.busy) {
                    _ = s.all.orderedRemove(std.mem.findScalar(*ScriptFile, s.all.items, f).?);
                    break;
                }
            }
            s.wait(seen, false) catch unreachable;
        }
        f.destroy();
    }
}

fn endLast(s: *ScriptFiles, id: []const u8) ?*ScriptFile {
    s.lock.lock();
    defer s.lock.unlock();
    var i = s.all.items.len;
    while (i > 0) {
        i -= 1;
        const f = s.all.items[i];
        if (!std.mem.eql(u8, f.place.plugin, id)) continue;
        s.end(f);
        return f;
    }
    return null;
}

fn tweaks(s: *ScriptFiles) *Tweaks {
    return &s.plugins.host.player.tweaks;
}

/// Runs it, or its active tweaks, from the start.
pub fn run(s: *ScriptFiles, path: []const u8) error{OutOfMemory}!void {
    s.tweaks().retry(path);
    s.lock.lock();
    defer s.lock.unlock();
    if (s.isClosed(path)) return;
    const f = try s.made(path);
    f.is_on = true;
    s.again(f);
    try s.start(f);
}

/// Runs the project's that failed again, as what they needed may be here now.
pub fn retry(s: *ScriptFiles) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var failed: std.ArrayList([]const u8) = .empty;
    {
        s.lock.lock();
        defer s.lock.unlock();
        for (s.all.items) |f| if (f.place.isProject() and f.state == .failed) try failed.append(a, try a.dupe(u8, f.key));
    }
    for (failed.items) |path| try s.run(path);
}

/// Call when its tweaks may have changed.
pub fn wake(s: *ScriptFiles, path: []const u8) error{OutOfMemory}!void {
    if (s.isGone(path)) return;
    const any = s.tweaks().anyWanted(path);
    s.lock.lock();
    defer s.lock.unlock();
    if (s.isClosed(path)) return;
    const f = if (any) try s.made(path) else s.named(path) orelse return;
    if (!any and !f.busy) return;
    f.woken = true;
    try s.start(f);
}

fn isClosed(s: *const ScriptFiles, key: []const u8) bool {
    return s.closed and ScriptFile.Place.of(key).isProject();
}

pub fn made(s: *ScriptFiles, path: []const u8) error{OutOfMemory}!*ScriptFile {
    if (s.named(path)) |f| return f;
    try s.all.ensureUnusedCapacity(gpa, 1);
    const f = try ScriptFile.create(s, path);
    s.all.appendAssumeCapacity(f);
    return f;
}

/// Starts its task if there isn't one. Call with the lock held.
pub fn start(s: *ScriptFiles, f: *ScriptFile) error{OutOfMemory}!void {
    if (f.busy) return f.ring();
    // Its last has only to return
    f.task.start(s.plugins.host.fibers, f, ScriptFile.run) catch return error.OutOfMemory;
    f.busy = true;
}

/// Turns its tweaks off too.
pub fn stop(s: *ScriptFiles, path: []const u8) void {
    if (s.tweaks().has(path)) s.tweaks().allOff(path);
    s.lock.lock();
    defer s.lock.unlock();
    s.end(s.named(path) orelse return);
}

/// The project's file at `path` is gone or replaced, so what ran of it ends, and starts again on what's there now.
pub fn left(s: *ScriptFiles, path: []const u8) void {
    s.lock.lock();
    defer s.lock.unlock();
    const f = s.named(path) orelse return;
    if (s.isGone(path)) return s.end(f);
    if (f.busy and !f.told) s.again(f);
}

fn isGone(s: *ScriptFiles, key: []const u8) bool {
    const place: ScriptFile.Place = .of(key);
    return place.isProject() and !s.plugins.host.player.project.has(place.path);
}

fn close(s: *ScriptFiles, id: []const u8) void {
    s.lock.lock();
    defer s.lock.unlock();
    if (std.mem.eql(u8, id, ScriptFile.Place.project)) s.closed = true;
    for (s.all.items) |f| if (std.mem.eql(u8, f.place.plugin, id)) {
        f.closing = true;
    };
}

/// It ends, if it's running. Under the lock.
pub fn end(s: *ScriptFiles, f: *ScriptFile) void {
    f.again = false;
    f.woken = false;
    f.is_on = false;
    f.told = true;
    // One that failed is forgotten
    f.state = .starting;
    s.moved();
    f.ring();
}

/// Restarts it, or ends it if it isn't wanted by then. Call with the lock held.
pub fn again(s: *ScriptFiles, f: *ScriptFile) void {
    f.again = true;
    f.told = true;
    f.state = .starting;
    f.problems = &.{};
    s.moved();
    f.ring();
}

/// It ends, as the one at `path`, which it uses, failed. Under the lock.
pub fn fail(s: *ScriptFiles, f: *ScriptFile, path: []const u8) void {
    if (f.broken.len > 0) return;
    f.broken = f.said.allocator().dupe(u8, path) catch return s.again(f);
    s.moved();
    f.ring();
}

pub fn named(s: *ScriptFiles, path: []const u8) ?*ScriptFile {
    for (s.all.items) |f| if (std.mem.eql(u8, f.key, path)) return f;
    return null;
}

/// For its task: whether to run it. If so, clears its last problem.
pub fn next(s: *ScriptFiles, f: *ScriptFile) bool {
    // Woken as its tweaks went, it has nothing to run
    const any = s.tweaks().has(f.key);
    s.lock.lock();
    defer s.lock.unlock();
    defer s.moved();
    if (f.closing) s.uses.refuse(f, null, null, "it's stopping");
    if (!f.again and !(f.woken and any) and !s.uses.isUsed(f)) {
        f.busy = false;
        f.state = if (f.problems.len > 0 and !f.told) .failed else .starting;
        return false;
    }
    f.again = false;
    f.woken = false;
    f.told = false;
    f.broken = "";
    f.state = .starting;
    f.problems = &.{};
    s.runs += 1;
    f.order = s.runs;
    _ = f.said.reset(.free_all);
    return true;
}

pub fn set(s: *ScriptFiles, f: *ScriptFile, state: W.ScriptFileState) void {
    s.lock.lock();
    defer s.lock.unlock();
    // It's already to stop or run again
    if (f.told or f.state == state) return;
    f.state = state;
    s.moved();
}

/// For its task: starts a check. False if it should stop instead.
pub fn look(s: *ScriptFiles, f: *ScriptFile) bool {
    s.lock.lock();
    defer s.lock.unlock();
    f.woken = false;
    return !f.told;
}

/// What runs their languages may have come or be going.
pub fn ringAll(s: *ScriptFiles) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |f| if (f.busy) f.ring();
}

/// For its task: its file has changed, so it ends and runs again.
pub fn renew(s: *ScriptFiles, f: *ScriptFile) void {
    s.lock.lock();
    defer s.lock.unlock();
    if (!f.told) s.again(f);
}

pub fn setFamily(s: *ScriptFiles, f: *ScriptFile, in_family: bool) void {
    s.lock.lock();
    defer s.lock.unlock();
    f.in_family = in_family;
}

/// The chosen game of a family changed, so restarts running files that use one.
pub fn retarget(s: *ScriptFiles) void {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.closed) return;
    for (s.all.items) |f| {
        // A plugin's stops and starts with its plugin
        if (!f.place.isProject() or !f.busy or !f.in_family or (f.told and !f.again)) continue;
        s.again(f);
    }
}

/// The project's with something to run, in `a`.
pub fn listRunnable(s: *ScriptFiles, a: std.mem.Allocator) error{OutOfMemory}![]const skry.String {
    var out: std.ArrayList(skry.String) = .empty;
    for (try s.plugins.host.player.project.list(a, "", "")) |path| if (!folders.isSkry(path) and s.plugins.runs(folders.languageOf(path))) try out.append(a, .from(path));
    s.lock.lock();
    defer s.lock.unlock();
    for (s.runnable.items) |path| try out.append(a, .from(try a.dupe(u8, path)));
    return out.items;
}

/// The project's that are running or failed, in `a`.
pub fn list(s: *ScriptFiles, a: std.mem.Allocator) error{OutOfMemory}![]const W.ScriptFile {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(W.ScriptFile) = .empty;
    for (s.all.items) |f| {
        if (!f.place.isProject() or (!f.busy and f.state != .failed)) continue;
        const problems = try a.alloc(W.FileProblem, f.problems.len);
        for (problems, f.problems) |*to, p| to.* = .{ .file = .from(try a.dupe(u8, p.file)), .line = p.line, .column = p.column, .message = .from(try a.dupe(u8, p.message)) };
        try out.append(a, .{ .path = .from(try a.dupe(u8, f.place.path)), .state = f.state, .problems = .from(problems) });
    }
    return out.items;
}
