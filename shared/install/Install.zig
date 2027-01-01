//! Wraith installed on this PC:
//!
//! - `Wraith.exe`: opens the launcher, and uninstalls.
//! - `bin\wraith.exe`: the `wraith` command, for PATH.
//! - `versions\<version>`: each version, and `current.txt` naming the one in use.
//!
//! The first two are copied from the version's `install` folder.

const std = @import("std");
const files = @import("lib_files");
const os = @import("lib_os");
const current = @import("current.zig");
const releases = @import("releases.zig");
const Why = @import("Why.zig");

const Install = @This();

pub const Error = Why.Error;

dir: []const u8,

pub const entry_name = "Wraith.exe";
pub const cli_dir = "bin";

const sep = std.fs.path.sep_str;

/// What `use` copies out of a version.
pub const copied = [_][]const u8{ entry_name, cli_dir ++ sep ++ "wraith.exe" };

/// A version needs this to be used.
const daemon_path = "bin" ++ sep ++ "wraith-daemon.exe";

/// Null for a dev build. `dir` is a slice of `programs`.
pub fn of(a: std.mem.Allocator, io: std.Io, programs: []const u8) error{OutOfMemory}!?Install {
    const versions = std.fs.path.dirname(std.fs.path.dirname(programs) orelse return null) orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(versions), current.versions)) return null;
    const i: Install = .{ .dir = std.fs.path.dirname(versions) orelse return null };
    a.free(try i.version(a, io) orelse return null);
    return i;
}

pub fn version(i: Install, a: std.mem.Allocator, io: std.Io) error{OutOfMemory}!?[]const u8 {
    return current.version(a, io, i.dir);
}

pub fn bin(i: Install, a: std.mem.Allocator, io: std.Io) error{OutOfMemory}!?[]const u8 {
    return current.bin(a, io, i.dir);
}

pub fn entry(i: Install, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(a, &.{ i.dir, entry_name });
}

pub fn cliDir(i: Install, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(a, &.{ i.dir, cli_dir });
}

pub const Report = struct {
    progress: releases.Progress = .{},

    /// The download is done, and unpacking starts.
    unpacking: ?struct { ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque) void } = null,
};

/// Does nothing if it's there already. Call `use` to switch to it. `a` is an arena.
pub fn add(i: Install, a: std.mem.Allocator, io: std.Io, source: releases.Source, r: releases.Release, report: Report, why: *Why) Error!void {
    const versions = try std.fs.path.join(a, &.{ i.dir, current.versions });
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, versions) catch |err| return why.fail("can't make {s}: {t}", .{ versions, err });
    var dir = cwd.openDir(io, versions, .{}) catch |err| return why.fail("can't open {s}: {t}", .{ versions, err });
    defer dir.close(io);
    if (dir.access(io, try std.fs.path.join(a, &.{ r.version, daemon_path }), .{})) |_| return else |_| {}

    const zip = try std.fmt.allocPrint(a, ".{s}.zip", .{r.version});
    const partial = try std.fmt.allocPrint(a, ".{s}.partial", .{r.version});
    defer dir.deleteFile(io, zip) catch {};
    try releases.downloadFramework(a, io, source, r, try std.fs.path.join(a, &.{ versions, zip }), report.progress, why);
    if (report.unpacking) |u| u.func(u.ctx);
    dir.deleteTree(io, partial) catch {};
    defer dir.deleteTree(io, partial) catch {};
    unzip(io, dir, zip, partial) catch |err| return why.fail("can't unpack Wraith {s}: {t}", .{ r.version, err });
    dir.access(io, try std.fs.path.join(a, &.{ partial, daemon_path }), .{}) catch return why.fail("Wraith {s} has no {s}", .{ r.version, daemon_path });
    // Without a daemon it's incomplete
    dir.deleteTree(io, r.version) catch {};
    // Antivirus may still be reading the new files
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        dir.rename(partial, dir, r.version, io) catch |err| {
            if (tries == 40) return why.fail("can't put Wraith {s} in place: {t}", .{ r.version, err });
            io.sleep(.fromMilliseconds(250), .awake) catch return why.fail("stopped", .{});
            continue;
        };
        return;
    }
}

/// `zip`, a path in `dir`, into the folder `to`.
pub fn unzip(io: std.Io, dir: std.Io.Dir, zip: []const u8, to: []const u8) !void {
    const file = try dir.openFile(io, zip, .{});
    defer file.close(io);
    var buf: [16 << 10]u8 = undefined;
    var reader = file.reader(io, &buf);
    var out = try dir.createDirPathOpen(io, to, .{});
    defer out.close(io);
    try std.zip.extract(out, &reader, .{});
}

/// `v` must be added first. `a` is an arena.
pub fn use(i: Install, a: std.mem.Allocator, io: std.Io, v: []const u8, why: *Why) Error!void {
    const cwd = std.Io.Dir.cwd();
    for (copied) |path| {
        const from = try std.fs.path.join(a, &.{ i.dir, current.versions, v, "install", path });
        const to = try std.fs.path.join(a, &.{ i.dir, path });
        cwd.createDirPath(io, std.fs.path.dirname(to).?) catch {};
        try setAside(a, io, to, why);
        cwd.copyFile(from, cwd, to, io, .{}) catch |err| return why.fail("can't write {s}: {t}", .{ to, err });
    }
    // Last and atomic, so readers get the old version or the new
    const path = try std.fs.path.join(a, &.{ i.dir, current.versions, current.name });
    files.writeOne(io, path, v) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
}

/// Renames `file`, which works while it's running, unlike replacing it. `a` is an arena.
fn setAside(a: std.mem.Allocator, io: std.Io, file: []const u8, why: *Why) Error!void {
    const cwd = std.Io.Dir.cwd();
    // Older ones may still be running too
    var n: u32 = 0;
    const old = while (true) : (n += 1) {
        const old = try std.fmt.allocPrint(a, "{s}.old{d}", .{ file, n });
        cwd.deleteFile(io, old) catch |err| if (err != error.FileNotFound) {
            if (n == 100) return why.fail("can't delete {s}: {t}", .{ old, err });
            continue;
        };
        break old;
    };
    os.path.move(a, file, old) catch |err| switch (err) {
        error.NotFound => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => return why.fail("can't replace {s}: {t}", .{ file, err }),
    };
}

/// Deletes other versions and update leftovers. Files in use wait for the next time. `a` is an arena.
pub fn clean(i: Install, a: std.mem.Allocator, io: std.Io) error{OutOfMemory}!void {
    const v = try i.version(a, io) orelse return;
    const versions = try std.fs.path.join(a, &.{ i.dir, current.versions });
    const there = try listed(a, io, versions, .directory);
    var dir = std.Io.Dir.cwd().openDir(io, versions, .{}) catch return;
    defer dir.close(io);
    for (there) |name| {
        if (std.mem.eql(u8, name, v)) continue;
        const hidden = name[0] == '.';
        // Only ours
        if (!hidden and !current.isVersion(name)) continue;
        // Renaming fails while any file is open, so running programs don't lose theirs
        const old = if (hidden) name else try std.fmt.allocPrint(a, ".{s}.old", .{name});
        if (!hidden) dir.rename(name, dir, old, io) catch continue;
        // Finish deleting even if cancelled
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        dir.deleteTree(io, old) catch {};
    }
    for (copied) |path| {
        const whole = try std.fs.path.join(a, &.{ i.dir, path });
        const folder = std.fs.path.dirname(whole).?;
        const prefix = try std.fmt.allocPrint(a, "{s}.old", .{std.fs.path.basename(path)});
        for (try listed(a, io, folder, .file)) |name| if (std.mem.startsWith(u8, name, prefix)) {
            std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ folder, name })) catch {};
        }
    }
}

fn listed(a: std.mem.Allocator, io: std.Io, folder: []const u8, kind: std.Io.File.Kind) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| if (e.kind == kind) try out.append(a, try a.dupe(u8, e.name));
    return out.items;
}
