//! The runtime's or daemon's log, in memory, where old entries are dropped past a limit, and once opened in a file.

const std = @import("std");
const os = @import("lib_os");
const crash = @import("shared_crash");
const W = @import("wraith").Wraith;

const Log = @This();

pub const File = @import("File.zig");

a: std.mem.Allocator,
lock: os.atomic.SpinLock = .{},
entries: std.Deque(Entry) = .empty,

/// How many entries were dropped, so `since` still counts right.
gone: u64 = 0,

/// Bytes of them all, and the most they can be.
size: u64 = 0,
limit: u64 = 1 << 20,

/// Lower levels aren't written.
lowest: W.Level = .trace,

/// Whether an error's been written.
failed: os.atomic.Value(bool) = .init(false),

/// For a crash's report.
recent: crash.Recent = .{},

/// Set as each entry's written.
listener: ?*os.sync.Signal = null,

/// Where each entry's written too, once opened.
file: ?*File = null,

pub const Entry = struct {
    level: W.Level,

    /// Unix milliseconds.
    at: i64 = 0,

    /// Who wrote it: a plugin's id, or a part of Wraith.
    scope: []const u8,

    message: []const u8,

    fn bytes(e: Entry) u64 {
        return @sizeOf(Entry) + e.scope.len + e.message.len;
    }

    fn free(e: Entry, a: std.mem.Allocator) void {
        a.free(e.scope);
        a.free(e.message);
    }
};

pub fn init(a: std.mem.Allocator) Log {
    return .{ .a = a };
}

pub fn deinit(l: *Log) void {
    l.closeFile();
    while (l.entries.popFront()) |e| e.free(l.a);
    l.entries.deinit(l.a);
}

/// Adds `message` under `scope`. Dropped if out of memory.
pub fn write(l: *Log, level: W.Level, scope: []const u8, message: []const u8) void {
    if (@backingInt(level) > @backingInt(l.lowest)) return;
    const s = l.a.dupe(u8, scope) catch return;
    const m = l.a.dupe(u8, message) catch return l.a.free(s);
    l.lock.lock();
    defer l.lock.unlock();
    const e: Entry = .{ .level = level, .at = os.time.unix(), .scope = s, .message = m };
    l.entries.pushBack(l.a, e) catch return e.free(l.a);
    if (level == .err) l.failed.store(true, .release);
    l.recent.add(std.enums.tagName(W.Level, level) orelse "?", s, m);
    if (l.file) |f| f.write(level, e.at, s, m);
    l.size += e.bytes();
    l.trim();
    if (l.listener) |w| w.set();
}

/// As `write`, formatted.
pub fn print(l: *Log, level: W.Level, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(l.a, fmt, args) catch return;
    defer l.a.free(message);
    l.write(level, scope, message);
}

/// Under its lock. The newest stays, however long it is.
fn trim(l: *Log) void {
    while (l.size > l.limit and l.entries.len > 1) {
        const e = l.entries.popFront().?;
        l.size -= e.bytes();
        l.recent.forget(l.gone);
        l.gone += 1;
        e.free(l.a);
    }
}

/// Writes to `name` in `dir` from here on, after `heading` and the entries so far.
pub fn openFile(l: *Log, dir: []const u8, name: []const u8, heading: []const u8) File.Error!void {
    const f = try File.open(l.a, dir, name);
    const t = os.time.local();
    const line = std.fmt.allocPrint(l.a, "--- {s}, {d}-{d:0>2}-{d:0>2} ---\n", .{ heading, t.year, t.month, t.day }) catch null;
    defer if (line) |text| l.a.free(text);
    if (line) |text| f.writeRaw(text);
    const old = old: {
        l.lock.lock();
        defer l.lock.unlock();
        // Under the lock, so none come between those and what's new
        for (0..l.entries.len) |i| {
            const e = l.entries.at(i);
            f.write(e.level, e.at, e.scope, e.message);
        }
        defer l.file = f;
        break :old l.file;
    };
    if (old) |o| o.close();
}

/// Writes what's queued and stops writing to it.
pub fn closeFile(l: *Log) void {
    const f = f: {
        l.lock.lock();
        defer l.lock.unlock();
        defer l.file = null;
        break :f l.file orelse return;
    };
    f.close();
}

pub fn setLimit(l: *Log, bytes: u64) void {
    l.lock.lock();
    defer l.lock.unlock();
    l.limit = bytes;
    l.trim();
}

/// Where Wraith's own `std.log` goes, or null.
pub var for_std: os.atomic.Value(?*Log) = .init(null);

/// `std_options.logFn`, each scope under `wraith`.
pub fn fromStd(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    const l = for_std.load(.acquire) orelse return;
    l.print(switch (level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .debug,
    }, "wraith." ++ @tagName(scope), fmt, args);
}

/// Entry `i`, valid until it's dropped for space. Null if it isn't written yet.
pub fn at(l: *Log, i: usize) ?Entry {
    l.lock.lock();
    defer l.lock.unlock();
    return if (i < l.entries.len) l.entries.at(i) else null;
}

/// A page from `from`, in `a`. See `Wraith.Log.since`.
pub fn since(l: *Log, a: std.mem.Allocator, from: u64) error{OutOfMemory}!W.LogPage {
    l.lock.lock();
    defer l.lock.unlock();
    const start: usize = @intCast(@min(from -| l.gone, l.entries.len));
    var end = start;
    var text: usize = 0;
    while (end < l.entries.len and end - start < page and text < page_text) : (end += 1) {
        const e = l.entries.at(end);
        text += e.scope.len + e.message.len;
    }
    if (end == start) return .{ .entries = .empty, .next = l.gone + start };
    const out = try a.alloc(W.LogEntry, end - start);
    for (out, start..) |*to, i| {
        const e = l.entries.at(i);
        to.* = .{ .level = e.level, .at = e.at, .scope = .from(try utf8(a, e.scope)), .message = .from(try utf8(a, e.message)) };
    }
    return .{ .entries = .from(out), .next = l.gone + end };
}

/// A copy of `text`, with `�` for what isn't UTF-8, which JSON can't have.
fn utf8(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return if (std.unicode.utf8ValidateSlice(text)) a.dupe(u8, text) else std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(text)});
}

/// Sets `wake` on every new entry. With null, stops, and waits for any that's being set.
pub fn listen(l: *Log, wake: ?*os.sync.Signal) void {
    l.lock.lock();
    defer l.lock.unlock();
    l.listener = wake;
    if (wake) |w| w.set();
}

/// How many `since` gives at once, fewer once they have this much text.
pub const page = 512;
const page_text = 64 << 10;

const tests = struct {
    test "what isn't UTF-8 is read as it can be" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var l: Log = .init(std.testing.allocator);
        defer l.deinit();
        l.write(.info, "example", "caf\xe9");
        const read = try l.since(arena.allocator(), 0);
        try std.testing.expectEqualStrings("caf�", read.entries.slice()[0].message.slice());
    }
};

test {
    _ = tests;
    _ = File;
}
