//! A log file. Lines are only queued, and a thread of ours writes them, so no one logging waits on the disk.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;

const File = @This();

/// How many logs a folder has, the one opened included.
pub const keep = 20;

const io = std.Io.Threaded.global_single_threaded.io();

gpa: std.mem.Allocator,
file: std.Io.File,

/// Guards `queue`, held only to add to it or swap it out.
lock: os.sync.Mutex = .{},

queue: std.ArrayList(u8) = .empty,

/// What the writer has taken from `queue`. Swapped with it, so its memory is reused.
writing: std.ArrayList(u8) = .empty,

/// Held while writing, so `flush` and the writer take turns.
write_lock: os.sync.Mutex = .{},

wake: os.sync.Signal = .{},
stopping: os.atomic.Value(bool) = .init(false),
writer: ?os.thread.Thread = null,

pub const Error = error{ OutOfMemory, CantOpen };

/// Opens `name` in `dir`, making its folders and deleting all but the newest other logs there. `gpa` is for queued lines and this, which `close` frees.
pub fn open(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) Error!*File {
    std.Io.Dir.cwd().createDirPath(io, dir) catch return error.CantOpen;
    prune(gpa, dir, name) catch {};
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    const file = std.Io.Dir.cwd().createFile(io, path, .{}) catch return error.CantOpen;
    errdefer file.close(io);
    const f = try gpa.create(File);
    f.* = .{ .gpa = gpa, .file = file };
    // Without it, lines are still written by `flush` and `close`
    f.writer = os.thread.spawn("wraith log", f, writeOut) catch null;
    return f;
}

/// Writes what's queued, then closes it.
pub fn close(f: *File) void {
    if (f.writer) |w| {
        f.stopping.store(true, .release);
        f.wake.set();
        w.join();
    }
    f.flush();
    f.file.close(io);
    f.queue.deinit(f.gpa);
    f.writing.deinit(f.gpa);
    f.gpa.destroy(f);
}

/// `HH:MM:SS.mmm level (scope): message`, at `at` from `os.time.unix` in local time. Dropped if out of memory.
pub fn write(f: *File, level: W.Level, at: i64, scope: []const u8, message: []const u8) void {
    f.lock.lock();
    defer f.lock.unlock();
    const ms: u64 = @intCast(@mod(os.time.localOf(at), std.time.ms_per_day));
    const start = f.queue.items.len;
    f.queue.print(f.gpa, "{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {s: <5} ({s}): {s}\n", .{ ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000, levelName(level), scope, message }) catch {
        f.queue.shrinkRetainingCapacity(start);
        return;
    };
    f.wake.set();
}

/// As is, like a heading.
pub fn writeRaw(f: *File, text: []const u8) void {
    f.lock.lock();
    defer f.lock.unlock();
    f.queue.appendSlice(f.gpa, text) catch return;
    f.wake.set();
}

/// Writes what's queued, on this thread.
pub fn flush(f: *File) void {
    f.write_lock.lock();
    defer f.write_lock.unlock();
    {
        f.lock.lock();
        defer f.lock.unlock();
        std.mem.swap(std.ArrayList(u8), &f.queue, &f.writing);
    }
    defer f.writing.clearRetainingCapacity();
    f.file.writeStreamingAll(io, f.writing.items) catch {};
}

fn writeOut(f: *File) void {
    while (true) {
        _ = f.wake.wait(null);
        if (f.stopping.load(.acquire)) return;
        f.flush();
    }
}

fn levelName(level: W.Level) []const u8 {
    return if (level == .err) "error" else std.enums.tagName(W.Level, level) orelse "?";
}

/// All but the newest `keep - 1` `.log` files in `dir`, other than `except`. One open elsewhere stays.
fn prune(gpa: std.mem.Allocator, dir_path: []const u8, except: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    const Log = struct { name: []const u8, mtime: i96 };
    var logs: std.ArrayList(Log) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".log")) continue;
        if (std.ascii.eqlIgnoreCase(entry.name, except)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        try logs.append(arena, .{ .name = try arena.dupe(u8, entry.name), .mtime = stat.mtime.nanoseconds });
    }
    if (logs.items.len < keep) return;
    std.mem.sort(Log, logs.items, {}, struct {
        fn newerFirst(_: void, a: Log, b: Log) bool {
            return a.mtime > b.mtime;
        }
    }.newerFirst);
    for (logs.items[keep - 1 ..]) |old| dir.deleteFile(io, old.name) catch {};
}

const tests = struct {
    const testing = std.testing;

    test "writes what's queued, whole, and keeps the newest" {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const dir = try std.fs.path.join(testing.allocator, &.{ root, "logs", "example" });
        defer testing.allocator.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        for (0..keep + 2) |i| {
            const name = try std.fmt.allocPrint(testing.allocator, "{s}\\old-{d}.log", .{ dir, i });
            defer testing.allocator.free(name);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = "" });
        }

        const f = try open(testing.allocator, dir, "example-1.log");
        const long: [10_000]u8 = @splat('x');
        f.write(.info, 0, "example", "one");
        f.write(.err, 0, "example.plugin", &long);
        f.close();

        var opened = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        defer opened.close(io);
        const text = try opened.readFileAlloc(io, "example-1.log", testing.allocator, .unlimited);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "info  (example): one\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "error (example.plugin): " ++ long ++ "\n") != null);

        var logs: usize = 0;
        var it = opened.iterate();
        while (try it.next(io)) |e| {
            if (std.mem.endsWith(u8, e.name, ".log")) logs += 1;
        }
        try testing.expectEqual(keep, logs);
    }
};

test {
    _ = tests;
}
