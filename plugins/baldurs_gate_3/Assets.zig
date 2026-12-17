//! Lists the files in the game's paks and `Data` folder, and logs which ones it opens. Changes nothing.

const std = @import("std");
const Pak = @import("Pak.zig");
const Paks = @import("Paks.zig");
const Tiles = @import("Tiles.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Game = @import("baldurs_gate_3").BaldursGate3;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Assets = @This();

hooks: [2]W.Hook = @splat(.none),
tasks: W.Tasks = .none,
log: W.Log = .none,

/// Opens its textures, including those streamed in tiles.
pictures: Skry.Owned = .none,
tiles: Tiles = .{},

/// What says all there is.
listing: W.TaskGroup = .none,
lister: Lister = undefined,

/// For finished work, or on a thread that can block.
const io = std.Io.Threaded.global_single_threaded.io();
const a = memory.allocator;

/// There before the detours' first calls.
var said: W.AssetSource = .none;

/// The game's `Data` folder, with `/` and one on its end.
var folder: []const u8 = "";
var dataPath: ?*?*Game.Text = null;
var open: usize = 0;
var stream: usize = 0;

// Reads still running when it stops use these
var paks: Paks = .{ .allocator = a };
var files: W.Files = .none;
var images: W.Images = .none;
pub var runtime: rt.Runtime = undefined;

/// If anything it needs is missing, it does nothing, and the log says why.
pub fn start(x: *Assets, given: W.Api) void {
    files = given.files();
    images = given.images();
    runtime = given.runtime();
    x.tasks = given.tasks();
    x.log = given.log();
    const all = Game.packages_find() orelse return;
    dataPath = Game.dataPath_find() orelse return;
    const at_open = Game.openFile_find() orelse return;
    const at_stream = Game.openStreamed_find() orelse return;
    const lock = Game.tryLockShared_find() orelse return;
    const unlock = Game.unlockShared_find() orelse return;
    folder = folderOf() catch return x.warn("can't find the game's Data folder, so there are no assets to list", "");
    said = given.assets().addSource(.from("Files"), .{}, .from(readOne));
    if (said.table == null) return;
    x.pictures = given.assets().handle(.from(&[_]W.AssetType{.{ .name = .from("dds"), .label = .from("Textures"), .icon = .from("image") }}), .from(openTexture), .none);
    x.tiles.start(given);
    x.listing = x.tasks.group();
    x.lister = .{ .assets = x, .packages = all, .lock = lock, .unlock = unlock };
    if (x.listing.table != null) _ = x.listing.start(.init(&x.lister, Lister.run));
    x.hook(given.hooks(), at_open, at_stream) catch |err| x.warn("can't hook how the game opens files, so used assets won't show", rt.explanation(runtime, err));
}

/// Direct, as the game opens many at a time.
fn hook(x: *Assets, hooks: W.Hooks, at_open: Game.openFile_fn, at_stream: Game.openStreamed_fn) !void {
    x.hooks[0] = try hooks.add(@intFromPtr(at_open), @intFromPtr(&onOpen), .{ .original = &open, .direct = true }).get();
    x.hooks[1] = try hooks.add(@intFromPtr(at_stream), @intFromPtr(&onStream), .{ .original = &stream, .direct = true }).get();
}

pub fn stop(x: *Assets) void {
    for (x.hooks) |one| if (one.table != null) one.drop();
    if (x.listing.table != null) {
        @atomicStore(bool, &x.lister.is_over, true, .monotonic);
        x.listing.drop();
    }
    if (x.pictures.table != null) x.pictures.drop();
    x.tiles.stop();
    if (said.table != null) said.drop();
    said = .none;
    paks.deinit();
    a.free(folder);
    folder = "";
    x.* = .{};
}

fn warn(x: *Assets, text: []const u8, why: []const u8) void {
    x.log.write(.err, .from(text));
    if (why.len > 0) x.log.write(.err, .from(why));
}

/// Its exes are in `bin`, beside `Data`.
fn folderOf() ![]const u8 {
    const exe = try files.fullPath(.game, .from("bg3.exe")).get();
    const bin = std.fs.path.dirnameWindows(exe.slice()) orelse return error.NotFound;
    const path = try std.mem.concat(a, u8, &.{ std.fs.path.dirnameWindows(bin) orelse return error.NotFound, "/Data/" });
    std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

pub const ReadError = error{ NotFound, Unsupported, Failed };

/// For `AssetSource`, from the paks themselves.
fn readOne(ids: skry.ConstSlice(W.AssetId), offset: u64, into: skry.Slice(u8)) ReadError!u64 {
    for (ids.slice()) |id| if (id.kind == .path) return read(id.text.slice(), offset, into.slice());
    return error.NotFound;
}

/// Reads from `offset` in the file at `path` into `into`, and returns how much.
pub fn read(path: []const u8, offset: u64, into: []u8) ReadError!usize {
    const found = (paks.find(path) catch return noMemory()) orelse return rt.explain(runtime, error.NotFound, "not found in any pak listed so far", .{});
    defer found.deinit();
    switch (found.kind) {
        .solid => return rt.explain(runtime, error.Unsupported, "{s} is packed whole, so a file in it can't be read alone", .{found.path}),
        .pak => return Pak.read(a, io, found.path, found.place, offset, into) catch |err| explained(err, found.path),
        .loose => {
            const file = std.Io.Dir.cwd().openFile(io, found.path, .{}) catch |err| return rt.explain(runtime, if (err == error.FileNotFound) error.NotFound else error.Failed, "can't open {s}: {t}", .{ found.path, err });
            defer file.close(io);
            return file.readPositionalAll(io, into, offset) catch |err| rt.explain(runtime, error.Failed, "can't read {s}: {t}", .{ found.path, err });
        },
    }
}

fn explained(err: Pak.Error, path: []const u8) ReadError {
    return switch (err) {
        error.OutOfMemory => noMemory(),
        error.NotFound => rt.explain(runtime, error.NotFound, "{s}, or part of it, is missing", .{path}),
        error.Unsupported => rt.explain(runtime, error.Unsupported, "it's packed in {s} in an unsupported way", .{path}),
        error.Unreadable => rt.explain(runtime, error.Failed, "{s} is cut short or can't be unpacked", .{path}),
        error.Failed => rt.explain(runtime, error.Failed, "can't read {s}", .{path}),
    };
}

pub fn noMemory() ReadError {
    return rt.explain(runtime, error.Failed, "out of memory", .{});
}

pub fn pathOf(asset: W.Asset) ReadError![]const u8 {
    for (asset.ids.slice()) |id| if (id.kind == .path) return id.text.slice();
    return error.NotFound;
}

fn openTexture(asset: W.Asset, _: u64, _: u32) ReadError!W.Image {
    const size = std.math.cast(usize, asset.size.get() orelse return rt.explain(runtime, error.Unsupported, "unknown size", .{})) orelse return noMemory();
    const bytes = a.alloc(u8, size) catch return noMemory();
    defer a.free(bytes);
    const there = bytes[0..try read(try pathOf(asset), 0, bytes)];
    const decoded = rt.await(io, images.decode(.from(there), .from(null))) catch return error.Failed;
    return decoded.get() catch |err| rt.explain(runtime, if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{rt.explanation(runtime, err)});
}

/// Reports loose files, then each pak's files as the game opens it.
const Lister = struct {
    assets: *Assets,
    packages: *?*Game.Packages,
    lock: Game.tryLockShared_fn,
    unlock: Game.unlockShared_fn,

    /// Where it may block, it can't be told it's cancelled.
    is_over: bool = false,

    const Error = error{ OutOfMemory, Canceled };

    fn run(l: *Lister) void {
        l.listLoose() catch |err| switch (err) {
            error.Canceled => return,
            error.OutOfMemory => l.assets.warn("out of memory, some loose files aren't listed", ""),
        };
        // It opens most as it starts, and others with a mod or a language
        while (true) {
            l.listPaks() catch |err| switch (err) {
                error.Canceled => return,
                error.OutOfMemory => l.assets.warn("out of memory, some paks aren't listed", ""),
            };
            if (!l.assets.tasks.sleep(std.time.ns_per_s)) return;
        }
    }

    fn listLoose(l: *Lister) Error!void {
        const source, _ = try paks.add(folder, .loose, 0);
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const b = try Batch.create(arena.allocator(), l, source, "loose");
        var folders: std.ArrayList([]const u8) = .empty;
        try folders.append(arena.allocator(), "");
        while (folders.pop()) |in| {
            const whole = try std.mem.concat(arena.allocator(), u8, &.{ folder, in });
            const asked = files.list(.game, .from(whole));
            if (asked.table == null) continue;
            while (!asked.settled()) if (!l.assets.tasks.sleep(std.time.ns_per_ms)) {
                asked.drop();
                return error.Canceled;
            };
            // Settled, so it never waits
            const all = (rt.await(io, asked) catch continue).get() catch continue;
            for (all.slice()) |f| {
                const path = try std.mem.concat(arena.allocator(), u8, &.{ in, f.name.slice(), if (f.isFolder) "/" else "" });
                if (f.isFolder) try folders.append(arena.allocator(), path) else if (!isPak(path)) try b.add(path, .{ .start = 0, .packed_size = 0, .size = std.math.lossyCast(u32, f.size), .part = 0, .packing = .none });
            }
            try b.flush();
        }
    }

    fn listPaks(l: *Lister) Error!void {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        for (try l.opened(arena.allocator()), 1..) |path, order| {
            const source, const is_new = try paks.add(path, .pak, order);
            if (!is_new) continue;
            var one: One = .{ .lister = l, .path = path, .source = source };
            l.assets.tasks.blocking(.init(&one, One.run));
            if (@atomicLoad(bool, &l.is_over, .monotonic)) return error.Canceled;
            one.result catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => |e| l.assets.warn("can't list a pak's files", std.fmt.allocPrint(arena.allocator(), "{s}: {s}", .{ path, switch (e) {
                    error.Unsupported => "unsupported version",
                    error.Unreadable => "unknown format",
                    else => "can't read it",
                } }) catch path),
            };
        }
    }

    /// The paths of the game's open paks, in the order it searches them. Empty while it's changing them.
    fn opened(l: *Lister, arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        const all = @atomicLoad(?*Game.Packages, l.packages, .acquire) orelse return &.{};
        if (l.lock(&all.lock) == 0) return &.{};
        defer l.unlock(&all.lock);
        const first: [*]const ?*Game.Package = @ptrCast(all.first orelse return &.{});
        var paths: std.ArrayList([]const u8) = .empty;
        for (first[0..all.count]) |one| try paths.append(arena, try arena.dupe(u8, textOf(&(one orelse continue).path)));
        return paths.items;
    }
};

/// One pak, read where that may block.
const One = struct {
    lister: *Lister,
    path: []const u8,
    source: u32,
    result: (Pak.Error || error{Canceled})!void = {},

    fn run(o: *One) void {
        o.result = o.list();
    }

    fn list(o: *One) !void {
        var pak: Pak = try .open(a, io, o.path);
        defer pak.deinit(a);
        if (pak.is_solid) paks.setSolid(o.source);
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const b = try Batch.create(arena.allocator(), o.lister, o.source, std.fs.path.basename(o.path));
        for (0..pak.len()) |i| if (pak.placeAt(i)) |place| try b.add(pak.pathAt(i), place);
        try b.flush();
    }
};

/// Files to report next, many at a time.
const Batch = struct {
    lister: *Lister,
    source: u32,

    /// What they're all from.
    from: []const u8,
    count: usize = 0,
    paths: [most][]const u8 = undefined,
    files: [most]Paks.File = undefined,

    const most = 512;

    fn create(arena: std.mem.Allocator, lister: *Lister, source: u32, from: []const u8) error{OutOfMemory}!*Batch {
        const b = try arena.create(Batch);
        b.* = .{ .lister = lister, .source = source, .from = from };
        return b;
    }

    /// `path` must last until the next flush.
    fn add(b: *Batch, path: []const u8, place: Pak.Place) Lister.Error!void {
        b.paths[b.count] = path;
        b.files[b.count] = .{ .source = b.source, .place = place };
        b.count += 1;
        if (b.count == most) try b.flush();
    }

    fn flush(b: *Batch) Lister.Error!void {
        if (@atomicLoad(bool, &b.lister.is_over, .monotonic)) return error.Canceled;
        var is_first: [most]bool = undefined;
        try paks.put(b.paths[0..b.count], b.files[0..b.count], is_first[0..b.count]);
        var ids: [most][1]W.AssetId = undefined;
        var entries: [most]W.AssetEntry = undefined;
        var n: usize = 0;
        for (b.paths[0..b.count], b.files[0..b.count], is_first[0..b.count]) |path, file, is| if (is) {
            ids[n] = idsOf(path);
            entries[n] = .{ .kind = .file, .ids = .from(&ids[n]), .type = .empty, .from = .from(b.from), .size = .from(file.place.size) };
            n += 1;
        };
        said.list(.from(entries[0..n]));
        b.count = 0;
    }
};

fn idsOf(path: []const u8) [1]W.AssetId {
    return .{.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }};
}

fn onOpen(all: *u8, out: *i32, path: *Game.Text, access: u32, options: u32) callconv(.c) *i32 {
    var asked: Asked = undefined;
    asked.init(if (access & 3 == 1) textOf(path) else "");
    defer asked.deinit();
    const given = @as(Game.openFile_fn, @ptrFromInt(open))(all, out, path, access, options);
    asked.say(given.* != 0);
    return given;
}

fn onStream(file: *Game.StreamedFile) callconv(.c) bool {
    const is_first = file.state == 0 and file.flags & 1 != 0;
    const is_there = @as(Game.openStreamed_fn, @ptrFromInt(stream))(file);
    // What isn't in a pak went on to `onOpen`
    if (is_first and is_there and file.start != 0) {
        var asked: Asked = undefined;
        asked.init(textOf(&file.path));
        defer asked.deinit();
        asked.say(true);
    }
    return is_there;
}

/// One the game opens.
const Asked = struct {
    /// Empty if it shouldn't be logged: it's outside `Data`, a pak, or we're out of memory.
    path: []const u8,
    memory: ?[]u8,
    short: [512]u8,

    fn init(q: *Asked, text: []const u8) void {
        q.path = "";
        q.memory = null;
        if (text.len == 0 or isPak(text)) return;
        const into = if (text.len <= q.short.len) q.short[0..text.len] else more: {
            q.memory = a.alloc(u8, text.len) catch return;
            break :more q.memory.?;
        };
        const data = if (dataPath.?.*) |d| textOf(d) else "";
        q.path = normal(text, &.{ data, folder }, into) orelse "";
    }

    fn deinit(q: *Asked) void {
        if (q.memory) |m| a.free(m);
    }

    fn say(q: *const Asked, is_there: bool) void {
        if (q.path.len == 0) return;
        const ids = idsOf(q.path);
        _ = said.used(.{ .kind = .file, .ids = .from(&ids), .type = .empty, .from = .empty, .outcome = if (is_there) .loaded else .missing, .onlyChecked = false });
    }
};

/// Normalizes it like in the paks, into `into`, which is as long. Null if it isn't in any of `folders`.
fn normal(text: []const u8, folders: []const []const u8, into: []u8) ?[]const u8 {
    for (text, into) |c, *to| to.* = if (c == '\\') '/' else c;
    for (folders) |in| if (in.len > 0 and into.len > in.len) {
        const is_in = for (into[0..in.len], in) |c, d| {
            if (std.ascii.toLower(c) != std.ascii.toLower(if (d == '\\') '/' else d)) break false;
        } else true;
        if (is_in) return into[in.len..];
    };
    return null;
}

fn isPak(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".pak");
}

fn textOf(t: *const Game.Text) []const u8 {
    if (t.length <= 0) return "";
    const bytes: [*]const u8 = if (t.capacity > 15) @ptrCast(t.long orelse return "") else @ptrCast(t);
    return bytes[0..@intCast(t.length)];
}

test normal {
    var into: [64]u8 = undefined;
    const folders = [_][]const u8{ "../Data/", "C:/Example/Data/", "" };
    for ([_][]const u8{ "../Data/Public/A.lsf", "c:\\example\\data\\Public\\Data\\A.lsf", "C:/Example/Other/A.lsf", "../Data/" }, [_]?[]const u8{ "Public/A.lsf", "Public/Data/A.lsf", null, null }) |text, path| {
        const is = normal(text, &folders, into[0..text.len]);
        if (path) |p| try std.testing.expectEqualStrings(p, is.?) else try std.testing.expectEqual(null, is);
    }
}

test textOf {
    const long = "longer than fits in it";
    var t: Game.Text = std.mem.zeroes(Game.Text);
    t.length = long.len;
    t.capacity = 31;
    t.long = @ptrCast(@constCast(long.ptr));
    try std.testing.expectEqualStrings(long, textOf(&t));
    t.length = 3;
    t.capacity = 15;
    @memcpy(@as([*]u8, @ptrCast(&t))[0..3], "abc");
    try std.testing.expectEqualStrings("abc", textOf(&t));
    t.length = 0;
    try std.testing.expectEqualStrings("", textOf(&t));
}
