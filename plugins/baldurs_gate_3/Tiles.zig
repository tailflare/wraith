//! The game's streamed textures: 16 Granite tile sets, each a `.gts` and its `.gtp` page files. Opening one shows its textures.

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

/// A set, and where its `.gts` is.
const Opened = struct {
    path: []const u8,
    set: Granite.TileSet = .none,

    fn create(granite: Granite.TileSets, path: []const u8) Assets.ReadError!*Opened {
        const o = a.create(Opened) catch return Assets.noMemory();
        errdefer a.destroy(o);
        o.* = .{ .path = a.dupe(u8, path) catch return Assets.noMemory() };
        errdefer a.free(o.path);
        o.set = granite.open(.init(o, read)).get() catch |err| return explained(err);
        return o;
    }

    fn destroy(o: *Opened) void {
        o.set.drop();
        a.free(o.path);
        a.destroy(o);
    }

    fn read(o: *Opened, file: skry.String, offset: u64, into: skry.Slice(u8)) Granite.TileError.Error!u64 {
        if (file.len == 0) return Assets.read(o.path, offset, into.slice());
        const path = std.mem.concat(a, u8, &.{ o.path[0 .. o.path.len - std.fs.path.basenamePosix(o.path).len], file.slice() }) catch return Assets.noMemory();
        defer a.free(path);
        return Assets.read(path, offset, into.slice());
    }
};

pub fn start(t: *Tiles, given: W.Api) void {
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

/// The set that file `path` is part of. Call with `lock` held.
fn setOf(t: *Tiles, path: []const u8) Assets.ReadError!*Opened {
    if (t.is_over) return error.Failed;
    const name = setName(path);
    const whole = std.mem.concat(a, u8, &.{ name, ".gts" }) catch return Assets.noMemory();
    defer a.free(whole);
    if (t.last) |o| {
        if (std.ascii.eqlIgnoreCase(o.path, whole)) return o;
        o.destroy();
        t.last = null;
    }
    t.last = try .create(t.granite, whole);
    return t.last.?;
}

/// The path of the set one of its files is of, with no ending.
fn setName(path: []const u8) []const u8 {
    const name = path[0 .. path.len - std.fs.path.extension(path).len];
    if (!std.ascii.endsWithIgnoreCase(path, ".gtp")) return name;
    return name[0 .. std.mem.lastIndexOfScalar(u8, name, '_') orelse name.len];
}

/// Everything in a set, or only what has tiles in one of its page files.
fn items(t: *Tiles, asset: W.Asset, into: W.AssetItems) Assets.ReadError!void {
    const path = try Assets.pathOf(asset);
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
    if (std.ascii.endsWithIgnoreCase(path, ".gtp")) {
        const name = std.fs.path.basenamePosix(path);
        const file = for (set.files().slice(), 0..) |f, i| {
            if (std.ascii.eqlIgnoreCase(f.slice(), name)) break i;
        } else return error.NotFound;
        try set.findIn(@intCast(file), .from(there)).check();
    }
    const layers = try layerNames(arena, std.fs.path.basenamePosix(setName(path)), set.layers().len);
    var all: std.ArrayList(W.AssetItem) = .empty;
    for (textures, there, 0..) |x, is, i| if (is) try all.append(arena, .{ .id = i, .name = x.name, .size = .from(x.size), .layers = .from(layers) });
    into.add(.from(@as([]const W.AssetItem, all.items)));
}

/// The layers, from the set's name, like `Albedo_Normal_Physical_3`, or numbered if it doesn't say.
fn layerNames(arena: std.mem.Allocator, set: []const u8, count: usize) error{OutOfMemory}![]const skry.String {
    const names = try arena.alloc(skry.String, count);
    const says = std.mem.countScalar(u8, set, '_') == count;
    var words = std.mem.splitScalar(u8, set, '_');
    for (names, 1..) |*to, i| to.* = .from(if (says) words.next().? else try std.fmt.allocPrint(arena, "Layer {d}", .{i}));
    return names;
}

fn open(t: *Tiles, asset: W.Asset, item: u64, layer: u32) Assets.ReadError!W.Image {
    const path = try Assets.pathOf(asset);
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
    for ([_][]const u8{ "Albedo_Normal_Physical_3", "Other_3" }, [_][3][]const u8{ .{ "Albedo", "Normal", "Physical" }, .{ "Layer 1", "Layer 2", "Layer 3" } }) |set, all| {
        for (try layerNames(arena.allocator(), set, 3), all) |name, is| try std.testing.expectEqualStrings(is, name.slice());
    }
}

test setName {
    for ([_][]const u8{ "Example/A_B_3.gts", "Example/A_B_3_0123.gtp" }) |path| try std.testing.expectEqualStrings("Example/A_B_3", setName(path));
}
