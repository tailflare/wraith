//! The plugin the player is making, as files in memory. Loaded from its folder, and saved by editors. Any thread.

const std = @import("std");
const os = @import("lib_os");
const files = @import("lib_files");
const Fibers = @import("host_fibers").Fibers;
const W = @import("wraith").Wraith;
const Log = @import("shared_log");

const atomic = os.atomic;
const File = files.File;

const Project = @This();

pub const Error = W.ProjectError.Error;

a: std.mem.Allocator,
fibers: *Fibers,
log: *Log,

/// For what follows.
lock: os.sync.Mutex = .{},

/// By path.
all: std.ArrayList(File) = .empty,

/// Goes up with each change.
changes: atomic.Value(u32) = .init(1),

/// Where it's saved, and the game's title. Null until `begin`, then never changes.
folder: ?[]const u8 = null,
title: ?[]const u8 = null,

/// Told after each change with no lock held, of the file's path, or null for all of them.
listeners: [3]?Listener = @splat(null),

pub const Listener = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque, path: ?[]const u8) void,

    /// Told first of each file that was removed, or replaced with another.
    left: ?*const fn (ctx: *anyopaque, path: []const u8) void = null,
};

pub fn deinit(p: *Project) void {
    p.free(p.all.items);
    p.all.deinit(p.a);
    if (p.folder) |x| p.a.free(x);
    if (p.title) |x| p.a.free(x);
}

fn free(p: *Project, these: []const File) void {
    for (these) |f| {
        p.a.free(f.path);
        p.a.free(f.data);
    }
}

/// Loads the project saved in `folder`, for the game `title`.
pub fn begin(p: *Project, folder: []const u8, title: []const u8) error{OutOfMemory}!void {
    p.title = try p.a.dupe(u8, title);
    p.folder = try p.a.dupe(u8, folder);
    var arena: std.heap.ArenaAllocator = .init(p.a);
    defer arena.deinit();
    const saved = files.read(arena.allocator(), p.fibers.io(), folder) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return p.log.print(.err, "wraith.project", "can't read {s}: {t}", .{ folder, err });
    };
    if (saved.len > 0) p.replace(saved) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else unreachable;
}

/// The contents of `path`, allocated with `a`.
pub fn read(p: *Project, a: std.mem.Allocator, path: []const u8) error{ OutOfMemory, NotFound }![]u8 {
    p.lock.lock();
    defer p.lock.unlock();
    return a.dupe(u8, p.all.items[p.find(path) orelse return error.NotFound].data);
}

pub fn has(p: *Project, path: []const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return p.find(path) != null;
}

pub fn write(p: *Project, path: []const u8, data: []const u8) error{ OutOfMemory, InvalidPath }!void {
    return p.put(path, data, false);
}

/// Adds to the end, or creates it.
pub fn append(p: *Project, path: []const u8, data: []const u8) error{ OutOfMemory, InvalidPath }!void {
    return p.put(path, data, true);
}

fn put(p: *Project, path: []const u8, data: []const u8, adds: bool) error{ OutOfMemory, InvalidPath }!void {
    if (!files.isValid(path)) return error.InvalidPath;
    {
        p.lock.lock();
        defer p.lock.unlock();
        const at = p.placeOf(path);
        const is_there = p.find(path) != null;
        const bytes = try std.mem.concat(p.a, u8, &.{ if (adds and is_there) p.all.items[at].data else "", data });
        errdefer p.a.free(bytes);
        if (is_there) {
            p.a.free(p.all.items[at].data);
            p.all.items[at].data = bytes;
        } else {
            const named = try p.a.dupe(u8, path);
            errdefer p.a.free(named);
            try p.all.insert(p.a, at, .{ .path = named, .data = bytes });
        }
        _ = p.changes.fetchAdd(1, .release);
    }
    p.told(path);
}

pub fn remove(p: *Project, path: []const u8) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        p.free(&.{p.all.orderedRemove(p.find(path) orelse return)});
        _ = p.changes.fetchAdd(1, .release);
    }
    p.leave(path);
    p.told(path);
}

/// What `path` is called in it, whatever its case, as on disk. Allocated with `a`.
pub fn spelled(p: *Project, a: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.find(path)) |i| return try a.dupe(u8, p.all.items[i].path);
    for (p.all.items) |f| if (std.ascii.eqlIgnoreCase(f.path, path)) return try a.dupe(u8, f.path);
    return null;
}

/// The paths in `folder` that end with `suffix`, allocated with `a`. Empty for every folder.
pub fn list(p: *Project, a: std.mem.Allocator, folder: []const u8, suffix: []const u8) error{OutOfMemory}![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |f| if (isIn(f.path, folder) and std.mem.endsWith(u8, f.path, suffix)) try out.append(a, try a.dupe(u8, f.path));
    return out.items;
}

/// Its files are `these`, all of them or an error. The last of any with the same path.
pub fn replace(p: *Project, these: []const File) error{ OutOfMemory, InvalidPath }!void {
    var fresh: std.ArrayList(File) = try .initCapacity(p.a, these.len);
    defer {
        p.free(fresh.items);
        fresh.deinit(p.a);
    }
    for (these, 0..) |f, i| {
        if (!files.isValid(f.path)) return error.InvalidPath;
        for (these[i + 1 ..]) |later| {
            if (std.mem.eql(u8, later.path, f.path)) break;
        } else {
            const named = try p.a.dupe(u8, f.path);
            errdefer p.a.free(named);
            fresh.appendAssumeCapacity(.{ .path = named, .data = try p.a.dupe(u8, f.data) });
        }
    }
    std.mem.sort(File, fresh.items, {}, struct {
        fn before(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.before);
    {
        p.lock.lock();
        defer p.lock.unlock();
        std.mem.swap(std.ArrayList(File), &p.all, &fresh);
        _ = p.changes.fetchAdd(1, .release);
    }
    // Before the rest hear, as that can restart what ran
    for (fresh.items) |was| if (!p.isAs(was)) p.leave(was.path);
    p.told(null);
}

fn told(p: *Project, path: ?[]const u8) void {
    for (p.listeners) |x| if (x) |l| l.changed(l.ctx, path);
}

fn leave(p: *Project, path: []const u8) void {
    for (p.listeners) |x| if (x) |l| if (l.left) |left| left(l.ctx, path);
}

/// Whether `f` is in it, unchanged.
fn isAs(p: *Project, f: File) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return std.mem.eql(u8, p.all.items[p.find(f.path) orelse return false].data, f.data);
}

fn isIn(path: []const u8, folder: []const u8) bool {
    const f = std.mem.trimEnd(u8, folder, "/");
    return f.len == 0 or (path.len > f.len and std.mem.startsWith(u8, path, f) and path[f.len] == '/');
}

/// Under the lock.
fn find(p: *Project, path: []const u8) ?usize {
    const i = p.placeOf(path);
    return if (i < p.all.items.len and std.mem.eql(u8, p.all.items[i].path, path)) i else null;
}

/// Where it is or would be.
fn placeOf(p: *Project, path: []const u8) usize {
    return std.sort.lowerBound(File, p.all.items, path, struct {
        fn order(key: []const u8, f: File) std.math.Order {
            return std.mem.order(u8, key, f.path);
        }
    }.order);
}

const tests = struct {
    const testing = std.testing;

    /// A project with everything it needs.
    const Harness = struct {
        fibers: Fibers,
        log: Log,
        project: Project,

        fn init(h: *Harness) !void {
            try h.fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
            h.log = .init(testing.allocator);
            h.project = .{ .a = testing.allocator, .fibers = &h.fibers, .log = &h.log };
        }

        fn deinit(h: *Harness) void {
            h.project.deinit();
            h.fibers.deinit();
            h.log.deinit();
        }

        fn expect(h: *Harness, path: []const u8, data: []const u8) !void {
            const got = try h.project.read(testing.allocator, path);
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(data, got);
        }
    };

    test "files are in order, read, replaced and removed, and paths are checked" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const p = &h.project;
        try p.write("b.json", "2");
        try p.write("a/x.json", "1");
        try p.write("a/y.txt", "3");
        try p.write("b.json", "22");
        try h.expect("b.json", "22");
        try testing.expectError(error.NotFound, p.read(testing.allocator, "c.json"));

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const all = try p.list(arena.allocator(), "", "");
        try testing.expectEqual(3, all.len);
        try testing.expectEqualStrings("a/x.json", all[0]);
        try testing.expectEqualStrings("b.json", all[2]);
        try testing.expectEqual(1, (try p.list(arena.allocator(), "a/", ".json")).len);
        p.remove("a/x.json");
        try testing.expectEqual(2, (try p.list(arena.allocator(), "", "")).len);
        try testing.expectError(error.InvalidPath, p.write("../a", "x"));

        try testing.expectError(error.InvalidPath, p.replace(&.{ .{ .path = "c.txt", .data = "" }, .{ .path = "../a", .data = "" } }));
        try h.expect("b.json", "22");
        const was = p.changes.load(.acquire);
        try p.replace(&.{ .{ .path = "z.txt", .data = "1" }, .{ .path = "c.txt", .data = "2" }, .{ .path = "z.txt", .data = "3" } });
        try testing.expectEqual(was + 1, p.changes.load(.acquire));
        try testing.expectEqual(2, (try p.list(arena.allocator(), "", "")).len);
        try h.expect("z.txt", "3");
        try testing.expectError(error.NotFound, p.read(testing.allocator, "b.json"));
    }

    test "it begins as what's saved" {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        try tmp.dir.createDirPath(io, "notes");
        try tmp.dir.writeFile(io, .{ .sub_path = "notes/a.txt", .data = "hi" });
        try tmp.dir.writeFile(io, .{ .sub_path = ".unsaved.wrp", .data = "" });
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        try h.project.begin(root, "Example");
        try h.expect("notes/a.txt", "hi");
        try testing.expectEqual(1, h.project.all.items.len);
    }
};

test {
    _ = tests;
}
