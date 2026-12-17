//! Cached signature results, saved per game and module build. Matches are checked again before use. Any thread.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const Fibers = @import("host_fibers").Fibers;
const atomic = os.atomic;

const SigCache = @This();

const log = std.log.scoped(.sigs);

const header = "wraith sigs 1";

/// Saves after this long without changes.
const quiet_ns = 2 * std.time.ns_per_s;

gpa: std.mem.Allocator,
fibers: *Fibers,
path: []const u8,
hooks: mem.scans.Cache,
lock: os.sync.Mutex = .{},

/// By key, which is ours.
hits: std.hash_map.String(Hit) = .empty,

/// Goes up with `hits`. Used as a futex.
changes: atomic.Value(u32) = .init(0),

/// `changes` as last saved.
saved: u32 = 0,
saving: Fibers.Group = .{},

const Hit = struct {
    /// In its module.
    offset: usize,
    source: mem.CodeSource,
};

/// Reads the file at `path`, if it exists, and uses it for scans until `close`. Don't move it after this.
pub fn open(c: *SigCache, gpa: std.mem.Allocator, fibers: *Fibers, path: []const u8) error{OutOfMemory}!void {
    c.* = .{ .gpa = gpa, .fibers = fibers, .path = try gpa.dupe(u8, path), .hooks = .{ .context = c, .lookup = lookup, .remember = remember } };
    errdefer c.free();
    try c.load();
    try c.saving.start(fibers, c, keepSaved);
    _ = mem.scans.setCache(&c.hooks);
}

/// Call when nothing is scanning. Saves the rest.
pub fn close(c: *SigCache) void {
    _ = mem.scans.setCache(null);
    c.saving.cancel(c.fibers);
    c.save();
    c.free();
}

fn free(c: *SigCache) void {
    var keys = c.hits.keyIterator();
    while (keys.next()) |k| c.gpa.free(k.*);
    c.hits.deinit(c.gpa);
    c.gpa.free(c.path);
}

fn lookup(context: *anyopaque, start: usize, len: usize, pattern: []const u8, first_match: bool) ?mem.scans.Hit {
    const c: *SigCache = @ptrCast(@alignCast(context));
    const key, const base = (c.keyOf(start, len, pattern, first_match) catch return null) orelse return null;
    defer c.gpa.free(key);
    c.lock.lock();
    defer c.lock.unlock();
    const hit = c.hits.get(key) orelse return null;
    return .{ .at = base + hit.offset, .source = hit.source };
}

fn remember(context: *anyopaque, start: usize, len: usize, pattern: []const u8, first_match: bool, hit: ?mem.scans.Hit) void {
    const c: *SigCache = @ptrCast(@alignCast(context));
    const key, const base = (c.keyOf(start, len, pattern, first_match) catch return) orelse return;
    defer c.gpa.free(key);
    c.lock.lock();
    defer c.lock.unlock();
    if (hit) |h| {
        c.put(key, .{ .offset = h.at - base, .source = h.source }) catch return;
    } else c.gpa.free((c.hits.fetchRemove(key) orelse return).key);
    c.changed();
}

/// Under the lock.
fn put(c: *SigCache, key: []const u8, hit: Hit) error{OutOfMemory}!void {
    const copy = try c.gpa.dupe(u8, key);
    errdefer c.gpa.free(copy);
    const entry = try c.hits.getOrPut(c.gpa, copy);
    if (entry.found_existing) c.gpa.free(copy);
    entry.value_ptr.* = hit;
}

fn changed(c: *SigCache) void {
    _ = c.changes.fetchAdd(1, .release);
    c.fibers.futexWake(&c.changes.raw, 1);
}

/// A key from the module and its build, the range inside it, and the sig.
fn keyOf(c: *SigCache, start: usize, len: usize, pattern: []const u8, first_match: bool) error{OutOfMemory}!?struct { []u8, usize } {
    const module = mem.Module.containing(start) catch return null;
    const build = Build.of(module.base) orelse return null;
    const name = try module.name(c.gpa) orelse return null;
    defer c.gpa.free(name);
    return .{ try std.fmt.allocPrint(c.gpa, "{s}\t{x}\t{x}\t{x}\t{x}\t{d}\t{s}", .{ name, build.stamp, build.size, start - module.base, len, @intFromBool(first_match), pattern }), module.base };
}

/// A module's link time and image size, which change with each build.
const Build = struct {
    stamp: u32,
    size: u32,

    fn of(base: usize) ?Build {
        const nt = base + (mem.probe.load(u32, base + 0x3C) orelse return null);
        if (mem.probe.load(u32, nt) != 0x4550) return null;
        return .{
            .stamp = mem.probe.load(u32, nt + 8) orelse return null,
            // The same place in PE32 and PE32+
            .size = mem.probe.load(u32, nt + 24 + 56) orelse return null,
        };
    }
};

/// Whether it's for another build of a loaded module, so it can't match again. Also true for invalid keys.
fn stale(key: []const u8) bool {
    var fields = std.mem.splitScalar(u8, key, '\t');
    const name = fields.first();
    const stamp = std.fmt.parseInt(u32, fields.next() orelse return true, 16) catch return true;
    const size = std.fmt.parseInt(u32, fields.next() orelse return true, 16) catch return true;
    // One that isn't loaded may be yet
    const module = mem.Module.find(name) catch return false;
    return !std.meta.eql(Build.of(module.base) orelse return false, Build{ .stamp = stamp, .size = size });
}

fn load(c: *SigCache) error{OutOfMemory}!void {
    const text = std.Io.Dir.cwd().readFileAlloc(c.fibers.io(), c.path, c.gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        else => return log.warn("can't read {s}: {t}", .{ c.path, err }),
    };
    defer c.gpa.free(text);
    // Half a write loses its last line
    var lines = std.mem.splitScalar(u8, text[0 .. std.mem.lastIndexOfScalar(u8, text, '\n') orelse 0], '\n');
    if (!std.mem.eql(u8, lines.first(), header)) return;
    while (lines.next()) |line| {
        const key, const hit = parse(line) orelse continue;
        if (stale(key)) _ = c.changes.fetchAdd(1, .monotonic) else try c.put(key, hit);
    }
}

/// `1a2b live` and the key.
fn parse(line: []const u8) ?struct { []const u8, Hit } {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const offset = std.fmt.parseInt(usize, parts.first(), 16) catch return null;
    const source = std.meta.stringToEnum(mem.CodeSource, parts.next() orelse return null) orelse return null;
    return .{ parts.rest(), .{ .offset = offset, .source = source } };
}

/// Its own task.
fn keepSaved(c: *SigCache) void {
    var seen = c.changes.load(.acquire);
    while (true) {
        const waits: ?u64 = if (seen == c.saved) null else quiet_ns;
        c.fibers.futexWait(&c.changes.raw, seen, true, waits) catch return;
        const now = c.changes.load(.acquire);
        // It can also wake for no reason, which saves early
        if (now == seen) c.save();
        seen = now;
    }
}

fn save(c: *SigCache) void {
    var out: std.Io.Writer.Allocating = .init(c.gpa);
    defer out.deinit();
    const now = c.changes.load(.acquire);
    if (now == c.saved) return;
    {
        c.lock.lock();
        defer c.lock.unlock();
        out.writer.print("{s}\n", .{header}) catch return;
        var it = c.hits.iterator();
        while (it.next()) |e| out.writer.print("{x} {t} {s}\n", .{ e.value_ptr.offset, e.value_ptr.source, e.key_ptr.* }) catch return;
    }
    const io = c.fibers.io();
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(c.path)) |dir| cwd.createDirPath(io, dir) catch {};
    cwd.writeFile(io, .{ .sub_path = c.path, .data = out.written() }) catch |err| {
        // Closing, which saves again
        if (err == error.Canceled) return;
        log.warn("can't save {s}: {t}", .{ c.path, err });
    };
    c.saved = now;
}

const testing = std.testing;

fn find(text: mem.Range, pattern: []const u8) !usize {
    var buf: [64]?u8 = undefined;
    return text.scanPatternFirst("example", try mem.pattern.parseInto(pattern, &buf)).unwrap();
}

test "what's found is kept for the next run, as it changes, unless its module's build isn't the same" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const path = try std.fs.path.join(testing.allocator, &.{ folder, "games", "example.sigs" });
    defer testing.allocator.free(path);
    try mem.probe.init();
    defer mem.probe.deinit();
    var fibers: Fibers = undefined;
    try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
    defer fibers.deinit();

    const text = try mem.Module.main().text();
    const at = at: {
        var c: SigCache = undefined;
        try c.open(testing.allocator, &fibers, path);
        defer c.close();
        break :at try find(text, "C3 ?? ?? ??");
    };
    const module = mem.Module.main();
    const build = Build.of(module.base).?;
    const name = (try module.name(testing.allocator)).?;
    defer testing.allocator.free(name);
    const file = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(file);
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}\n{x} live {s}\t{x}\t{x}\t{x}\t{x}\t1\tC3 ?? ?? ??\n", .{ header, at - module.base, name, build.stamp, build.size, text.start - module.base, text.len });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, file);

    // Another build's is dropped, and what isn't a line skipped
    const more = try std.fmt.allocPrint(testing.allocator, "{s}10 live {s}\t{x}\t{x}\t0\t10\t1\t90\nnothing\n10 live absent.dll\t1\t2\t0\t10\t1\t90\n11 live cut", .{ file, name, build.stamp +% 1, build.size });
    defer testing.allocator.free(more);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = more });
    var c: SigCache = undefined;
    try c.open(testing.allocator, &fibers, path);
    defer c.close();
    try testing.expectEqual(2, c.hits.count());
    const hit = mem.scans.cached(text.start, text.len, "C3 ?? ?? ??", true).?;
    try testing.expectEqual(at, hit.at);
    try testing.expectEqual(.live, hit.source);
    try testing.expectEqual(null, mem.scans.cached(text.start, text.len, "C3 ?? ?? ??", false));

    // A spot that no longer matches is looked for again
    mem.scans.remember(text.start, text.len, "C3 ?? ?? ??", true, .{ .at = at + 1 });
    if (@as(*const u8, @ptrFromInt(at + 1)).* != 0xC3) try testing.expectEqual(at, try find(text, "C3 ?? ?? ??"));
    c.save();
    const again = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(again);
    try testing.expectEqual(3, std.mem.countScalar(u8, again, '\n'));
}
