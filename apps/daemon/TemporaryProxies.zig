//! Proxies only there while a game's started or runs. We keep them open, so Windows deletes them if we end. One still loaded then stays, so they're listed, for the next daemon to take out.

const std = @import("std");
const os = @import("lib_os");
const sys = os.sys;
const boot = @import("boot.zig");
const proxies = @import("proxies.zig");
const Folder = proxies.Folder;
const F = sys.Win32.Foundation;
const FileSystem = sys.Win32.Storage.FileSystem;

const log = std.log.scoped(.daemon);

const TemporaryProxies = @This();

gpa: std.mem.Allocator,
io: std.Io,

/// The list's file, ours.
path: []const u8,

lock: os.sync.Mutex = .{},
entries: std.ArrayList(Entry) = .empty,

/// Its store may start the game over, so one stays this long after.
after_ms: u32 = 30_000,

const Entry = struct {
    /// Ours.
    exe: []const u8,

    /// Null once let go, and for one an earlier daemon left.
    dll: ?F.HANDLE = null,
    said: ?F.HANDLE = null,

    /// The starts waiting on it.
    waits: u32 = 0,

    /// When its game was last seen running, or 0.
    seen: u64 = 0,

    fn close(e: *Entry) void {
        for ([_]*?F.HANDLE{ &e.dll, &e.said }) |h| {
            if (h.*) |open| _ = F.CloseHandle(open);
            h.* = null;
        }
    }
};

/// `path` is taken.
pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8) TemporaryProxies {
    var t: TemporaryProxies = .{ .gpa = gpa, .io = io, .path = path };
    t.read() catch |err| log.warn("can't read which proxies an earlier daemon left: {t}", .{err});
    return t;
}

pub fn deinit(t: *TemporaryProxies) void {
    for (t.entries.items) |*e| e.waits = 0;
    t.takeOut(true);
    for (t.entries.items) |*e| {
        e.close();
        t.gpa.free(e.exe);
    }
    t.entries.deinit(t.gpa);
    t.gpa.free(t.path);
}

/// Puts one in for a start, which ends with `letGo`. Nothing if the player's own is there.
pub fn take(t: *TemporaryProxies, folder: Folder, bin: []const u8, tell: proxies.Tell) boot.Error!void {
    t.lock.lock();
    defer t.lock.unlock();
    const at = t.indexOf(folder.exe) orelse at: {
        if (try folder.find() != null) return;
        const exe = t.gpa.dupe(u8, folder.exe) catch return error.Failed;
        t.entries.append(t.gpa, .{ .exe = exe }) catch {
            t.gpa.free(exe);
            return error.Failed;
        };
        // First, in case we end before it's held
        t.write() catch |err| log.warn("can't list the proxy beside {s}, so it may be left there: {t}", .{ exe, err });
        break :at t.entries.items.len - 1;
    };
    const e = &t.entries.items[at];
    if (e.dll == null) put(e, folder, bin, tell) catch |err| {
        if (e.waits == 0) t.takeOut(false);
        return err;
    };
    e.waits += 1;
}

fn put(e: *Entry, folder: Folder, bin: []const u8, tell: proxies.Tell) boot.Error!void {
    // Left by an earlier daemon and loaded, so only what it reads is missing
    if (isRunning(folder.a, e.exe) and try folder.find() != null) {
        try folder.say(tell);
    } else {
        const p = try folder.put(bin, tell, null);
        e.dll = try hold(folder.a, try folder.dllPath(p.dll));
    }
    if (e.said == null) e.said = try hold(folder.a, try folder.saidPath());
}

/// The start's over, and its game may be running.
pub fn letGo(t: *TemporaryProxies, exe: []const u8) void {
    t.lock.lock();
    defer t.lock.unlock();
    const e = &t.entries.items[t.indexOf(exe) orelse return];
    e.waits -|= 1;
    t.takeOut(false);
}

/// About once a second. How many there are.
pub fn tick(t: *TemporaryProxies) usize {
    t.lock.lock();
    defer t.lock.unlock();
    if (t.entries.items.len > 0) t.takeOut(false);
    return t.entries.items.len;
}

pub fn has(t: *TemporaryProxies, exe: []const u8) bool {
    t.lock.lock();
    defer t.lock.unlock();
    return t.indexOf(exe) != null;
}

/// Takes out `exe`'s, for one that stays. `Denied` while it's used.
pub fn forget(t: *TemporaryProxies, exe: []const u8) boot.Error!void {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    t.lock.lock();
    defer t.lock.unlock();
    const at = t.indexOf(exe) orelse return;
    if (t.entries.items[at].waits > 0 or isRunning(arena.allocator(), exe)) return error.Denied;
    t.entries.items[at].seen = 0;
    t.takeOut(false);
    if (t.indexOf(exe) != null) return error.Denied;
}

/// Those whose games have ended, or `now` without waiting to see if they start over. One that can't go yet is tried again. Under the lock.
fn takeOut(t: *TemporaryProxies, now: bool) void {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    var changed = false;
    var i: usize = 0;
    while (i < t.entries.items.len) {
        const e = &t.entries.items[i];
        i += 1;
        if (e.waits > 0) continue;
        if (isRunning(arena.allocator(), e.exe)) {
            e.seen = os.time.nanos();
            continue;
        }
        if (!now and e.seen != 0 and os.time.nanos() - e.seen < @as(u64, t.after_ms) * std.time.ns_per_ms) continue;
        e.close();
        const folder: Folder = .{ .a = arena.allocator(), .io = t.io, .exe = e.exe };
        folder.clear() catch |err| {
            log.info("can't take the proxy beside {s} out yet: {t}", .{ e.exe, err });
            continue;
        };
        i -= 1;
        t.gpa.free(t.entries.orderedRemove(i).exe);
        changed = true;
    }
    if (changed) t.write() catch |err| log.warn("can't list the proxies in games' folders: {t}", .{err});
}

fn indexOf(t: *TemporaryProxies, exe: []const u8) ?usize {
    for (t.entries.items, 0..) |e, i| if (os.path.same(e.exe, exe)) return i;
    return null;
}

/// Also if it can't be told, as one in use has to stay.
fn isRunning(a: std.mem.Allocator, exe: []const u8) bool {
    return (boot.pidOfExe(a, exe) catch return true) != null;
}

/// Opens it so Windows deletes it once closed. Others can still read and load it.
fn hold(a: std.mem.Allocator, path: []const u8) boot.Error!F.HANDLE {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(a, path) catch return error.Failed;
    const access: FileSystem.FILE_ACCESS_RIGHTS = .{ .DELETE = true };
    const file = FileSystem.CreateFileW(wide, @bitCast(access), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true, .FILE_SHARE_DELETE = true }, null, .OPEN_EXISTING, .{ .FILE_FLAG_DELETE_ON_CLOSE = true }, sys.none(F.HANDLE));
    return if (file == F.INVALID_HANDLE_VALUE) error.Denied else file;
}

fn read(t: *TemporaryProxies) !void {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = std.Io.Dir.cwd().readFileAlloc(t.io, t.path, a, .limited(1 << 20)) catch |err| return if (err == error.FileNotFound) {} else err;
    for (try std.json.parseFromSliceLeaky([]const []const u8, a, text, .{})) |exe| {
        const copy = try t.gpa.dupe(u8, exe);
        errdefer t.gpa.free(copy);
        try t.entries.append(t.gpa, .{ .exe = copy });
    }
}

fn write(t: *TemporaryProxies) !void {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const exes = try a.alloc([]const u8, t.entries.items.len);
    for (t.entries.items, exes) |e, *to| to.* = e.exe;
    try cwd.createDirPath(t.io, std.fs.path.dirname(t.path).?);
    try cwd.writeFile(t.io, .{ .sub_path = t.path, .data = try std.json.Stringify.valueAlloc(a, exes, .{ .whitespace = .indent_2 }) });
}

const tests = struct {
    const testing = std.testing;

    test "one's there for as long as it's needed, and one left by an earlier daemon goes" {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const exe = try proxies.stage(a, tmp.dir, top);
        const bin = try std.fs.path.join(a, &.{ top, "wraith" });
        const folder: Folder = .{ .a = a, .io = io, .exe = exe };
        const tell: proxies.Tell = .{ .where = "C:\\example", .log = try std.fs.path.join(a, &.{ top, "logs", "proxy.log" }) };
        const list = try std.fs.path.join(a, &.{ top, "machine", "proxies.json" });

        var t: TemporaryProxies = .init(testing.allocator, io, try testing.allocator.dupe(u8, list));
        defer t.deinit();
        try t.take(folder, bin, tell);
        try t.take(folder, bin, tell);
        try testing.expectEqual(.version, (try folder.find()).?.dll);
        try testing.expect(t.has(exe));
        try testing.expectError(error.Denied, t.forget(exe));
        t.letGo(exe);
        try testing.expectEqual(1, t.tick());
        t.letGo(exe);
        try testing.expectEqual(0, t.tick());
        try testing.expectEqual(null, try folder.find());
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "game/wraith_path.txt", .{}));

        // The player's own stays
        _ = try folder.put(bin, tell, null);
        try t.take(folder, bin, tell);
        try testing.expect(!t.has(exe));
        t.letGo(exe);
        try testing.expect(try folder.find() != null);

        // As if that was left by a daemon that ended with its game running
        try tmp.dir.writeFile(io, .{ .sub_path = "machine/proxies.json", .data = try std.json.Stringify.valueAlloc(a, &[_][]const u8{exe}, .{}) });
        var after: TemporaryProxies = .init(testing.allocator, io, try testing.allocator.dupe(u8, list));
        defer after.deinit();
        try testing.expect(after.has(exe));
        try testing.expectEqual(0, after.tick());
        try testing.expectEqual(null, try folder.find());
    }
};

test {
    _ = tests;
}
