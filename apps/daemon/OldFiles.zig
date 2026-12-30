//! Deletes old logs and crash reports, as a game's own are only thinned out while it's played.

const std = @import("std");
const os = @import("lib_os");
const Roots = @import("shared_core").Roots;
const Daemon = @import("Daemon.zig");

const log = std.log.scoped(.daemon);

const OldFiles = @This();

/// How often it looks, from when the daemon starts.
const check_every_ns = std.time.ns_per_day;

/// How long since they were last written.
const oldest_ns = 30 * std.time.ns_per_day;

daemon: *Daemon,

/// `os.time.nanos` at the last look, none at first.
checked: ?u64 = null,

/// On the daemon's thread, about once a second.
pub fn tick(o: *OldFiles) void {
    const now = os.time.nanos();
    if (o.checked) |last| if (now -| last < check_every_ns) return;
    o.checked = now;
    const d = o.daemon;
    Daemon.begin(&d.group, d.io(), clean, .{d}) catch {};
}

fn clean(d: *Daemon) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const n = deleteIn(arena.allocator(), d.io(), d.options.roots, std.Io.Clock.real.now(d.io()).nanoseconds - oldest_ns) catch |err| return log.warn("can't delete old logs and crash reports: {t}", .{err});
    if (n > 0) log.info("deleted {d} old files of logs and crash reports", .{n});
}

/// Those last written before `before`, and how many went.
fn deleteIn(a: std.mem.Allocator, io: std.Io, roots: Roots, before: i96) !usize {
    var n = try deleteFrom(io, try roots.logs(a, null), .logs, before);
    for ([_]struct { []const u8, Kind }{ .{ try roots.gameLogs(a), .logs }, .{ try roots.gameCrashes(a), .crashes } }) |in| {
        const path, const kind = in;
        var all = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer all.close(io);
        var it = all.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const deleted = try deleteFrom(io, try std.fs.path.join(a, &.{ path, entry.name }), kind, before);
            // Only goes if it's empty
            if (deleted > 0) all.deleteDir(io, entry.name) catch {};
            n += deleted;
        }
    }
    return n;
}

const Kind = enum {
    logs,
    crashes,

    fn has(k: Kind, name: []const u8) bool {
        return switch (k) {
            .logs => std.ascii.endsWithIgnoreCase(name, ".log"),
            .crashes => std.mem.find(u8, name, "-crash.") != null,
        };
    }
};

/// Those in `path` last written before `before`. One that's open stays.
fn deleteFrom(io: std.Io, path: []const u8, kind: Kind, before: i96) !usize {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !kind.has(entry.name)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        if (stat.mtime.nanoseconds >= before) continue;
        dir.deleteFile(io, entry.name) catch continue;
        n += 1;
    }
    return n;
}

const tests = struct {
    const testing = std.testing;

    test "old logs and crash reports go, with the folders they leave empty, and nothing else does" {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const roots: Roots = .in(try tmp.dir.realPathFileAlloc(io, ".", a));
        try testing.expectEqual(0, try deleteIn(a, io, roots, 0));

        const old = [_][]const u8{
            "logs/wraith/wraith-daemon-1.log",
            "logs/games/old/old-1.log",
            "logs/games/played/played-1.log",
            "crashes/old/old-1-crash.txt",
            "crashes/old/old-1-crash.json",
            "crashes/old/old-1-crash.dmp",
        };
        const not_ours = [_][]const u8{ "logs/games/played/notes.txt", "elsewhere/old-1.log" };
        const new = [_][]const u8{ "logs/wraith/wraith-daemon-2.log", "logs/games/played/played-2.log", "crashes/played/played-1-crash.dmp" };
        for (old ++ not_ours) |f| try write(tmp.dir, f);
        // Files' times are only as fine as Windows' clock ticks
        os.thread.sleepMs(50);
        const between = std.Io.Clock.real.now(io).nanoseconds;
        os.thread.sleepMs(50);
        for (new) |f| try write(tmp.dir, f);

        try testing.expectEqual(old.len, try deleteIn(a, io, roots, between));
        for (old ++ [_][]const u8{ "logs/games/old", "crashes/old" }) |f| try testing.expectError(error.FileNotFound, tmp.dir.access(io, f, .{}));
        for (not_ours ++ new) |f| try tmp.dir.access(io, f, .{});
    }

    fn write(dir: std.Io.Dir, path: []const u8) !void {
        try dir.createDirPath(testing.io, std.fs.path.dirname(path).?);
        try dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
};

test {
    _ = tests;
}
