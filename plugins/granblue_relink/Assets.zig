//! Lists the files in the game's archives and beside them, and logs which ones it asks for. Changes nothing.

const std = @import("std");
const Packed = @import("Packed.zig");
const Tiles = @import("Tiles.zig");
const textures = @import("textures.zig");
const rt = @import("skry_rt_zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const Relink = @import("granblue_relink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const at32 = Packed.at32;
const at64 = Packed.at64;
const vector = Packed.vector;

const Assets = @This();

hooks: [6]W.Hook = @splat(.none),
tasks: W.Tasks = .none,

/// Opens its textures, including those streamed in tiles.
pictures: Skry.Owned = .none,
tiles: Tiles = .{},

/// What says all there is.
listing: W.TaskGroup = .none,

/// For finished work.
const io = std.Io.Threaded.global_single_threaded.io();

/// There before the detours' first calls.
var said: W.AssetSource = .none;

// Reads still running when it stops use these
var files: W.Files = .none;
pub var images: W.Images = .none;
pub var runtime: rt.Runtime = undefined;

var archives: *Relink.Archives = undefined;
var findLoose: Relink.findLoose_fn = undefined;
var findPacked: Relink.findPacked_fn = undefined;
var exists: usize = 0;
var size: usize = 0;
var load: usize = 0;
var read: usize = 0;
var open: usize = 0;

/// If anything it needs is missing, it does nothing, and the log says why.
pub fn start(x: *Assets, given: W.Api) void {
    files = given.files();
    images = given.images();
    runtime = given.runtime();
    archives = Relink.archives_find() orelse return;
    findLoose = Relink.findLoose_find() orelse return;
    findPacked = Relink.findPacked_find() orelse return;
    const at_exists = Relink.assetExists_find() orelse return;
    const at_size = Relink.assetSize_find() orelse return;
    const at_load = Relink.loadAsset_find() orelse return;
    const at_read = Relink.readAsset_find() orelse return;
    const at_open = Relink.openAsset_find() orelse return;
    const listed = Relink.listedAsset_find() orelse return;
    said = given.assets().addSource(.from("Archives"), .{ .savesNames = true }, .from(readOne));
    if (said.table == null) return;
    x.pictures = given.assets().handle(.from(&[_]W.AssetType{
        .{ .name = .from("wtb"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("texture"), .label = .from("Textures"), .icon = .from("image") },
    }), .from(textures.open), .none);
    x.tiles.start(given);
    x.tasks = given.tasks();
    x.listing = x.tasks.group();
    if (x.listing.table != null) _ = x.listing.start(.init(x, list));
    x.hook(given, .{
        .{ at_exists, &onExists, &exists },
        .{ at_size, &onSize, &size },
        .{ at_load, &onLoad, &load },
        .{ at_read, &onRead, &read },
        .{ at_open, &onOpen, &open },
    }, listed) catch |err| {
        given.log().write(.err, .from("can't hook how the game loads assets, so some won't be listed"));
        given.log().write(.err, .from(rt.explanation(given.runtime(), err)));
    };
}

/// Direct, as the game asks for many at a time.
fn hook(x: *Assets, given: W.Api, each: anytype, listed: *u8) !void {
    const hooks = given.hooks();
    inline for (each, 0..) |one, i| x.hooks[i] = try hooks.add(@intFromPtr(one[0]), @intFromPtr(one[1]), .{ .original = one[2], .direct = true }).get();
    x.hooks[each.len] = try hooks.mid(@intFromPtr(listed), .init(x, onListed), .{ .direct = true }).get();
}

pub fn stop(x: *Assets) void {
    for (x.hooks) |one| if (one.table != null) one.drop();
    if (x.listing.table != null) x.listing.drop();
    if (x.pictures.table != null) x.pictures.drop();
    x.tiles.stop();
    if (said.table != null) said.drop();
    said = .none;
    x.* = .{};
}

/// Says all there is, once the archives are open. A task, which ends early if it's cancelled.
fn list(x: *Assets) void {
    while (@atomicLoad(u8, &archives.isOpen, .acquire) != 1) if (!x.tasks.sleep(100 * std.time.ns_per_ms)) return;
    const arena = memory.allocator.create(std.heap.ArenaAllocator) catch return;
    defer memory.allocator.destroy(arena);
    arena.* = .init(memory.allocator);
    defer arena.deinit();
    const b = arena.allocator().create(Batch) catch return;
    b.* = .{ .tasks = x.tasks };
    // Loose files next to the archives first, as those have names
    x.listFolders(arena.allocator(), b) catch |err| if (err == error.Canceled) return;
    x.tiles.list(arena.allocator(), b) catch |err| if (err == error.Canceled) return;
    const first: [*]const ?*Relink.Archive = @ptrCast(archives.first orelse return);
    for (first[0 .. (archives.end - @intFromPtr(first)) / @sizeOf(usize)]) |archive| listArchive(@intFromPtr((archive orelse continue).index orelse continue), b) catch return;
    b.flush() catch {};
}

/// Each file there is in the game's `data` folder that it would look for there.
fn listFolders(x: *Assets, a: std.mem.Allocator, b: *Batch) error{ OutOfMemory, Canceled }!void {
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(a, "data");
    while (folders.pop()) |folder| {
        const asked = files.list(.game, .from(folder));
        if (asked.table == null) continue;
        while (!asked.settled()) if (!x.tasks.sleep(std.time.ns_per_ms)) {
            asked.drop();
            return error.Canceled;
        };
        // Settled, so it never waits
        const all = (rt.await(io, asked) catch continue).get() catch continue;
        for (all.slice()) |f| {
            const path = try std.mem.concat(a, u8, &.{ folder, "/", f.name.slice() });
            if (f.isFolder) {
                try folders.append(a, path);
                continue;
            }
            const name = normal(path, path) orelse continue;
            const hash = hashOf(name);
            if (isFound(findLoose(hash))) try b.add(hash, name, "loose", f.size);
        }
        // Its names are in the arena, but they've been copied by now
        try b.flush();
    }
}

/// Reports packed files, then loose ones next to it that weren't in the folder.
fn listArchive(index: usize, b: *Batch) error{Canceled}!void {
    if (vector(index, 3)) |hashes| if (vector(index, 4)) |all| for (0..@min(at32(hashes), at32(all))) |i| {
        var text: [16]u8 = undefined;
        const from = if (Packed.at(index, @intCast(i))) |one| std.fmt.bufPrint(&text, "data.{d}", .{one.file}) catch unreachable else "packed";
        try b.add(at64(hashes + 4 + i * 8), null, from, at32(all + 4 + i * 12 + 4));
    };
    if (vector(index, 6)) |hashes| if (vector(index, 7)) |sizes| for (0..@min(at32(hashes), at32(sizes))) |i| try b.add(at64(hashes + 4 + i * 8), null, "loose", at64(sizes + 4 + i * 8));
}

/// Files to report next, many at a time.
pub const Batch = struct {
    tasks: W.Tasks,
    count: usize = 0,
    entries: [most]W.AssetEntry = undefined,
    ids: [most][2]W.AssetId = undefined,
    froms: [most][16]u8 = undefined,

    const most = 512;

    /// `name` must last until the next flush.
    pub fn add(b: *Batch, hash: u64, name: ?[]const u8, from: []const u8, bytes: u64) error{Canceled}!void {
        const i = b.count;
        b.ids[i] = idsOf(hash, name orelse "");
        @memcpy(b.froms[i][0..from.len], from);
        b.entries[i] = .{ .kind = .file, .ids = .from(b.ids[i][0..if (name == null) 1 else 2]), .type = .empty, .from = .from(b.froms[i][0..from.len]), .size = .from(bytes) };
        b.count += 1;
        if (b.count == most) try b.flush();
    }

    pub fn flush(b: *Batch) error{Canceled}!void {
        said.list(.from(b.entries[0..b.count]));
        b.count = 0;
        if (b.tasks.checkCancel()) return error.Canceled;
    }
};

/// The hash first, as most only have that.
fn idsOf(hash: u64, path: []const u8) [2]W.AssetId {
    return .{
        .{ .kind = .hash, .scope = .empty, .text = .empty, .value = hash },
        .{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 },
    };
}

pub const ReadError = error{ NotFound, Unsupported, Failed };

/// For `AssetSource`, from the `data` files themselves, as the game's own ways need its path.
pub fn readOne(given_ids: skry.ConstSlice(W.AssetId), offset: u64, given_into: skry.Slice(u8)) ReadError!u64 {
    const ids = given_ids.slice();
    const into = given_into.slice();
    if (@atomicLoad(u8, &archives.isOpen, .acquire) != 1) return rt.explain(runtime, error.NotFound, "the game hasn't opened its archives yet", .{});
    const hash = for (ids) |id| {
        if (id.kind == .hash) break id.value;
    } else return error.NotFound;
    if (isFound(findLoose(hash))) {
        const path = for (ids) |id| {
            if (id.kind == .path) break id.text.slice();
        } else return rt.explain(runtime, error.Unsupported, "it's a file outside the archives, and its name isn't known yet", .{});
        const name = std.mem.concat(memory.allocator, u8, &.{ "data/", path }) catch return noMemory();
        defer memory.allocator.free(name);
        return readFile(name, offset, into);
    }
    const found = findPacked(hash);
    if (!isFound(found)) return error.NotFound;
    // An empty path isn't in any
    const one = packedAt(@truncate(found), @truncate(found >> 32)) orelse return 0;
    if (offset >= one.size) return 0;
    const start_: usize = @intCast(one.start + offset);
    const wanted = into[0..@min(into.len, one.size - offset)];
    var text: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&text, "data.{d}", .{one.file}) catch unreachable;
    if (one.isStored()) return readFile(name, one.chunk + start_, wanted);
    const block = memory.allocator.alloc(u8, one.packed_size) catch return noMemory();
    defer memory.allocator.free(block);
    const whole = memory.allocator.alloc(u8, @min(start_ + wanted.len, one.chunk_size)) catch return noMemory();
    defer memory.allocator.free(whole);
    if (try readFile(name, one.chunk, block) != block.len) return rt.explain(runtime, error.Failed, "{s} is cut short", .{name});
    Packed.unpack(block, whole) catch return rt.explain(runtime, error.Failed, "can't unpack its part of {s}", .{name});
    const from = whole[@min(start_, whole.len)..];
    @memcpy(wanted[0..from.len], from);
    return from.len;
}

pub fn noMemory() ReadError {
    return rt.explain(runtime, error.Failed, "out of memory", .{});
}

/// From one in the game's folder. How much there was.
fn readFile(name: []const u8, offset: u64, into: []u8) ReadError!usize {
    const path = files.fullPath(.game, .from(name)).get() catch |err| return rt.explain(runtime, error.Failed, "can't find {s}: {t}", .{ name, err });
    const file = std.Io.Dir.cwd().openFile(io, path.slice(), .{}) catch |err| return switch (err) {
        error.FileNotFound => rt.explain(runtime, error.NotFound, "{s} doesn't exist", .{path.slice()}),
        else => rt.explain(runtime, error.Failed, "can't open {s}: {t}", .{ path.slice(), err }),
    };
    defer file.close(io);
    return file.readPositionalAll(io, into, offset) catch |err| rt.explain(runtime, error.Failed, "can't read {s}: {t}", .{ path.slice(), err });
}

fn onExists(path: *skry.String) callconv(.c) bool {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    const is_there = @as(Relink.assetExists_fn, @ptrFromInt(exists))(path);
    a.say(a.outcome(is_there, true), true);
    return is_there;
}

fn onSize(path: *skry.String) callconv(.c) i64 {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    const bytes = @as(Relink.assetSize_fn, @ptrFromInt(size))(path);
    a.say(a.outcome(bytes != 0, true), true);
    return bytes;
}

/// We only learn whether there's one to load, not the result.
fn onLoad(kind: u32, path: *skry.String, done: ?*u8, context: usize, more: usize) callconv(.c) usize {
    {
        var a: Asked = undefined;
        a.init(path);
        defer a.deinit();
        a.say(a.outcome(false, false), false);
    }
    return @as(Relink.loadAsset_fn, @ptrFromInt(load))(kind, path, done, context, more);
}

fn onRead(out: *Relink.AssetData, kind: usize, path: *skry.String) callconv(.c) *Relink.AssetData {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    const given = @as(Relink.readAsset_fn, @ptrFromInt(read))(out, kind, path);
    a.say(a.outcome(out.handle != 0, false), false);
    return given;
}

fn onOpen(out: *Relink.AssetReader, path: *skry.String) callconv(.c) *Relink.AssetReader {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    const given = @as(Relink.openAsset_fn, @ptrFromInt(open))(out, path);
    a.say(a.outcome(out.it != null, false), false);
    return given;
}

/// Only for packed files, as it calls `loadAsset` for the rest.
fn onListed(_: *Assets, cpu: *W.Cpu) void {
    if (cpu.rcx == 0 or cpu.rdx == 0) return;
    var a: Asked = undefined;
    a.initNormal(@as([*]const u8, @ptrFromInt(cpu.rcx))[0..cpu.rdx]);
    defer a.deinit();
    if (a.place != null and !a.isLoose()) a.say(.asked, false);
}

/// One the game asks for. Its path's taken before the game gets it, which may change it.
const Asked = struct {
    /// Empty if it shouldn't be reported: the archives aren't open, or out of memory.
    path: []const u8,
    hash: ?u64,

    /// Where it's from, or null if it doesn't exist.
    place: ?[]const u8,
    memory: ?[]u8,
    short: [512]u8,
    place_text: [16]u8,

    fn init(a: *Asked, given: *const skry.String) void {
        a.reset();
        const text = given.slice();
        if (archives.isOpen != 1 or text.len == 0) return;
        const into = if (text.len <= a.short.len) a.short[0..text.len] else more: {
            a.memory = @as([*]u8, @ptrCast(memory.heap.alloc(text.len, 1) orelse return))[0..text.len];
            break :more a.memory.?;
        };
        a.path = normal(text, into) orelse {
            // Paths outside `data` are never in the archives
            a.path = into;
            return;
        };
        a.find();
    }

    /// `path` is already normalized for the game's hash, and must last until it's reported.
    fn initNormal(a: *Asked, path: []const u8) void {
        a.reset();
        if (archives.isOpen != 1) return;
        a.path = path;
        a.find();
    }

    fn reset(a: *Asked) void {
        a.path = "";
        a.hash = null;
        a.place = null;
        a.memory = null;
    }

    fn find(a: *Asked) void {
        const hash = hashOf(a.path);
        a.hash = hash;
        if (isFound(findLoose(hash))) {
            a.place = "loose";
            return;
        }
        const at = findPacked(hash);
        if (isFound(at)) a.place = a.placeOf(@truncate(at), @truncate(at >> 32));
    }

    fn deinit(a: *Asked) void {
        if (a.memory) |m| memory.heap.free(m.ptr, m.len, 1);
    }

    fn isLoose(a: *const Asked) bool {
        return std.mem.eql(u8, a.place orelse return false, "loose");
    }

    fn placeOf(a: *Asked, archive: u32, i: u32) []const u8 {
        const one = packedAt(archive, i) orelse return "packed";
        return std.fmt.bufPrint(&a.place_text, "data.{d}", .{one.file}) catch unreachable;
    }

    /// The game also gets nothing for an empty file, so it's only missing if it isn't anywhere.
    fn outcome(a: *const Asked, given: bool, only_checked: bool) W.AssetOutcome {
        if (given) return .loaded;
        if (a.place == null) return .missing;
        return if (only_checked) .loaded else .asked;
    }

    fn say(a: *const Asked, how: W.AssetOutcome, only_checked: bool) void {
        if (a.path.len == 0) return;
        const ids = idsOf(a.hash orelse 0, a.path);
        _ = said.used(.{
            .kind = .file,
            .ids = .from(ids[if (a.hash == null) 1 else 0..]),
            .type = .empty,
            .from = .from(a.place orelse ""),
            .outcome = how,
            .onlyChecked = only_checked,
        });
    }
};

/// The size of the packed file `path`, which is normalized for hashing. Null if there isn't one.
pub fn sizeOf(path: []const u8) ?u64 {
    const at = findPacked(hashOf(path));
    if (!isFound(at)) return null;
    return (packedAt(@truncate(at), @truncate(at >> 32)) orelse return null).size;
}

pub fn hashOf(path: []const u8) u64 {
    return std.hash.XxHash64.hash(archives.seed, path);
}

fn packedAt(archive: u32, i: u32) ?Packed {
    const all: [*]const ?*Relink.Archive = @ptrCast(archives.first orelse return null);
    return .at(@intFromPtr((all[archive] orelse return null).index orelse return null), i);
}

fn isFound(at: u64) bool {
    return at & 0x8000000080000000 == 0;
}

/// Normalizes `text` the way the game does before hashing, into `into`, which can be the same memory. Null if it isn't under `data`.
fn normal(text: []const u8, into: []u8) ?[]u8 {
    for (text, into) |c, *to| to.* = if (c == '\\') '/' else std.ascii.toLower(c);
    const data = "data/";
    const at = std.mem.indexOf(u8, into, data) orelse return null;
    const path = into[at + data.len ..];
    return if (path.len == 0) null else path;
}

test "a path as the game hashes it" {
    var into: [64]u8 = undefined;
    for ([_][]const u8{ "C:\\Example\\Data\\Model\\A.bin", "data/data/b.bin", "other/c.bin", "data/" }, [_]?[]const u8{ "model/a.bin", "data/b.bin", null, null }) |text, path| {
        const is = normal(text, into[0..text.len]);
        if (path) |p| try std.testing.expectEqualStrings(p, is.?) else try std.testing.expectEqual(null, is);
    }
}

test {
    _ = Tiles;
    _ = textures;
}
