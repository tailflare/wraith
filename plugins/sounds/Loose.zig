//! Lists the sound files in the game's folder, and knows where each of Wwise's sounds is in them.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const Package = @import("wwise/Package.zig");
const Names = @import("wwise/Names.zig");
const W = wraith.Wraith;

const Loose = @This();

a: std.mem.Allocator,
api: W.Api,
source: W.AssetSource = .none,
is_over: bool = false,

/// The game's folder, with `/` on its end. What's below is all set by the listing, in `arena`.
folder: []const u8 = "",

arena: std.heap.ArenaAllocator.State = .{},

/// By sound.
places: []const Place = &.{},

names: Names = .{},

/// Held till all's listed.
lock: std.Io.Mutex = .init,

const types = [_][]const u8{ "bnk", "pck", "wem", "acb", "awb" };

/// Where a sound is, whole.
pub const Place = struct {
    sound: u64,

    /// From `folder`.
    file: []const u8,

    at: u64 = 0,

    /// Null for all of its file.
    size: ?u64 = null,

    fn isBefore(_: void, x: Place, y: Place) bool {
        return x.sound < y.sound;
    }
};

pub fn start(l: *Loose) void {
    l.source = l.api.assets().addSource("Sounds", .{}, .init(l, open));
    if (l.source.table != null) l.source.wanted(.init(l, list));
}

/// Ends the listing early.
pub fn cancel(l: *Loose) void {
    @atomicStore(bool, &l.is_over, true, .monotonic);
}

/// Once nothing reads.
pub fn stop(l: *Loose) void {
    l.source.drop();
    l.names.deinit(l.a);
    l.arena.promote(l.a).deinit();
    l.* = undefined;
}

fn open(l: *Loose, ids: []const W.AssetId) W.AssetError.Error!W.ByteReader {
    for (ids) |id| if (id.kind == .path) return l.openAt(id.text.slice()) catch |err| switch (err) {
        error.NotFound => error.NotFound,
        else => error.Failed,
    };
    return error.NotFound;
}

fn openAt(l: *Loose, path: []const u8) !W.ByteReader {
    const whole = try std.mem.concat(l.a, u8, &.{ l.folder, path });
    defer l.a.free(whole);
    return l.api.files().open(.game, whole);
}

/// Waits for the listing, if one's running.
fn ready(l: *Loose) void {
    l.lock.lockUncancelable(builtin.io);
    l.lock.unlock(builtin.io);
}

/// What a sound's called, or null. It lasts until `stop`.
pub fn nameOf(l: *Loose, sound: u64) ?[]const u8 {
    l.ready();
    return l.names.of(sound);
}

/// All of a sound, or null if it isn't in a loose file. Drop its owner. `near` is the path of what uses it, as each language has its own.
pub fn read(l: *Loose, sound: u64, near: []const u8) !?wraith.Skry.Blob {
    l.ready();
    const place = nearest(l.places, sound, near) orelse return null;
    const file = try l.openAt(place.file);
    defer file.drop();
    return try file.read(place.at, place.size orelse file.size() orelse return null);
}

fn nearest(places: []const Place, sound: u64, near: []const u8) ?Place {
    var best: ?Place = null;
    var most: usize = 0;
    const first = std.sort.lowerBound(Place, places, sound, struct {
        fn order(wanted: u64, p: Place) std.math.Order {
            return std.math.order(wanted, p.sound);
        }
    }.order);
    for (places[first..]) |p| {
        if (p.sound != sound) break;
        const shared = foldersShared(p.file, near);
        if (best != null and shared <= most) continue;
        best = p;
        most = shared;
    }
    return best;
}

/// How many of `x`'s folders `y` has too.
fn foldersShared(x: []const u8, y: []const u8) usize {
    var count: usize = 0;
    var in_x = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(x) orelse "", '/');
    while (in_x.next()) |folder| {
        var in_y = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(y) orelse "", '/');
        while (in_y.next()) |other| if (std.ascii.eqlIgnoreCase(folder, other)) {
            count += 1;
            break;
        };
    }
    return count;
}

const File = struct { path: []const u8, size: u64 };

/// For `AssetSource.wanted`, in a task.
fn list(l: *Loose) void {
    l.lock.lockUncancelable(builtin.io);
    defer l.lock.unlock(builtin.io);
    l.listAll() catch |err| switch (err) {
        error.Canceled => {},
        error.OutOfMemory => std.log.err("out of memory, so the game's sounds aren't all listed", .{}),
    };
}

fn listAll(l: *Loose) error{ Canceled, OutOfMemory }!void {
    var arena = l.arena.promote(l.a);
    defer l.arena = arena.state;
    const a = arena.allocator();
    l.folder = try folderOf(a, l.api);
    var files: std.ArrayList(File) = .empty;
    var infos: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(a, "");
    while (folders.pop()) |in| {
        if (l.isOver()) return error.Canceled;
        const all = l.api.files().list(.game, try std.mem.concat(a, u8, &.{ l.folder, in })) catch continue;
        for (all) |f| {
            const name = f.name.slice();
            if (f.isFolder) {
                try folders.append(a, try std.mem.concat(a, u8, &.{ in, name, "/" }));
            } else if (Names.isInfo(name)) {
                try infos.append(a, try std.mem.concat(a, u8, &.{ in, name }));
            } else if (isSound(name)) {
                try files.append(a, .{ .path = try std.mem.concat(a, u8, &.{ in, name }), .size = f.size });
            }
        }
    }
    if (files.items.len == 0) return;
    for (infos.items) |path| try l.readNames(path);
    var places: std.ArrayList(Place) = .empty;
    for (files.items) |f| {
        if (l.isOver()) return error.Canceled;
        try l.addPlaces(a, &places, f);
    }
    std.mem.sortUnstable(Place, places.items, {}, Place.isBefore);
    l.places = places.items;
    try l.say(files.items);
}

fn isOver(l: *Loose) bool {
    return @atomicLoad(bool, &l.is_over, .monotonic);
}

/// Where the game's installed, as its exe can be deep in it, or its exe's folder if that isn't known.
fn folderOf(a: std.mem.Allocator, api: W.Api) error{OutOfMemory}![]const u8 {
    const about = api.about();
    const install = about.install.get();
    const from = if (install) |i| i.dir.slice() else std.fs.path.dirnameWindows(about.exe.slice()) orelse ".";
    const folder = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, from, "\\/"), "/" });
    std.mem.replaceScalar(u8, folder, '\\', '/');
    return folder;
}

fn isSound(name: []const u8) bool {
    const ending = std.fs.path.extension(name);
    for (types) |t| if (ending.len > 1 and std.ascii.eqlIgnoreCase(ending[1..], t)) return true;
    return false;
}

fn readNames(l: *Loose, path: []const u8) error{OutOfMemory}!void {
    const file = l.openAt(path) catch return;
    defer file.drop();
    const blob = l.api.bytes().readAll(file) catch return;
    defer blob.owner.drop();
    try l.names.add(l.a, blob.bytes.slice());
}

/// One that can't be read has none. Opening it says why.
fn addPlaces(l: *Loose, a: std.mem.Allocator, places: *std.ArrayList(Place), f: File) error{OutOfMemory}!void {
    const ending = std.fs.path.extension(f.path);
    if (std.ascii.eqlIgnoreCase(ending, ".wem")) {
        const sound = std.fmt.parseInt(u64, std.fs.path.stem(f.path), 10) catch return;
        return places.append(a, .{ .sound = sound, .file = f.path });
    }
    if (!std.ascii.eqlIgnoreCase(ending, ".pck")) return;
    const file = l.openAt(f.path) catch return;
    defer file.drop();
    var package = Package.read(l.a, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer package.deinit(l.a);
    for (package.sounds) |s| try places.append(a, .{ .sound = s.id, .file = f.path, .at = s.at, .size = s.size });
}

/// Lists all but what the game's own plugin has.
fn say(l: *Loose, files: []const File) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(l.a);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(W.AssetEntry) = .empty;
    for (files) |f| {
        if (l.isListed(f)) continue;
        const ids = try a.alloc(W.AssetId, 2);
        ids[0] = .{ .kind = .path, .scope = .empty, .text = .from(f.path), .value = 0 };
        const name = if (std.ascii.endsWithIgnoreCase(f.path, ".wem")) l.names.of(std.fmt.parseInt(u64, std.fs.path.stem(f.path), 10) catch 0) else null;
        if (name) |text| ids[1] = .{ .kind = .name, .scope = .empty, .text = .from(text), .value = 0 };
        try entries.append(a, .{
            .kind = if (name == null and !std.ascii.endsWithIgnoreCase(f.path, ".wem")) .container else .file,
            .ids = .from(ids[0..if (name == null) 1 else 2]),
            .type = .empty,
            .from = .empty,
            .size = .from(f.size),
            .key = std.hash.Wyhash.hash(0, f.path),
        });
    }
    if (entries.items.len == 0) return;
    l.source.list(entries.items);
    var endings: [types.len]wraith.skry.String = undefined;
    for (types, &endings) |t, *to| to.* = .from(t);
    l.source.asFiles(.{ .folder = .from(l.folder), .types = .from(&endings) });
}

/// Whether another plugin lists it, perhaps from a folder further in.
fn isListed(l: *Loose, f: File) bool {
    var path = f.path;
    while (true) {
        if (l.api.assets().withId(.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 })) |number| {
            const found = l.api.assets().get(&[_]u32{number});
            if (found.len == 1 and found[0].size.get() == f.size) return true;
        }
        path = path[(std.mem.indexOfScalar(u8, path, '/') orelse return false) + 1 ..];
    }
}

const tests = struct {
    const testing = std.testing;

    test "a sound that's in several files is read from the one in its language" {
        const places = [_]Place{
            .{ .sound = 3, .file = "Sound/English(US)/a.pck" },
            .{ .sound = 5, .file = "Sound/English(US)/a.pck" },
            .{ .sound = 5, .file = "Sound/Japanese/a.pck" },
            .{ .sound = 5, .file = "Sound/5.wem" },
            .{ .sound = 9, .file = "9.wem" },
        };
        try testing.expectEqualStrings("Sound/Japanese/a.pck", nearest(&places, 5, "sound/japanese/b.bnk").?.file);
        try testing.expectEqualStrings("Sound/English(US)/a.pck", nearest(&places, 5, "Sound/English(US)/b.bnk").?.file);
        try testing.expectEqualStrings("9.wem", nearest(&places, 9, "b.bnk").?.file);
        try testing.expectEqual(null, nearest(&places, 4, "b.bnk"));
    }
};

test {
    _ = tests;
}
