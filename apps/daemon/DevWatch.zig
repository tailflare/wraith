//! Reloads dev plugins as they're rebuilt. Told of changes in the dev folders, it waits till they've been quiet for half
//! a second, so a build still being written isn't loaded. A folder that can't be watched is checked every 5 seconds.
//! Runs as a task of the daemon's, till `stop`.

const std = @import("std");
const os = @import("lib_os");
const plugins = @import("shared_plugins");
const Daemon = @import("Daemon.zig");

const log = std.log.scoped(.daemon);

const DevWatch = @This();

d: *Daemon,

/// Null if the system couldn't make one, so every folder is checked.
watch: ?os.Watch = null,
stopping: os.atomic.Value(bool) = .init(false),

/// The dev folders changed, so they're watched again.
moved: os.atomic.Value(bool) = .init(false),

// Only on its task
folders: std.ArrayList(Folder) = .empty,
stamps: std.ArrayList(Stamp) = .empty,
changed_at: ?u64 = null,
checked_at: u64 = 0,

const settle_ns = 500 * std.time.ns_per_ms;
const check_ns = 5 * std.time.ns_per_s;

const Folder = struct {
    path: []const u8,

    /// Null while it can't be watched.
    key: ?u64,
};

/// A build's files as last seen.
const Stamp = struct { folder: []const u8, id: []const u8, stamp: u64 };

/// What builds aren't searched for in, like build caches and version control.
const skipped = [_][]const u8{ ".git", ".hg", ".svn", "node_modules", ".zig-cache", "zig-pkg", "target", "obj", ".vs", ".vscode", ".idea" };

pub fn init(d: *Daemon) DevWatch {
    return .{ .d = d, .watch = os.Watch.init(d.gpa) catch null };
}

/// Once `run` has returned.
pub fn deinit(w: *DevWatch) void {
    w.forget();
    w.folders.deinit(w.d.gpa);
    w.forgetStamps();
    w.stamps.deinit(w.d.gpa);
    if (w.watch) |*x| x.deinit();
}

/// Ends `run`. Any thread.
pub fn stop(w: *DevWatch) void {
    w.stopping.store(true, .release);
    if (w.watch) |*x| x.stop();
}

/// The dev folders changed. Any thread.
pub fn again(w: *DevWatch) void {
    w.moved.store(true, .release);
    if (w.watch) |*x| x.stop();
}

pub fn run(w: *DevWatch) void {
    w.follow();
    w.check(false);
    while (!w.stopping.load(.acquire)) {
        const now = os.time.nanos();
        var wait: ?u64 = null;
        if (w.changed_at) |at| wait = settle_ns -| (now -| at);
        if (w.anyUnwatched()) wait = @min(wait orelse check_ns, check_ns -| (now -| w.checked_at));
        const ms: ?u32 = if (wait) |ns| @intCast(@min(ns / std.time.ns_per_ms, std.math.maxInt(u32) - 1)) else null;
        const event: os.Watch.Event = if (w.watch) |*x| x.wait(ms) else idle: {
            w.d.io().sleep(.fromMilliseconds(ms orelse (check_ns / std.time.ns_per_ms)), .awake) catch {};
            break :idle .timeout;
        };
        switch (event) {
            .changed => w.changed_at = os.time.nanos(),
            .lost => |key| {
                for (w.folders.items) |*f| if (f.key == key) {
                    f.key = null;
                };
                w.changed_at = os.time.nanos();
            },
            .stopped => if (w.moved.swap(false, .acq_rel)) {
                w.follow();
                w.check(false);
            },
            .timeout => {},
        }
        const after = os.time.nanos();
        if (w.changed_at) |at| if (after -| at >= settle_ns) {
            w.changed_at = null;
            w.check(true);
        };
        if (w.anyUnwatched() and after -| w.checked_at >= check_ns) {
            w.follow();
            w.check(true);
        }
    }
}

fn anyUnwatched(w: *const DevWatch) bool {
    for (w.folders.items) |f| if (f.key == null) return true;
    return false;
}

/// Watches the dev folders the settings have, and stops watching those they don't.
fn follow(w: *DevWatch) void {
    var arena: std.heap.ArenaAllocator = .init(w.d.gpa);
    defer arena.deinit();
    const listed = w.d.settings.devFolders(arena.allocator()) catch return;
    var i: usize = 0;
    while (i < w.folders.items.len) {
        const f = w.folders.items[i];
        if (indexOf(listed, f.path) != null) {
            i += 1;
            continue;
        }
        if (f.key) |key| if (w.watch) |*x| x.remove(key);
        w.d.gpa.free(f.path);
        _ = w.folders.swapRemove(i);
    }
    for (listed) |path| {
        const f = for (w.folders.items) |*f| {
            if (std.ascii.eqlIgnoreCase(f.path, path)) break f;
        } else add: {
            const copy = w.d.gpa.dupe(u8, path) catch continue;
            w.folders.append(w.d.gpa, .{ .path = copy, .key = null }) catch {
                w.d.gpa.free(copy);
                continue;
            };
            break :add &w.folders.items[w.folders.items.len - 1];
        };
        if (f.key != null) continue;
        f.key = if (w.watch) |*x| x.add(path) catch null else null;
        if (f.key == null) log.info("checking dev folder {s} every 5 seconds, as it can't be watched", .{path});
    }
}

fn forget(w: *DevWatch) void {
    for (w.folders.items) |f| w.d.gpa.free(f.path);
    w.folders.clearRetainingCapacity();
}

fn forgetStamps(w: *DevWatch) void {
    for (w.stamps.items) |s| {
        w.d.gpa.free(s.folder);
        w.d.gpa.free(s.id);
    }
    w.stamps.clearRetainingCapacity();
}

/// Stamps every dev build. If `act`, gives games their plugins again for a build that's new or gone, starting again
/// those rebuilt that reload.
fn check(w: *DevWatch, act: bool) void {
    w.checked_at = os.time.nanos();
    var arena: std.heap.ArenaAllocator = .init(w.d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = w.d.io();
    var found: std.ArrayList(plugins.Found) = .empty;
    for (w.folders.items) |f| plugins.scan(a, &w.d.unit, io, f.path, true, &found) catch return;
    var now: std.ArrayList(Stamp) = .empty;
    for (found.items) |f| if (f.read == .ok) now.append(a, .{ .folder = f.folder, .id = f.read.ok.id, .stamp = stampOf(a, io, f.folder) }) catch return;

    var rebuilt: std.ArrayList([]const u8) = .empty;
    var moved = now.items.len != w.stamps.items.len;
    for (now.items) |n| {
        const was = for (w.stamps.items) |s| {
            if (std.mem.eql(u8, s.folder, n.folder) and std.mem.eql(u8, s.id, n.id)) break s;
        } else {
            moved = true;
            continue;
        };
        if (was.stamp != n.stamp) rebuilt.append(a, n.id) catch return;
    }
    w.save(now.items);
    if (!act or (!moved and rebuilt.items.len == 0)) return;
    const how = w.d.settings.dev(a) catch return;
    var restart: std.ArrayList([]const u8) = .empty;
    for (rebuilt.items) |id| if (how.reloadsOf(id)) {
        log.info("reloading dev plugin {s}, as it was rebuilt", .{id});
        restart.append(a, id) catch return;
    };
    if (!moved and restart.items.len == 0) return;
    _ = w.d.reloadWith(.{ .some = restart.items }, null);
}

fn save(w: *DevWatch, now: []const Stamp) void {
    w.forgetStamps();
    for (now) |n| {
        const folder = w.d.gpa.dupe(u8, n.folder) catch return;
        const id = w.d.gpa.dupe(u8, n.id) catch {
            w.d.gpa.free(folder);
            return;
        };
        w.stamps.append(w.d.gpa, .{ .folder = folder, .id = id, .stamp = n.stamp }) catch {
            w.d.gpa.free(folder);
            w.d.gpa.free(id);
            return;
        };
    }
}

/// Its files' paths, sizes and times, hashed, past build caches and version control. 0 if it can't be read.
fn stampOf(a: std.mem.Allocator, io: std.Io, folder: []const u8) u64 {
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var hash: std.hash.Wyhash = .init(0);
    var walker = dir.walk(a) catch return 0;
    defer walker.deinit(io);
    while (walker.next(io) catch return 0) |e| {
        if (isSkipped(e.path)) continue;
        if (e.kind != .file) continue;
        const stat = dir.statFile(io, e.path, .{}) catch continue;
        hash.update(e.path);
        hash.update(std.mem.asBytes(&stat.size));
        hash.update(std.mem.asBytes(&stat.mtime.toNanoseconds()));
    }
    return hash.final();
}

fn isSkipped(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "\\/");
    while (parts.next()) |part| for (skipped) |s| if (std.ascii.eqlIgnoreCase(part, s)) return true;
    return false;
}

fn indexOf(list: []const []const u8, item: []const u8) ?usize {
    for (list, 0..) |x, i| if (std.ascii.eqlIgnoreCase(x, item)) return i;
    return null;
}

const testing = std.testing;

test "builds in skipped folders don't count" {
    try testing.expect(isSkipped("node_modules\\x\\y.js"));
    try testing.expect(isSkipped("a/.git/HEAD"));
    try testing.expect(!isSkipped("dist\\plugin.json"));
}
