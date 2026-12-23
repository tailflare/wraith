//! Checks the project's Skry shortly after a change, for `Project.problems` and its types. Reads plugins' tweaks too.

const std = @import("std");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const Names = @import("game/Names.zig");
const Plugins = @import("Plugins.zig");
const PluginSkry = @import("PluginSkry.zig");
const folders = @import("shared_plugins");
const ScriptFile = @import("ScriptFile.zig");
const SkryTypes = @import("types/SkryTypes.zig");
const Tweaks = @import("tweaks/Tweaks.zig");
const Types = @import("types/Types.zig");
const W = wraith.Wraith;
const atomic = @import("lib_os").atomic;
const Allocator = std.mem.Allocator;
const Problem = ScriptFile.Problem;

const ProjectCheck = @This();

const gpa = usage.heap.named("scripts");
const after: std.Io.Duration = .fromMilliseconds(250);
const source_id = ScriptFile.Place.project;
const owner: Names.Owner = .{ .id = source_id };

plugins: *Plugins,
task: Fibers.Group = .{},

/// A check is about to start, so it'll see any change made before that.
asked: atomic.Value(bool) = .init(false),
closed: atomic.Value(bool) = .init(false),

/// Guards the rest. Held during a check.
working: std.Io.Mutex = .init,

/// What each came to, by path.
files: std.hash_map.String(File) = .empty,

/// The project's public declarations, if any, and the hash of their source.
types: ?*Types.Source = null,
types_hash: u64 = 0,

/// Of the plugins' problems last logged.
said: u64 = 0,

const File = struct {
    /// Of all that it was checked with. 0 before it has been.
    hash: u64 = 0,

    /// A file's private declarations, if any, from when it was last valid.
    types: ?*Types.Source = null,
};

/// Starts listening for changes.
pub fn listen(x: *ProjectCheck) void {
    x.plugins.host.player.project.listeners[2] = .{
        .ctx = x,
        .changed = struct {
            fn changed(ctx: *anyopaque, path: ?[]const u8) void {
                const c: *ProjectCheck = @ptrCast(@alignCast(ctx));
                // A script may have been added or removed
                c.plugins.files.moved();
                if (path) |p| if (!folders.isSkry(p)) return;
                c.ask();
            }
        }.changed,
        .left = struct {
            fn left(ctx: *anyopaque, path: []const u8) void {
                const c: *ProjectCheck = @ptrCast(@alignCast(ctx));
                c.plugins.files.left(path);
            }
        }.left,
    };
    x.plugins.host.player.problems.checker = .{ .ctx = x, .check = struct {
        fn check(ctx: *anyopaque, a: Allocator, path: []const u8, text: []const u8) error{ OutOfMemory, NotFound }![]const W.FileProblem {
            const c: *ProjectCheck = @ptrCast(@alignCast(ctx));
            return c.checkWith(a, path, text);
        }
    }.check, .uses = struct {
        fn uses(ctx: *anyopaque, a: Allocator) error{OutOfMemory}![]const W.Dependency {
            const c: *ProjectCheck = @ptrCast(@alignCast(ctx));
            return c.plugins.projectUses(a);
        }
    }.uses };
}

/// Nothing's asking by now.
pub fn deinit(x: *ProjectCheck) void {
    x.closed.store(true, .release);
    x.plugins.host.player.project.listeners[2] = null;
    x.plugins.host.player.problems.checker = null;
    x.task.cancel(x.plugins.host.fibers);
    if (x.types) |t| x.plugins.host.types.remove(t);
    var files = x.files.iterator();
    while (files.next()) |f| {
        if (f.value_ptr.types) |t| x.plugins.host.types.remove(t);
        gpa.free(f.key_ptr.*);
    }
    x.files.deinit(gpa);
}

/// Has it checked in a moment.
pub fn ask(x: *ProjectCheck) void {
    if (x.closed.load(.acquire) or x.asked.swap(true, .acq_rel)) return;
    x.task.start(x.plugins.host.fibers, x, run) catch x.asked.store(false, .release);
}

/// The problems `path` would have with `text` in it. Any thread.
fn checkWith(x: *ProjectCheck, to: Allocator, path: []const u8, text: []const u8) error{ OutOfMemory, NotFound }![]const W.FileProblem {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    const sources = x.plugins.readSkry(source_id, a, &problem) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    defer sources.unref();
    const f = sources.named(path) orelse return error.NotFound;
    try sources.write(f, text);
    const checked = try sources.check(f);
    defer checked.unref();
    var out: std.ArrayList(W.FileProblem) = .empty;
    for (checked.problems) |p| if (checked.isAbout(p))
        try out.append(to, .{ .file = .from(try to.dupe(u8, path)), .line = p.line, .column = p.column, .message = .from(try to.dupe(u8, p.message)) });
    return out.items;
}

fn run(x: *ProjectCheck) void {
    const io = x.plugins.host.fibers.io();
    io.sleep(after, .awake) catch return;
    x.working.lock(io) catch return;
    defer x.working.unlock(io);
    x.asked.store(false, .release);
    x.check() catch x.plugins.host.log.print(.err, "wraith.project", "out of memory to check the project", .{});
}

fn check(x: *ProjectCheck) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const host = &x.plugins.host;
    try x.plugins.identify();
    var problem: []const u8 = "";
    const sources = x.plugins.readSkry(source_id, a, &problem) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return host.player.problems.set(&.{});
    };
    defer sources.unref();
    // If they're empty and nothing is cached, don't read any libraries
    if (x.files.count() == 0) for (sources.files) |f| {
        if (f.source.len > 0) break;
    } else return host.player.problems.set(&.{});

    var all: std.ArrayList(Problem) = .empty;
    try x.checkPublic(a, sources, &all);
    for (sources.files) |*f| try x.checkFile(a, sources, f, &all);
    x.forget(sources);

    const out = try a.alloc(W.FileProblem, all.items.len);
    for (all.items, out) |p, *to| to.* = .{ .file = .from(p.file), .line = p.line, .column = p.column, .message = .from(p.message) };
    try host.player.problems.set(out);
}

/// Adds a problem in `file`, without duplicates, as public declarations are also checked alone.
fn add(a: Allocator, all: *std.ArrayList(Problem), file: []const u8, p: Problem) error{OutOfMemory}!void {
    for (all.items) |x| if (x.line == p.line and x.column == p.column and std.mem.eql(u8, x.file, file) and std.mem.eql(u8, x.message, p.message)) return;
    try all.append(a, .{ .file = try a.dupe(u8, file), .line = p.line, .column = p.column, .message = try a.dupe(u8, p.message) });
}

/// All that every file sees.
fn checkPublic(x: *ProjectCheck, a: Allocator, sources: *PluginSkry.Sources, all: *std.ArrayList(Problem)) error{OutOfMemory}!void {
    const checked = try sources.check(null);
    defer checked.unref();
    // Plugins report theirs when they start
    for (checked.problems) |p| if (p.file.len == 0 or sources.named(p.file) != null) try add(a, all, p.file, p);
    x.sayOnce(sources);
    const is_part = for (sources.files) |f| {
        if (f.is_broken) break true;
    } else false;
    if (checked.inputs.len == 0) return if (!is_part) x.dropTypes();
    // Till they're right, they're as they last were
    if (checked.unit == null or checked.variant == null or (x.types != null and (is_part or x.types_hash == checked.hash))) return;
    try x.give(&x.types, source_id, checked, false);
    x.types_hash = checked.hash;
}

/// Logs why plugins were left out, as no file shows it.
fn sayOnce(x: *ProjectCheck, sources: *const PluginSkry.Sources) void {
    var h: std.hash.Wyhash = .init(0);
    for (sources.problems) |p| if (p.file.len == 0) h.update(p.message);
    const now = h.final();
    if (x.said == now) return;
    x.said = now;
    for (sources.problems) |p| if (p.file.len == 0) x.plugins.host.log.print(.warn, "wraith.project", "{s}", .{p.message});
}

/// Updates the private declarations of the main file in `checked`.
fn givePrivate(x: *ProjectCheck, a: Allocator, path: []const u8, checked: *PluginSkry.Checked, to: *?*Types.Source) error{OutOfMemory}!void {
    for (checked.unit.?.decls) |*d| {
        if (d.visibility == .private and d.source.file == checked.file().?) break;
    } else {
        if (to.*) |t| x.plugins.host.types.remove(t);
        to.* = null;
        return;
    }
    try x.give(to, try std.mem.concat(a, u8, &.{ source_id, "/", path }), checked, true);
}

/// Updates source `to`, called `id`, from the valid parts of `checked`: its file's private declarations, or all.
fn give(x: *ProjectCheck, to: *?*Types.Source, id: []const u8, checked: *PluginSkry.Checked, private: bool) error{OutOfMemory}!void {
    const host = &x.plugins.host;
    var from: SkryTypes = try .ofPlugin(host.types.a, host.fibers, host.names, &owner, checked, private);
    errdefer from.deinit();
    to.* = if (to.*) |t| try host.types.replace(t, .{ .skry = from }) else host.types.add(id, Plugins.project_title, .project, .{ .skry = from }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // Can't clash, as a plugin's id has a dot and no slash
        error.Taken => unreachable,
    };
}

fn dropTypes(x: *ProjectCheck) void {
    if (x.types) |t| x.plugins.host.types.remove(t);
    x.types = null;
}

/// Adds the problems in `f`. Returns its types if it or anything it sees changed.
fn checkFile(x: *ProjectCheck, a: Allocator, sources: *PluginSkry.Sources, f: *PluginSkry.Sources.File, all: *std.ArrayList(Problem)) error{OutOfMemory}!void {
    const checked = try sources.check(f);
    defer checked.unref();
    // Other files are reported by their own check
    for (checked.problems) |p| if (checked.isAbout(p)) try add(a, all, f.path, p);

    const at = try x.files.getOrPut(gpa, f.path);
    if (!at.found_existing) {
        at.value_ptr.* = .{};
        at.key_ptr.* = gpa.dupe(u8, f.path) catch |err| {
            x.files.removeByPtr(at.key_ptr);
            return err;
        };
    }
    const file = at.value_ptr;
    if (file.hash == checked.hash) return;
    if (try f.runs(a)) |runs| try x.plugins.files.setRunnable(f.path, runs);
    try x.tellTweaks(a, source_id, f.path, checked, .ready);
    if (checked.unit != null and checked.variant != null) try x.givePrivate(a, f.path, checked, &file.types);
    file.hash = checked.hash;
}

/// Updates `Tweaks` with a file's tweaks, if it has no errors.
fn tellTweaks(x: *ProjectCheck, a: Allocator, id: []const u8, path: []const u8, checked: *PluginSkry.Checked, stage: Tweaks.Stage) error{OutOfMemory}!void {
    if (checked.unit == null or checked.variant == null or checked.defined.mistakes.len > 0) return;
    const key = try (ScriptFile.Place{ .plugin = id, .path = path }).keyIn(a);
    const tweaks = &x.plugins.host.player.tweaks;
    if (checked.defined.entries.len == 0) return tweaks.undefine(key);
    try tweaks.define(key, try x.plugins.pluginTitle(a, id), checked, stage);
}

/// Adds a plugin's tweaks, first as it starts and then once its files have. Logs problems once it has.
pub fn readPlugin(x: *ProjectCheck, id: []const u8, stage: Tweaks.Stage) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const log = x.plugins.host.log;
    var why: []const u8 = "";
    const sources = x.plugins.readSkry(id, a, &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return log.print(.err, id, "can't read its tweaks: {s}", .{why});
    };
    defer sources.unref();
    for (sources.files) |*f| {
        if (!(try f.runs(a) orelse true)) continue;
        const checked = try sources.check(f);
        defer checked.unref();
        if (stage == .ready) for (checked.problems) |p| if (checked.isAbout(p)) log.print(.err, id, "{s}:{d}:{d}: {s}", .{ f.path, p.line, p.column, p.message });
        try x.tellTweaks(a, id, f.path, checked, stage);
    }
}

/// Removes files that are no longer in the project.
fn forget(x: *ProjectCheck, sources: *const PluginSkry.Sources) void {
    again: while (true) {
        var files = x.files.iterator();
        while (files.next()) |f| if (sources.named(f.key_ptr.*) == null) {
            const path = f.key_ptr.*;
            x.plugins.host.player.tweaks.undefine(path);
            x.plugins.files.setRunnable(path, false) catch unreachable;
            x.plugins.project.skry.forget(path);
            if (f.value_ptr.types) |t| x.plugins.host.types.remove(t);
            x.files.removeByPtr(f.key_ptr);
            gpa.free(path);
            continue :again;
        };
        return;
    }
}
