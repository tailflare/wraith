//! The project's unsaved edits: saving, reverting and restoring them after a crash. Also exports it as a plugin and imports others. Any thread, unless noted.

const std = @import("std");
const atomic = @import("lib_atomic");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const disk = @import("disk.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const File = disk.File;
const Allocator = std.mem.Allocator;

const Edits = @This();

const io = std.Io.Threaded.global_single_threaded.io();

const log = std.log.scoped(.project);

/// In its folder, where what starts with a dot isn't a file of its.
const copy_name = ".unsaved.wrp";
const plugin_file = "plugin.skry";
const library_file = "skry.json";
const addresses_file = "addresses.wraith";

a: Allocator,
api: W.Api,

/// Where it's saved, or null if the game isn't known.
folder: ?[]const u8 = null,

/// The value of `changes` when last saved, or 0 if it has changed since opening.
saved: atomic.Value(u32) = .init(0),

/// Held while its folder is read or written, and for `copied`, the value of `changes` at the last copy.
writing: std.Io.Mutex = .init,
copied: u32 = 0,

/// Copies unsaved changes, and runs what's in `doing`.
group: W.TaskGroup = .none,

/// How far `doing` is, with the path it's for and why it couldn't be, if it couldn't.
state: atomic.Value(enum(u32) { idle, working, done }) = .init(.idle),
doing: Doing = .save,
path: std.ArrayList(u8) = .empty,
failed: ?anyerror = null,
why: std.ArrayList(u8) = .empty,

const every = std.time.ns_per_s;

/// What wasn't saved is back once it has. In a task, before the project's scripts run.
pub fn open(e: *Edits, a: Allocator, api: W.Api) !void {
    e.* = .{ .a = a, .api = api };
    if (api.project().folder().optional()) |f| e.folder = try a.dupe(u8, f);
    errdefer e.free();
    if (e.folder != null) api.tasks().blocking(.init(e, restore));
    e.group = api.tasks().group();
    if (e.group.table == null or !e.group.start(.init(e, copies))) return error.Unexpected;
}

/// What isn't saved is copied. In a task.
pub fn close(e: *Edits) void {
    if (e.group.table != null) e.group.drop();
    e.group = .none;
    e.api.tasks().blocking(.init(e, copy));
    e.free();
}

fn free(e: *Edits) void {
    if (e.folder) |f| e.a.free(f);
    e.folder = null;
    e.path.deinit(e.a);
    e.why.deinit(e.a);
}

fn project(e: *const Edits) W.Project {
    return e.api.project();
}

/// Why the last call failed with `err`, valid until the next call.
fn said(e: *const Edits, err: anyerror) []const u8 {
    const why = rt.explanation(e.api.runtime(), err);
    return if (why.len > 0) why else @errorName(err);
}

/// Changed since the last save.
pub fn unsaved(e: *const Edits) bool {
    return e.saved.load(.acquire) != e.project().changes();
}

fn restore(e: *Edits) void {
    const now = e.project().changes();
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    if (e.readCopy(a)) |files| {
        e.replace(a, files) catch |err| return log.err("can't restore unsaved changes: {s}", .{e.said(err)});
        e.copied = e.project().changes();
        return log.info("restored unsaved changes", .{});
    } else |err| if (err != error.NotFound) log.err("lost unsaved changes, can't read {s} in {s}: {s}", .{ copy_name, e.folder.?, e.said(err) });
    // Something could have changed it since the game opened it
    const same = e.isAsSaved(a) catch |err| return log.err("can't read {s}: {s}", .{ e.folder.?, e.said(err) });
    if (same) e.saved.store(now, .release);
}

fn readCopy(e: *Edits, a: Allocator) ![]File {
    return disk.readZip(a, e.api.files(), try e.copyPath(a));
}

fn copyPath(e: *const Edits, a: Allocator) ![]const u8 {
    return std.fs.path.join(a, &.{ e.folder.?, copy_name });
}

fn isAsSaved(e: *Edits, a: Allocator) !bool {
    const there = try disk.readFolder(a, e.api.files(), e.folder.?);
    const here = try e.all(a);
    if (there.len != here.len) return false;
    for (there) |f| if (!std.mem.eql(u8, f.data, dataOf(here, f.path) orelse return false)) return false;
    return true;
}

pub fn dataOf(files: []const File, path: []const u8) ?[]const u8 {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f.data;
    return null;
}

/// Its current files, allocated with `a`, an arena.
pub fn all(e: *const Edits, a: Allocator) ![]File {
    const p = e.project();
    const listed = p.list(.empty, .empty).slice();
    const paths = try a.alloc([]const u8, listed.len);
    for (listed, paths) |from, *to| to.* = try a.dupe(u8, from.slice());
    var out: std.ArrayList(File) = try .initCapacity(a, paths.len);
    for (paths) |path| {
        // Gone since
        const data = p.read(.from(path)).get() catch continue;
        out.appendAssumeCapacity(.{ .path = path, .data = try a.dupe(u8, data.slice()) });
    }
    return out.items;
}

fn replace(e: *const Edits, a: Allocator, files: []const File) !void {
    try e.project().replace(.from(try disk.given(a, files))).check();
}

fn copies(e: *Edits) void {
    while (e.api.tasks().sleep(every)) if (e.unsaved()) e.api.tasks().blocking(.init(e, copy));
}

fn copy(e: *Edits) void {
    if (e.folder == null) return;
    e.writing.lockUncancelable(io);
    defer e.writing.unlock(io);
    const now = e.project().changes();
    if (!e.unsaved() or e.copied == now) return;
    e.writeCopy() catch |err| return log.err("can't save unsaved changes to {s}: {s}", .{ e.folder.?, e.said(err) });
    e.copied = now;
}

fn writeCopy(e: *Edits) !void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    try disk.writeZip(a, e.api.files(), try e.copyPath(a), try e.all(a));
}

fn save(e: *Edits, a: Allocator) !void {
    const folder = e.folder orelse return error.NoGame;
    e.writing.lockUncancelable(io);
    defer e.writing.unlock(io);
    // One since isn't saved
    const now = e.project().changes();
    try disk.writeFolder(a, e.api.files(), folder, try e.all(a));
    try e.isSaved(a, now);
}

fn revert(e: *Edits, a: Allocator) !void {
    const folder = e.folder orelse return error.NoGame;
    e.writing.lockUncancelable(io);
    defer e.writing.unlock(io);
    try e.replace(a, try disk.readFolder(a, e.api.files(), folder));
    try e.isSaved(a, e.project().changes());
}

/// As `changes` was `now`. Under `writing`.
fn isSaved(e: *Edits, a: Allocator, now: u32) !void {
    e.saved.store(now, .release);
    e.copied = 0;
    try disk.remove(e.api.files(), try e.copyPath(a));
}

/// No files.
pub fn clear(e: *Edits) !void {
    try e.project().replace(.empty).check();
}

// As a package

/// What a package says it is.
pub const Identity = struct {
    /// Like `Example.Tools`.
    name: []const u8 = "",
    version: []const u8 = "",
};

/// Reads its `skry.json`, allocated with `a`, an arena. Empty if it can't be read.
pub fn identity(e: *const Edits, a: Allocator) Identity {
    const text = e.project().read(.from(library_file)).get() catch return .{};
    return std.json.parseFromSliceLeaky(Identity, a, text.slice(), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

/// Sets these in it, like a package has. Doesn't change it if they're invalid.
pub fn identify(e: *Edits, title: []const u8, as: Identity) !void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    const p = e.project();
    const was: [2]?[]const u8 = .{ try e.textOf(a, library_file), try e.textOf(a, plugin_file) };
    e.describe(a, was[0], title, as) catch |err| {
        for ([_][]const u8{ library_file, plugin_file }, was) |path, text| {
            if (text) |x| p.write(.from(path), .from(x)).check() catch {} else p.remove(.from(path));
        }
        return err;
    };
}

fn textOf(e: *const Edits, a: Allocator, path: []const u8) !?[]const u8 {
    const text = e.project().read(.from(path)).get() catch |err| return if (err == error.NotFound) null else err;
    return try a.dupe(u8, text.slice());
}

fn describe(e: *Edits, a: Allocator, library: ?[]const u8, title: []const u8, as: Identity) !void {
    const p = e.project();
    try p.write(.from(library_file), .from(try named(a, library, as))).check();
    try p.setTitle(.from(title)).check();
    _ = try p.plugin().get();
}

/// `text`, which may be a `skry.json`, with these set and the rest unchanged.
fn named(a: Allocator, text: ?[]const u8, as: Identity) ![]const u8 {
    var fields: std.json.ObjectMap = .empty;
    if (text) |t| if (std.json.parseFromSliceLeaky(std.json.Value, a, t, .{ .allocate = .alloc_always })) |v| {
        if (v == .object) fields = v.object;
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    try fields.put(a, "name", .{ .string = as.name });
    try fields.put(a, "version", .{ .string = as.version });
    const out = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = fields }, .{ .whitespace = .indent_2 });
    return std.mem.concat(a, u8, &.{ out, "\n" });
}

fn exportTo(e: *Edits, a: Allocator, path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.NotWhole;
    try disk.writePackage(a, e.api.plugins(), path, try e.all(a));
}

/// What says what a package is, or is merged some other way.
fn isApart(path: []const u8) bool {
    for ([_][]const u8{ plugin_file, library_file, addresses_file }) |x| if (std.mem.eql(u8, path, x)) return true;
    return false;
}

/// The paths of files that are in both but differ, allocated with `a`.
pub fn clashes(e: *const Edits, a: Allocator, package: *const W.PluginPackage) ![]const []const u8 {
    const here = try e.all(a);
    var out: std.ArrayList([]const u8) = .empty;
    for (package.files.slice()) |f| {
        const path = f.path.slice();
        const mine = dataOf(here, path) orelse continue;
        if (!isApart(path) and !std.mem.eql(u8, mine, f.data.slice())) try out.append(a, path);
    }
    return out.items;
}

/// Adds the package's files, addresses and scripts. Addresses go in their own group. An empty project takes all of it, and `takes` replaces duplicates. Returns how many address names were taken.
pub fn merge(e: *Edits, package: *const W.PluginPackage, takes: bool) !usize {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    const here = try e.all(a);
    const p = e.project();
    if (here.len == 0) {
        try p.replace(package.files).check();
        return 0;
    }
    var scripts: std.ArrayList([]const u8) = .empty;
    if ((try p.plugin().get()).get()) |x| for (x.scripts.slice()) |s| try scripts.append(a, try a.dupe(u8, s.slice()));
    const had = scripts.items.len;
    for (package.plugin.scripts.slice()) |s| try add(a, &scripts, s.slice());

    var files: std.ArrayList(File) = .empty;
    try files.appendSlice(a, here);
    for (package.files.slice()) |f| {
        const path = f.path.slice();
        if (isApart(path)) continue;
        for (files.items) |*mine| {
            if (!std.ascii.eqlIgnoreCase(mine.path, path)) continue;
            if (takes) mine.data = f.data.slice();
            break;
        } else try files.append(a, .{ .path = path, .data = f.data.slice() });
    }
    try e.replace(a, files.items);
    if (scripts.items.len > had) try e.setScripts(scripts.items);
    for (package.files.slice()) |f| if (std.mem.eql(u8, f.path.slice(), addresses_file)) {
        return (try e.api.addressList().merge(.from(f.data.slice()), package.plugin.title).get()).len;
    };
    return 0;
}

fn add(a: Allocator, paths: *std.ArrayList([]const u8), path: []const u8) !void {
    for (paths.items) |x| if (std.mem.eql(u8, x, path)) return;
    try paths.append(a, path);
}

/// Which of its files run with the game.
pub fn setScripts(e: *Edits, paths: []const []const u8) !void {
    const to = try e.a.alloc(skry.String, paths.len);
    defer e.a.free(to);
    for (paths, to) |path, *x| x.* = .from(path);
    try e.project().setScripts(.from(to)).check();
}

// File operations, one at a time

pub const Doing = enum { save, revert, exportTo };

/// `what`, with `path` if it needs one. The tool's, as is `done`.
pub fn start(e: *Edits, what: Doing, path: []const u8) !void {
    std.debug.assert(!e.isBusy());
    e.doing = what;
    e.path.clearRetainingCapacity();
    try e.path.appendSlice(e.a, path);
    e.state.store(.working, .release);
    if (!e.group.start(.init(e, work))) {
        e.state.store(.idle, .release);
        return error.Unexpected;
    }
}

pub fn isBusy(e: *const Edits) bool {
    return e.state.load(.acquire) != .idle;
}

/// Null until the operation finishes, then its result, once.
pub fn ended(e: *Edits) ?anyerror!void {
    if (e.state.load(.acquire) != .done) return null;
    defer e.state.store(.idle, .release);
    const err = e.failed orelse return;
    // Said again, as that was another task
    return if (e.why.items.len > 0) rt.explain(e.api.runtime(), err, "{s}", .{e.why.items}) else err;
}

fn work(e: *Edits) void {
    e.api.tasks().blocking(.init(e, run));
    e.state.store(.done, .release);
}

fn run(e: *Edits) void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    const result = switch (e.doing) {
        .save => e.save(a),
        .revert => e.revert(a),
        .exportTo => e.exportTo(a, e.path.items),
    };
    e.failed = if (result) null else |err| err;
    e.why.clearRetainingCapacity();
    if (e.failed) |err| e.why.appendSlice(e.a, rt.explanation(e.api.runtime(), err)) catch {};
}

const testing = std.testing;

test "a package's name goes in a skry.json with the rest left there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const as: Identity = .{ .name = "Example.Tools", .version = "1.2" };
    const alone = "{\n  \"name\": \"Example.Tools\",\n  \"version\": \"1.2\"\n}\n";
    try testing.expectEqualStrings(alone, try named(a, null, as));
    try testing.expectEqualStrings(alone, try named(a, "nope", as));
    try testing.expectEqualStrings("{\n  \"name\": \"Example.Tools\",\n  \"libraries\": {},\n  \"version\": \"1.2\"\n}\n", try named(a, "{ \"name\": \"Old\", \"libraries\": {} }", as));
}
