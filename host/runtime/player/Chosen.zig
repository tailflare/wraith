//! The player's choices: settings, tweaks and the picked game. One file for this game and one for all, saved shortly after a change. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;
const Roots = @import("shared_core").Roots;
const Log = @import("shared_log");
const Saver = @import("../Saver.zig");

const Chosen = @This();

a: std.mem.Allocator,
fibers: *Fibers,
log: *Log,

/// Guards the fields below, except the listeners.
lock: os.sync.Mutex = .{},

files: std.EnumArray(For, Entries) = .initFill(.empty),

/// Where its files are, or null for only in memory. Set by `begin`, with the game's id.
roots: ?Roots = null,
install: []const u8 = "",

/// Waits a little, so a slider being dragged isn't a write each frame.
saver: Saver = .{ .after = .fromMilliseconds(500) },

/// Told after each change of theirs with no lock held.
listeners: std.EnumArray(Part, ?Listener) = .initFill(null),

pub const For = enum { all, game };

/// A kind of saved value, for this game.
pub const Part = enum { tweaks, games };

pub const Listener = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque) void,
};

/// Where one value is saved.
pub const Place = struct {
    in: For,
    path: []const []const u8,

    pub const tweaks: Place = .{ .in = .game, .path = &.{"tweaks"} };

    /// A tweak's key in every game, by `tweakKeys` and its id.
    pub fn tweakKey(path: *const [2][]const u8) Place {
        return .{ .in = .all, .path = path };
    }

    pub const games: Place = .{ .in = .game, .path = &.{"games"} };
};

/// By their path's names, with a 0 between them.
const Entries = std.array_hash_map.String(Entry);

const Entry = struct {
    /// JSON, or null to remove it from the file.
    text: ?[]const u8 = null,

    /// Changed since it was saved.
    unsaved: bool = false,
};

const scope = "wraith.chosen";

pub fn deinit(c: *Chosen) void {
    c.saver.cancel(c.fibers);
    for (&c.files.values) |*entries| {
        for (entries.keys(), entries.values()) |k, e| {
            c.a.free(k);
            if (e.text) |t| c.a.free(t);
        }
        entries.deinit(c.a);
    }
}

/// Starts saving in `roots`, which must outlive this, and loads the saved values.
pub fn begin(c: *Chosen, roots: Roots, install: []const u8) error{OutOfMemory}!void {
    {
        c.lock.lock();
        defer c.lock.unlock();
        c.roots = roots;
        c.install = install;
    }
    var arena: std.heap.ArenaAllocator = .init(c.a);
    defer arena.deinit();
    for (std.enums.values(For)) |in| {
        const path = try c.pathOf(arena.allocator(), in);
        c.load(arena.allocator(), in, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => {},
            else => c.log.print(.err, scope, "can't read {s}, so using defaults: {t}", .{ path, err }),
        };
    }
    for (std.enums.values(Part)) |part| c.told(part);
}

fn pathOf(c: *const Chosen, a: std.mem.Allocator, in: For) error{OutOfMemory}![]const u8 {
    return c.roots.?.chosen(a, if (in == .game) c.install else null);
}

fn load(c: *Chosen, a: std.mem.Allocator, in: For, path: []const u8) !void {
    const all = try parsed(a, try c.textIn(a, path));
    c.lock.lock();
    defer c.lock.unlock();
    for (all.keys(), all.values()) |part, v| try c.loadIn(a, in, part, v, depthOf(part));
}

/// How many names a path has after its first.
fn depthOf(part: []const u8) u32 {
    if (std.mem.eql(u8, part, "tweakKeys")) return 1;
    // Its plugin and key
    if (std.mem.eql(u8, part, "windows") or std.mem.eql(u8, part, "windowScopes")) return 2;
    // Its plugin, key and part
    if (std.mem.eql(u8, part, "choosers")) return 3;
    // Its plugin, whether it's values or scopes, then its group and its own
    return if (std.mem.eql(u8, part, "settings")) 4 else 0;
}

/// Under the lock.
fn loadIn(c: *Chosen, a: std.mem.Allocator, in: For, key: []const u8, v: std.json.Value, depth: u32) error{OutOfMemory}!void {
    if (depth == 0) return c.put(in, key, try std.json.Stringify.valueAlloc(a, v, .{}), false);
    if (v != .object) return;
    for (v.object.keys(), v.object.values()) |name, x| try c.loadIn(a, in, try std.mem.join(a, "\x00", &.{ key, name }), x, depth - 1);
}

/// Copies both. Under the lock.
fn put(c: *Chosen, in: For, key: []const u8, json: ?[]const u8, unsaved: bool) error{OutOfMemory}!void {
    const copy = if (json) |t| try c.a.dupe(u8, t) else null;
    errdefer if (copy) |t| c.a.free(t);
    const entries = c.files.getPtr(in);
    if (!entries.contains(key)) {
        const name = try c.a.dupe(u8, key);
        errdefer c.a.free(name);
        try entries.put(c.a, name, .{});
    }
    const e = entries.getPtr(key).?;
    if (e.text) |t| c.a.free(t);
    e.* = .{ .text = copy, .unsaved = unsaved };
}

fn textIn(c: *Chosen, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(c.fibers.io(), path, a, .unlimited);
}

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    const all = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    return if (all == .object) all.object else error.NotAnObject;
}

/// The JSON saved at `at`, allocated with `a`, or null.
pub fn read(c: *Chosen, a: std.mem.Allocator, at: Place) error{OutOfMemory}!?[]const u8 {
    const key = try std.mem.join(c.a, "\x00", at.path);
    defer c.a.free(key);
    c.lock.lock();
    defer c.lock.unlock();
    const e = c.files.getPtr(at.in).getPtr(key) orelse return null;
    return try a.dupe(u8, e.text orelse return null);
}

/// Saves this JSON at `at`, or removes it if null.
pub fn write(c: *Chosen, at: Place, json: ?[]const u8) error{OutOfMemory}!void {
    const key = try std.mem.join(c.a, "\x00", at.path);
    defer c.a.free(key);
    {
        c.lock.lock();
        defer c.lock.unlock();
        try c.put(at.in, key, json, true);
        if (c.roots != null) c.saver.changed(c.fibers, c, save);
    }
    if (at.in == .game) if (std.meta.stringToEnum(Part, at.path[0])) |part| c.told(part);
}

/// Removes everything saved under `first`, for every game and this one.
pub fn forget(c: *Chosen, first: []const u8) void {
    c.lock.lock();
    defer c.lock.unlock();
    for (&c.files.values) |*entries| for (entries.keys(), entries.values()) |k, *e| {
        const rest = std.mem.cutPrefix(u8, k, first) orelse continue;
        if (rest.len == 0 or rest[0] != 0) continue;
        if (e.text) |t| c.a.free(t);
        e.* = .{ .unsaved = true };
    };
    if (c.roots != null) c.saver.changed(c.fibers, c, save);
}

fn told(c: *Chosen, part: Part) void {
    if (c.listeners.get(part)) |l| l.changed(l.ctx);
}

/// What isn't saved is now, as the runtime ends.
pub fn flush(c: *Chosen) void {
    c.saver.close(c.fibers, c, save);
}

fn save(c: *Chosen) void {
    {
        c.lock.lock();
        defer c.lock.unlock();
        if (c.roots == null) return;
    }
    var arena: std.heap.ArenaAllocator = .init(c.a);
    defer arena.deinit();
    for (std.enums.values(For)) |in| c.saveOne(arena.allocator(), in) catch |err| c.log.print(.err, scope, "can't save choices for {s}: {t}", .{ if (in == .game) "this game" else "every game", err });
}

const Change = struct { key: []const u8, text: ?[]const u8 };

/// Adds the changes to the file as it is now, as another game may have written to it.
fn saveOne(c: *Chosen, a: std.mem.Allocator, in: For) !void {
    const changes = try c.take(a, in);
    if (changes.len == 0) return;
    errdefer c.untake(in, changes);
    const path = try c.pathOf(a, in);
    const was = c.textIn(a, path) catch |err| if (err == error.FileNotFound) "{}" else return err;
    // A broken file was already logged when it was read
    var all = parsed(a, was) catch |err| if (err == error.OutOfMemory) return err else std.json.ObjectMap.empty;
    for (changes) |x| try change(a, &all, x);
    const io = c.fibers.io();
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = all }, .{ .whitespace = .indent_2 }));
    try file.replace(io);
}

/// Takes the unsaved changes.
fn take(c: *Chosen, a: std.mem.Allocator, in: For) error{OutOfMemory}![]const Change {
    c.lock.lock();
    defer c.lock.unlock();
    var out: std.ArrayList(Change) = .empty;
    const entries = c.files.getPtr(in);
    for (entries.keys(), entries.values()) |k, e| if (e.unsaved) {
        try out.append(a, .{ .key = k, .text = if (e.text) |t| try a.dupe(u8, t) else null });
    };
    for (entries.values()) |*e| e.unsaved = false;
    return out.items;
}

/// They couldn't be, so they're tried again with the next change.
fn untake(c: *Chosen, in: For, changes: []const Change) void {
    c.lock.lock();
    defer c.lock.unlock();
    for (changes) |x| c.files.getPtr(in).getPtr(x.key).?.unsaved = true;
}

fn change(a: std.mem.Allocator, all: *std.json.ObjectMap, x: Change) !void {
    var at = all;
    var names = std.mem.splitScalar(u8, x.key, 0);
    var name = names.first();
    while (names.next()) |next| : (name = next) {
        if (x.text == null and !at.contains(name)) return;
        const got = try at.getOrPut(a, name);
        if (!got.found_existing or got.value_ptr.* != .object) got.value_ptr.* = .{ .object = .empty };
        at = &got.value_ptr.object;
    }
    if (x.text) |t| try at.put(a, name, try std.json.parseFromSliceLeaky(std.json.Value, a, t, .{})) else _ = at.orderedRemove(name);
}

const tests = struct {
    test "it's saved by itself, each part apart, and one that can't be read is as if there were none" {
        const testing = std.testing;
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const roots: Roots = .in(root);
        const path = try roots.chosen(testing.allocator, "local.1");
        defer testing.allocator.free(path);
        var fibers: Fibers = undefined;
        try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
        defer fibers.deinit();
        var log: Log = .init(testing.allocator);
        defer log.deinit();
        const size: Place = .{ .in = .all, .path = &.{ "settings", "example.a", "values", "Example.look", "size" } };
        const starred: Place = .{ .in = .all, .path = &.{ "choosers", "example.a", "animations", "starred" } };

        {
            var c: Chosen = .{ .a = testing.allocator, .fibers = &fibers, .log = &log };
            defer c.deinit();
            try c.begin(roots, "local.1");
            try c.write(.games, "{\"Trails\":\"Kai\"}");
            try c.write(.tweaks, "{\"on\":[]}");
            try c.write(.tweaks, null);
            try c.write(size, "[3]");
            try c.write(starred, "[\"Emotes/Wave\"]");
            c.flush();
        }
        {
            var c: Chosen = .{ .a = testing.allocator, .fibers = &fibers, .log = &log };
            defer c.deinit();
            var heard: u32 = 0;
            c.listeners.set(.games, .{ .ctx = &heard, .changed = struct {
                fn f(ctx: *anyopaque) void {
                    @as(*u32, @ptrCast(@alignCast(ctx))).* += 1;
                }
            }.f });
            // A value for every game shows up in another game too
            try c.begin(roots, "local.2");
            try testing.expectEqual(null, try c.read(testing.allocator, .games));
            try c.begin(roots, "local.1");
            try testing.expectEqual(2, heard);
            const games = (try c.read(testing.allocator, .games)).?;
            defer testing.allocator.free(games);
            try testing.expectEqualStrings("{\"Trails\":\"Kai\"}", games);
            try testing.expectEqual(null, try c.read(testing.allocator, .tweaks));
            const was = (try c.read(testing.allocator, size)).?;
            defer testing.allocator.free(was);
            try testing.expectEqualStrings("[3]", was);
            const stars = (try c.read(testing.allocator, starred)).?;
            defer testing.allocator.free(stars);
            try testing.expectEqualStrings("[\"Emotes/Wave\"]", stars);
            try testing.expectEqual(0, log.entries.len);
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "nope" });
        var c: Chosen = .{ .a = testing.allocator, .fibers = &fibers, .log = &log };
        defer c.deinit();
        try c.begin(roots, "local.1");
        try testing.expectEqual(1, log.entries.len);
        try testing.expectEqual(null, try c.read(testing.allocator, .games));
    }
};

test {
    _ = tests;
}
