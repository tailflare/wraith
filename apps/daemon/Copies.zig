//! Copies of plugins and the runtime that games load, so where they're installed or built is never held, and can be
//! replaced while games run. One folder for each run of the daemon, each copy in it numbered as it's made.

const std = @import("std");
const os = @import("lib_os");

const Copies = @This();

gpa: std.mem.Allocator,
io: std.Io,

/// This run's, `cache\wraith\loaded\<random>`. Ours.
folder: []const u8,

/// Guards what's below.
lock: os.sync.Mutex = .{},

/// The number the next copy has.
next: u32 = 1,
made: std.ArrayList(Copy) = .empty,

const Copy = struct {
    /// The folder it's a copy of, and of what files there, or all if empty. Ours.
    from: []const u8,
    files: []const []const u8,

    /// Its files' paths, sizes and times, hashed, as they were when it was made.
    stamp: u64,

    /// Ours.
    path: []const u8,
};

/// Clears what earlier runs left in `loaded`, but for what games still hold, and makes this run's folder.
pub fn init(gpa: std.mem.Allocator, io: std.Io, loaded: []const u8) !Copies {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, loaded);
    {
        var dir = try cwd.openDir(io, loaded, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| if (e.kind == .directory) takeOut(gpa, io, loaded, e.name);
    }
    var random: [8]u8 = undefined;
    io.random(&random);
    const folder = try std.fs.path.join(gpa, &.{ loaded, &std.fmt.bytesToHex(random, .lower) });
    errdefer gpa.free(folder);
    try cwd.createDirPath(io, folder);
    return .{ .gpa = gpa, .io = io, .folder = folder };
}

/// Takes out this run's folder, unless a game still holds some of it, which the next run clears.
pub fn deinit(c: *Copies) void {
    takeOut(c.gpa, c.io, std.fs.path.dirname(c.folder) orelse ".", std.fs.path.basename(c.folder));
    for (c.made.items) |x| c.free(x);
    c.made.deinit(c.gpa);
    c.gpa.free(c.folder);
}

fn free(c: *Copies, x: Copy) void {
    c.gpa.free(x.from);
    for (x.files) |f| c.gpa.free(f);
    c.gpa.free(x.files);
    c.gpa.free(x.path);
}

/// Renamed first, so a folder something holds is left whole.
fn takeOut(gpa: std.mem.Allocator, io: std.Io, parent: []const u8, name: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    const from = std.fs.path.join(gpa, &.{ parent, name }) catch return;
    defer gpa.free(from);
    const gone = std.fmt.allocPrint(gpa, "{s}\\.{s}.gone", .{ parent, name }) catch return;
    defer gpa.free(gone);
    // One gone already is what's being taken out
    if (name[0] != '.') cwd.rename(from, cwd, gone, io) catch return;
    cwd.deleteTree(io, if (name[0] == '.') from else gone) catch {};
}

/// A copy of `from`, the folder, or only of `files` in it if any are given, named after `name`. Made again only if
/// a file of it changed. It's ours, and lasts till `sweep` takes it out.
pub fn of(c: *Copies, from: []const u8, files: []const []const u8, name: []const u8) ![]const u8 {
    const stamp = try c.stampOf(from, files);
    c.lock.lock();
    defer c.lock.unlock();
    for (c.made.items) |x| if (x.stamp == stamp and std.mem.eql(u8, x.from, from) and sameFiles(x.files, files)) return x.path;
    const path = try std.fmt.allocPrint(c.gpa, "{s}\\{s}-{d}", .{ c.folder, name, c.next });
    errdefer c.gpa.free(path);
    c.next += 1;
    try c.copy(from, files, path);
    const owned_files = try c.gpa.alloc([]const u8, files.len);
    var done: usize = 0;
    errdefer {
        for (owned_files[0..done]) |f| c.gpa.free(f);
        c.gpa.free(owned_files);
    }
    for (files, owned_files) |f, *o| {
        o.* = try c.gpa.dupe(u8, f);
        done += 1;
    }
    const owned_from = try c.gpa.dupe(u8, from);
    errdefer c.gpa.free(owned_from);
    try c.made.append(c.gpa, .{ .from = owned_from, .files = owned_files, .stamp = stamp, .path = path });
    return path;
}

/// The newest copy made of all of `from`, as it was then, or null if there's none.
pub fn last(c: *Copies, from: []const u8) ?[]const u8 {
    c.lock.lock();
    defer c.lock.unlock();
    var i = c.made.items.len;
    while (i > 0) {
        i -= 1;
        const x = c.made.items[i];
        if (x.files.len == 0 and std.mem.eql(u8, x.from, from)) return x.path;
    }
    return null;
}

fn sameFiles(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

/// Takes out each copy not in `used`, but for the newest of what's still there, which a game may be about to load.
/// One a game still holds is left, for the next sweep.
pub fn sweep(c: *Copies, used: []const []const u8) void {
    c.lock.lock();
    defer c.lock.unlock();
    var i: usize = 0;
    while (i < c.made.items.len) {
        const x = c.made.items[i];
        const in_use = for (used) |u| {
            if (std.mem.eql(u8, u, x.path)) break true;
        } else false;
        if (in_use or c.newest(i) or !c.tookOut(x.path)) {
            i += 1;
            continue;
        }
        c.free(c.made.orderedRemove(i));
    }
}

fn newest(c: *Copies, i: usize) bool {
    const x = c.made.items[i];
    for (c.made.items[i + 1 ..]) |y| if (std.mem.eql(u8, x.from, y.from) and sameFiles(x.files, y.files)) return false;
    std.Io.Dir.cwd().access(c.io, x.from, .{}) catch return false;
    return true;
}

/// Whether the copy at `path` could be taken out.
fn tookOut(c: *Copies, path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const away = std.fmt.allocPrint(c.gpa, "{s}\\.{s}.gone", .{ c.folder, std.fs.path.basename(path) }) catch return false;
    defer c.gpa.free(away);
    cwd.rename(path, cwd, away, c.io) catch return false;
    cwd.deleteTree(c.io, away) catch {};
    return true;
}

fn stampOf(c: *Copies, from: []const u8, files: []const []const u8) !u64 {
    var hash: std.hash.Wyhash = .init(0);
    var dir = try std.Io.Dir.cwd().openDir(c.io, from, .{ .iterate = true });
    defer dir.close(c.io);
    if (files.len > 0) {
        for (files) |f| add(&hash, f, dir.statFile(c.io, f, .{}) catch continue);
        return hash.final();
    }
    var walker = try dir.walk(c.gpa);
    defer walker.deinit(c.io);
    while (try walker.next(c.io)) |e| if (e.kind == .file) add(&hash, e.path, try dir.statFile(c.io, e.path, .{}));
    return hash.final();
}

fn add(hash: *std.hash.Wyhash, path: []const u8, stat: std.Io.File.Stat) void {
    hash.update(path);
    hash.update(std.mem.asBytes(&stat.size));
    hash.update(std.mem.asBytes(&stat.mtime.toNanoseconds()));
}

fn copy(c: *Copies, from: []const u8, files: []const []const u8, to: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, to);
    errdefer cwd.deleteTree(c.io, to) catch {};
    var source = try cwd.openDir(c.io, from, .{ .iterate = true });
    defer source.close(c.io);
    var dest = try cwd.openDir(c.io, to, .{});
    defer dest.close(c.io);
    if (files.len > 0) {
        // A file that isn't there, like a missing `.pdb`, is left out
        for (files) |f| source.copyFile(f, dest, f, c.io, .{ .make_path = true }) catch |err| if (err != error.FileNotFound) return err;
        return;
    }
    var walker = try source.walk(c.gpa);
    defer walker.deinit(c.io);
    while (try walker.next(c.io)) |e| switch (e.kind) {
        .directory => try dest.createDirPath(c.io, e.path),
        .file => try source.copyFile(e.path, dest, e.path, c.io, .{}),
        else => {},
    };
}

const testing = std.testing;

test "a copy's made once, again as what it's of changes, and taken out once unused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(top);
    try tmp.dir.createDirPath(io, "plugin/code");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/code/a.dll", .data = "one" });
    try tmp.dir.createDirPath(io, "loaded/old-run");
    const loaded = try std.fs.path.join(testing.allocator, &.{ top, "loaded" });
    defer testing.allocator.free(loaded);
    const from = try std.fs.path.join(testing.allocator, &.{ top, "plugin" });
    defer testing.allocator.free(from);

    var c: Copies = try .init(testing.allocator, io, loaded);
    defer c.deinit();
    // An earlier run's is cleared
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "loaded/old-run", .{}));
    const first = try c.of(from, &.{}, "example.tools");
    try testing.expectEqualStrings(first, try c.of(from, &.{}, "example.tools"));
    try testing.expect(std.mem.endsWith(u8, first, "example.tools-1"));

    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/code/a.dll", .data = "two!" });
    const second = try c.of(from, &.{}, "example.tools");
    try testing.expect(std.mem.endsWith(u8, second, "example.tools-2"));
    const sub = try std.fs.path.join(testing.allocator, &.{ second, "code", "a.dll" });
    defer testing.allocator.free(sub);
    try testing.expectEqual(4, (try std.Io.Dir.cwd().statFile(io, sub, .{})).size);

    // Only some files
    const some = try c.of(from, &.{"code/a.dll"}, "runtime");
    try testing.expect(std.mem.endsWith(u8, some, "runtime-3"));

    // The newest of each stays, unless what it's of is gone
    c.sweep(&.{});
    try testing.expectEqual(2, c.made.items.len);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, first, .{}));
    try tmp.dir.deleteTree(io, "plugin");
    c.sweep(&.{second});
    try testing.expectEqual(1, c.made.items.len);
    try testing.expectEqualStrings(second, c.made.items[0].path);
}
