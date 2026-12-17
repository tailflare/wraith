//! The game's streamed textures: 18 Granite tile sets, as `granite/2k/gts/3/3.gts` and again in `4k`. All are packed, so only their names are needed.

const std = @import("std");
const rt = @import("skry_rt_zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const Granite = @import("granite").Granite;
const Assets = @import("Assets.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Tiles = @This();

tasks: W.Tasks = .none,
granite: Granite.TileSets = .none,
handler: Skry.Owned = .none,

/// Guards the fields below while they're used, as several threads open them.
lock: std.Io.Mutex = .init,

/// The last that was opened, as the next is most often of the same.
last: ?*Opened = null,
is_over: bool = false,

/// Only on threads that may block.
const io = std.Io.Threaded.global_single_threaded.io();
const a = memory.allocator;

/// More than there are of each.
const most_sets = 64;

/// A set and its folder.
const Opened = struct {
    folder: []const u8,
    set: Granite.TileSet = .none,

    fn create(granite: Granite.TileSets, folder: []const u8) Assets.ReadError!*Opened {
        const o = a.create(Opened) catch return Assets.noMemory();
        errdefer a.destroy(o);
        o.* = .{ .folder = a.dupe(u8, folder) catch return Assets.noMemory() };
        errdefer a.free(o.folder);
        o.set = granite.open(.init(o, read)).get() catch |err| return explained(err);
        return o;
    }

    fn destroy(o: *Opened) void {
        o.set.drop();
        a.free(o.folder);
        a.destroy(o);
    }

    fn read(o: *Opened, file: skry.String, offset: u64, into: skry.Slice(u8)) Granite.TileError.Error!u64 {
        const path = (if (file.len == 0) std.fmt.allocPrint(a, "{s}/{s}.gts", .{ o.folder, std.fs.path.basenamePosix(o.folder) }) else std.fmt.allocPrint(a, "{s}/{s}", .{ o.folder, file.slice() })) catch return Assets.noMemory();
        defer a.free(path);
        for (path) |*c| c.* = std.ascii.toLower(c.*);
        return Assets.readOne(.from(&[_]W.AssetId{.{ .kind = .hash, .scope = .empty, .text = .empty, .value = Assets.hashOf(path) }}), offset, into);
    }
};

pub fn start(t: *Tiles, given: W.Api) void {
    t.tasks = given.tasks();
    t.granite = given.plugins().get(Granite.TileSets);
    if (t.granite.table == null) return;
    t.handler = given.assets().handle(.from(&[_]W.AssetType{
        .{ .name = .from("gts"), .label = .from("Texture sets"), .icon = .from("images") },
        // The same textures again, by the file that has their tiles
        .{ .name = .from("gtp"), .label = .from("Texture set pages"), .icon = .from("layers"), .isShown = false },
    }), .init(t, open), .init(t, items));
}

pub fn stop(t: *Tiles) void {
    if (t.handler.table != null) t.handler.drop();
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.is_over = true;
    if (t.last) |o| o.destroy();
    t.last = null;
}

/// Names each texture file, in `arena`. Runs as a task, and stops early if cancelled.
pub fn list(t: *Tiles, arena: std.mem.Allocator, b: *Assets.Batch) error{ OutOfMemory, Canceled }!void {
    if (t.granite.table == null) return;
    for ([_][]const u8{ "2k", "4k" }) |size| for (0..most_sets) |n| {
        const folder = try std.fmt.allocPrint(arena, "granite/{s}/gts/{d}", .{ size, n });
        const path = try std.fmt.allocPrint(arena, "{s}/{d}.gts", .{ folder, n });
        try b.add(Assets.hashOf(path), path, "packed", Assets.sizeOf(path) orelse break);
        var naming: Naming = .{ .granite = t.granite, .arena = arena, .folder = folder };
        t.tasks.blocking(.init(&naming, Naming.run));
        for (naming.names) |name| if (Assets.sizeOf(name)) |len| try b.add(Assets.hashOf(name), name, "packed", len);
    };
    // The names are the arena's
    try b.flush();
}

/// One set's page files, by their paths as the game hashes them. None if it can't be read.
const Naming = struct {
    granite: Granite.TileSets,
    arena: std.mem.Allocator,
    folder: []const u8,
    names: []const []const u8 = &.{},

    fn run(n: *Naming) void {
        const o = Opened.create(n.granite, n.folder) catch return;
        defer o.destroy();
        const files = o.set.files().slice();
        const names = n.arena.alloc([]const u8, files.len) catch return;
        for (names, files) |*to, f| {
            const path = std.fmt.allocPrint(n.arena, "{s}/{s}", .{ n.folder, f.slice() }) catch return;
            for (path) |*c| c.* = std.ascii.toLower(c.*);
            to.* = path;
        }
        n.names = names;
    }
};

/// The set that file `path` is part of. Call with `lock` held.
fn setOf(t: *Tiles, path: []const u8) Assets.ReadError!*Opened {
    if (t.is_over) return error.Failed;
    const folder = std.fs.path.dirnamePosix(path) orelse return error.NotFound;
    if (t.last) |o| {
        if (std.mem.eql(u8, o.folder, folder)) return o;
        o.destroy();
        t.last = null;
    }
    t.last = try .create(t.granite, folder);
    return t.last.?;
}

fn pathOf(asset: W.Asset) Assets.ReadError![]const u8 {
    for (asset.ids.slice()) |id| if (id.kind == .path) return id.text.slice();
    return rt.explain(Assets.runtime, error.Unsupported, "its name isn't known yet, so its other files can't be found", .{});
}

/// Everything in a set, or only what has tiles in one of its page files.
fn items(t: *Tiles, asset: W.Asset, into: W.AssetItems) Assets.ReadError!void {
    const path = try pathOf(asset);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const set = (try t.setOf(path)).set;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    addItems(arena.allocator(), set, path, into) catch |err| return switch (err) {
        error.OutOfMemory => Assets.noMemory(),
        else => |e| explained(e),
    };
}

fn addItems(arena: std.mem.Allocator, set: Granite.TileSet, path: []const u8, into: W.AssetItems) (Granite.TileError.Error || error{OutOfMemory})!void {
    const textures = set.textures().slice();
    const there = try arena.alloc(bool, textures.len);
    @memset(there, true);
    if (!std.mem.endsWith(u8, path, ".gts")) {
        const name = std.fs.path.basenamePosix(path);
        const file = for (set.files().slice(), 0..) |f, i| {
            if (std.ascii.eqlIgnoreCase(f.slice(), name)) break i;
        } else return error.NotFound;
        try set.findIn(@intCast(file), .from(there)).check();
    }
    const layers = try layerNames(arena, set.layers().slice());
    var all: std.ArrayList(W.AssetItem) = .empty;
    for (textures, there, 0..) |x, is, i| if (is) try all.append(arena, .{ .id = i, .name = x.name, .size = .from(x.size), .layers = .from(layers) });
    into.add(.from(@as([]const W.AssetItem, all.items)));
}

/// What each is likely to be, by how it's packed, with a number if there are others like it.
fn layerNames(arena: std.mem.Allocator, layers: []const W.PixelFormat) error{OutOfMemory}![]const skry.String {
    const names = try arena.alloc(skry.String, layers.len);
    for (names, layers, 0..) |*to, l, i| {
        const name = switch (l) {
            .bc7Srgb => "Colour",
            .bc5 => "Normals",
            else => "Values",
        };
        const before = std.mem.countScalar(W.PixelFormat, layers[0..i], l);
        to.* = .from(if (std.mem.countScalar(W.PixelFormat, layers, l) == 1) name else try std.fmt.allocPrint(arena, "{s} {d}", .{ name, before + 1 }));
    }
    return names;
}

fn open(t: *Tiles, asset: W.Asset, item: u64, layer: u32) Assets.ReadError!W.Image {
    const path = try pathOf(asset);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const set = (try t.setOf(path)).set;
    return set.open(std.math.cast(u32, item) orelse return error.NotFound, layer).get() catch |err| explained(err);
}

/// Includes the Granite plugin's error.
fn explained(err: anyerror) Assets.ReadError {
    const as: Assets.ReadError = switch (err) {
        error.NotFound => error.NotFound,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
    return rt.explain(Assets.runtime, as, "{s}", .{rt.explanation(Assets.runtime, err)});
}

test layerNames {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const names = try layerNames(arena.allocator(), &.{ .bc7Srgb, .bc5, .bc7, .bc7 });
    for (names, [_][]const u8{ "Colour", "Normals", "Values 1", "Values 2" }) |name, is| try std.testing.expectEqualStrings(is, name.slice());
}
