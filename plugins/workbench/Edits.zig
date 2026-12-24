//! The project's unsaved edits: saving, reverting and restoring them after a crash. Also exports it as a plugin and imports others. Any thread, unless noted.

const std = @import("std");
const atomic = @import("lib_atomic");
const copied = @import("lib_memory").copied;
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const disk = @import("disk.zig");
const Importers = @import("Importers.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const File = disk.File;
const Allocator = std.mem.Allocator;

const Edits = @This();

const io = @import("shared_builtin").io;

const log = std.log.scoped(.project);

/// In its folder, where what starts with a dot isn't a file of its.
const copy_name = ".unsaved.wrp";
const plugin_file = "plugin.skry";
const addresses_file = "addresses.wraith";

a: Allocator,
api: W.Api,

/// Where it's saved, or null if the game isn't known.
folder: ?[]const u8 = null,

/// The value of `changes` when last saved, or 0 if it has changed since opening.
saved: atomic.Value(u32) = .init(0),

/// Held while its folder is read or written, and for `copied_at`, the value of `changes` at the last copy.
writing: std.Io.Mutex = .init,
copied_at: u32 = 0,

/// Copies unsaved changes, and runs what's in `doing`.
group: W.TaskGroup = .none,

/// How far `doing` is, with the path it's for and why it couldn't be, if it couldn't.
state: atomic.Value(enum(u32) { idle, working, done }) = .init(.idle),
doing: Doing = .save,
path: std.ArrayList(u8) = .empty,
failed: ?anyerror = null,
why: std.ArrayList(u8) = .empty,

importers: Importers,

/// What the last `.import` read, in `reading`, till the next.
imported: Import = .{},
reading: std.heap.ArenaAllocator,

const every = std.time.ns_per_s;

/// What wasn't saved is back once it has. In a task, before the project's scripts run.
pub fn open(e: *Edits, a: Allocator, api: W.Api) !void {
    e.* = .{ .a = a, .api = api, .importers = .{ .a = a, .api = api }, .reading = .init(a) };
    if (api.project().folder()) |f| e.folder = try a.dupe(u8, f);
    errdefer e.free();
    if (e.folder != null) api.tasks().blocking(.init(e, restore));
    e.group = api.tasks().group();
    if (e.group.table == null or !e.group.start(.init(e, copies))) return error.Unexpected;
    e.importers.open();
}

/// What isn't saved is copied. In a task.
pub fn close(e: *Edits) void {
    if (e.group.table != null) e.group.drop();
    e.group = .none;
    e.importers.close();
    e.api.tasks().blocking(.init(e, copy));
    e.free();
}

fn free(e: *Edits) void {
    if (e.folder) |f| e.a.free(f);
    e.folder = null;
    e.path.deinit(e.a);
    e.why.deinit(e.a);
    e.reading.deinit();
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
        e.copied_at = e.project().changes();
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
    const listed = p.list("", "");
    const paths = try a.alloc([]const u8, listed.len);
    for (listed, paths) |from, *to| to.* = try a.dupe(u8, from.slice());
    var out: std.ArrayList(File) = try .initCapacity(a, paths.len);
    for (paths) |path| {
        // Gone since
        const data = p.read(path) catch continue;
        out.appendAssumeCapacity(.{ .path = path, .data = try a.dupe(u8, data) });
    }
    return out.items;
}

fn replace(e: *const Edits, a: Allocator, files: []const File) !void {
    try e.project().replace(try disk.given(a, files));
}

fn copies(e: *Edits) void {
    while (e.api.tasks().sleep(every)) if (e.unsaved()) e.api.tasks().blocking(.init(e, copy));
}

fn copy(e: *Edits) void {
    if (e.folder == null) return;
    e.writing.lockUncancelable(io);
    defer e.writing.unlock(io);
    const now = e.project().changes();
    if (!e.unsaved() or e.copied_at == now) return;
    e.writeCopy() catch |err| return log.err("can't save unsaved changes to {s}: {s}", .{ e.folder.?, e.said(err) });
    e.copied_at = now;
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
    e.copied_at = 0;
    try disk.remove(e.api.files(), try e.copyPath(a));
}

/// No files.
pub fn clear(e: *Edits) !void {
    try e.project().replace(&.{});
}

// As a package

/// What it says it is, or what it would for this game, allocated with `a`, an arena.
pub fn plugin(e: *const Edits, a: Allocator) !W.Plugin {
    if (try e.project().plugin()) |x| return copied(a, x);
    const about = e.api.about();
    const game = if (about.install.get()) |in| in.name.slice() else "";
    return .{ .title = .from(try a.dupe(u8, if (game.len > 0) game else std.fs.path.stem(about.exe.slice()))), .version = .from(unset_version) };
}

/// Until it's exported.
pub const unset_version = "0.0.0";

/// What a package says it is.
pub const Identity = struct {
    /// Like `ExampleTools`.
    name: []const u8,
    plugin: W.Plugin,
    games: []const W.PluginGame,
};

/// Has its `plugin.skry` say this. Doesn't change it if any of it's invalid.
pub fn identify(e: *Edits, as: Identity) !void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const p = e.project();
    const was = try e.textOf(arena.allocator(), plugin_file);
    e.describe(as) catch |err| {
        // Restoring it would lose why
        const why = arena.allocator().dupe(u8, rt.explanation(e.api.runtime(), err)) catch "";
        if (was) |x| p.write(plugin_file, x) catch {} else p.remove(plugin_file);
        return if (why.len > 0) rt.explain(e.api.runtime(), err, "{s}", .{why}) else err;
    };
}

fn textOf(e: *const Edits, a: Allocator, path: []const u8) !?[]const u8 {
    const text = e.project().read(path) catch |err| return if (err == error.NotFound) null else err;
    return try a.dupe(u8, text);
}

fn describe(e: *Edits, as: Identity) !void {
    const p = e.project();
    try p.setPlugin(as.plugin);
    try p.setName(as.name);
    try p.setGames(as.games);
}

fn exportTo(e: *Edits, a: Allocator, path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.NotWhole;
    try disk.writePackage(a, e.api.plugins(), path, try e.all(a));
}

/// What says what a package is, or is merged some other way.
fn isApart(path: []const u8) bool {
    for ([_][]const u8{ plugin_file, addresses_file }) |x| if (std.mem.eql(u8, path, x)) return true;
    return false;
}

// Importing

/// What a file has for the project, a package or not.
pub const Import = struct {
    title: []const u8 = "",

    /// A package's `plugin.skry` and addresses too.
    files: []const File = &.{},

    /// Which of them run with the game.
    wrs: []const []const u8 = &.{},
    depends: []const W.Dependency = &.{},

    /// What's to be installed for it. More than `depends` if a package needs others in some games.
    needs: []const W.Dependency = &.{},

    /// Addresses besides a package's.
    rows: []const W.ListRow = &.{},

    /// What to tell the player after.
    said: []const u8 = "",
};

/// `package` as one, as long as it is and `a`, an arena.
pub fn fromPackage(a: Allocator, package: *const W.PluginPackage) error{OutOfMemory}!Import {
    const files = try a.alloc(File, package.files.len);
    for (package.files.slice(), files) |f, *to| to.* = .{ .path = f.path.slice(), .data = f.data.slice() };
    const wrs = try a.alloc([]const u8, package.plugin.wrs.len);
    for (package.plugin.wrs.slice(), wrs) |s, *to| to.* = s.slice();
    return .{ .title = package.plugin.title.slice(), .files = files, .wrs = wrs, .depends = package.plugin.depends.slice(), .needs = package.needs.slice() };
}

/// It has no files.
pub fn isEmpty(e: *const Edits) bool {
    return e.project().list("", "").len == 0;
}

/// The paths of files that are in both but differ, allocated with `a`.
pub fn clashes(e: *const Edits, a: Allocator, in: Import) ![]const []const u8 {
    const here = try e.all(a);
    var out: std.ArrayList([]const u8) = .empty;
    for (in.files) |f| for (here) |mine| {
        if (!std.ascii.eqlIgnoreCase(mine.path, f.path)) continue;
        if (!isApart(f.path) and !std.mem.eql(u8, mine.data, f.data)) try out.append(a, f.path);
    };
    return out.items;
}

/// Has the project be `in` and nothing else.
pub fn become(e: *Edits, in: Import) !void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    try e.replace(a, in.files);
    if (dataOf(in.files, plugin_file) == null) {
        try e.project().setPlugin(.{ .title = .from(in.title), .version = .from(unset_version), .wrs = .from(try strings(a, in.wrs)), .depends = .from(try a.dupe(W.Dependency, in.depends)) });
    }
    if (in.rows.len > 0) try e.api.addressList().replace(in.rows);
}

/// Adds what `in` has, its addresses in their own group. `takes` replaces files there already. Returns how many address names were taken.
pub fn merge(e: *Edits, in: Import, takes: bool) !usize {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    var is = try e.plugin(a);
    var scripts: std.ArrayList([]const u8) = .empty;
    var depends: std.ArrayList(W.Dependency) = .empty;
    for (is.wrs.slice()) |s| try scripts.append(a, s.slice());
    try depends.appendSlice(a, is.depends.slice());
    const had = .{ scripts.items.len, depends.items.len };
    for (in.wrs) |s| try add(a, &scripts, s);
    for (in.depends) |d| try depend(a, &depends, d);

    var files: std.ArrayList(File) = .empty;
    try files.appendSlice(a, try e.all(a));
    for (in.files) |f| {
        if (isApart(f.path)) continue;
        for (files.items) |*mine| {
            if (!std.ascii.eqlIgnoreCase(mine.path, f.path)) continue;
            if (takes) mine.data = f.data;
            break;
        } else try files.append(a, f);
    }
    try e.replace(a, files.items);
    if (scripts.items.len > had[0] or depends.items.len > had[1]) {
        is.wrs = .from(try strings(a, scripts.items));
        is.depends = .from(depends.items);
        try e.project().setPlugin(is);
    }
    const list = e.api.addressList();
    if (in.rows.len > 0) return (try list.mergeRows(in.rows, in.title)).len;
    return if (dataOf(in.files, addresses_file)) |text| (try list.merge(text, in.title)).len else 0;
}

fn depend(a: Allocator, to: *std.ArrayList(W.Dependency), d: W.Dependency) !void {
    for (to.items) |x| if (std.mem.eql(u8, x.id.slice(), d.id.slice())) return;
    try to.append(a, d);
}

fn add(a: Allocator, paths: *std.ArrayList([]const u8), path: []const u8) !void {
    for (paths.items) |x| if (std.mem.eql(u8, x, path)) return;
    try paths.append(a, path);
}

/// Which of its files run with the game.
pub fn setWrs(e: *Edits, paths: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(e.a);
    defer arena.deinit();
    const a = arena.allocator();
    var is = try e.plugin(a);
    is.wrs = .from(try strings(a, paths));
    try e.project().setPlugin(is);
}

fn strings(a: Allocator, all_of: []const []const u8) ![]skry.String {
    const out = try a.alloc(skry.String, all_of.len);
    for (out, all_of) |*to, x| to.* = .from(x);
    return out;
}

// File operations, one at a time

pub const Doing = enum { save, revert, exportTo, import };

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

fn import(e: *Edits, path: []const u8) !void {
    e.imported = .{};
    _ = e.reading.reset(.free_all);
    e.imported = try e.importers.importFile(e.reading.allocator(), path);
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
        .import => e.import(e.path.items),
    };
    e.failed = if (result) null else |err| err;
    e.why.clearRetainingCapacity();
    if (e.failed) |err| e.why.appendSlice(e.a, rt.explanation(e.api.runtime(), err)) catch {};
}
