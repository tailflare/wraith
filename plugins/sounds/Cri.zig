//! Opens the sounds in CRI's `.acb` and `.awb`, and in the cue sheets Unreal keeps an `.acb` in.

const std = @import("std");
const wraith = @import("wraith");
const Opener = @import("Opener.zig");
const Table = @import("cri/Table.zig");
const Acb = @import("cri/Acb.zig");
const Awb = @import("cri/Awb.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Cri = @This();

o: Opener,
handlers: [3]Skry.Owned = @splat(.none),

const Error = Opener.Error;

pub fn start(c: *Cri) void {
    const acb: W.AssetHandler = .{ .sound = .init(c, Of(acbFile).sound), .items = .init(c, acbItems), .read = .init(c, Of(acbFile).read) };
    c.handlers = .{
        c.o.handle("acb", acb),
        c.o.handle(cue_sheet, acb),
        c.o.handle("awb", .{ .sound = .init(c, Of(awbFile).sound), .items = .init(c, awbItems), .read = .init(c, Of(awbFile).read) }),
    };
}

/// CRI's class for one, with the `.acb` as its data.
const cue_sheet = "SoundAtomCueSheet";

/// Waits for what's being opened.
pub fn stop(c: *Cri) void {
    for (c.handlers) |h| h.drop();
}

/// One sound's bytes. Drop their owner.
const File = struct { blob: Skry.Blob, key: u16 };

/// What opens an item, as `fileOf` finds it.
fn Of(comptime fileOf: fn (*Cri, *const W.Asset, W.ByteReader, u64) Error!File) type {
    return struct {
        fn sound(c: *Cri, asset: W.Asset, data: W.ByteReader, item: u64) Error!W.Sound {
            const file = try fileOf(c, &asset, data, item);
            defer file.blob.owner.drop();
            return c.open(file);
        }

        fn read(c: *Cri, asset: W.Asset, data: W.ByteReader, item: u64) Error!Skry.Blob {
            return (try fileOf(c, &asset, data, item)).blob;
        }
    };
}

fn open(c: *Cri, file: File) Error!W.Sound {
    const bytes = file.blob.bytes.slice();
    const format = formatOf(bytes) orelse return c.o.fail(error.Unsupported, "its codec isn't supported", .{});
    if (file.key == 0) return c.o.open(file.blob, format, .{});
    const size = std.math.cast(u32, bytes.len) orelse return c.o.explained(error.Unreadable);
    // The key's only taken from an `.awb`
    const head = Awb.headFor(size, file.key);
    const one = c.o.api.runtime().blob(head.len + bytes.len);
    if (one.owner.table == null) return c.o.explained(error.OutOfMemory);
    defer one.owner.drop();
    const to = @constCast(one.bytes.slice());
    @memcpy(to[0..head.len], &head);
    @memcpy(to[head.len..], bytes);
    return c.o.open(one, .awb, .{});
}

fn formatOf(bytes: []const u8) ?W.SoundFormat {
    if (bytes.len < 4) return null;
    // An encrypted one has the top bit of each letter set
    const magic: [3]u8 = @as(@Vector(3, u8), bytes[0..3].*) & @as(@Vector(3, u8), @splat(0x7f));
    if (std.mem.eql(u8, &magic, "HCA")) return .hca;
    if (bytes[0] == 0x80 and bytes[1] == 0) return .adx;
    return null;
}

/// An `.acb`, and what it's in.
const Loaded = struct {
    blob: Skry.Blob,
    acb: Acb,

    fn load(c: *Cri, data: W.ByteReader) Error!Loaded {
        const blob = try c.o.readAll(data);
        errdefer blob.owner.drop();
        return .{ .blob = blob, .acb = Acb.parse(c.o.a, blob.bytes.slice()) catch |err| return c.o.explained(err) };
    }

    fn drop(l: *Loaded, c: *Cri) void {
        l.acb.deinit(c.o.a);
        l.blob.owner.drop();
    }
};

/// Its sounds are numbered as they come.
fn acbItems(c: *Cri, _: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    var l: Loaded = try .load(c, data);
    defer l.drop(c);
    for (l.acb.sounds, 0..) |s, i| try c.add(into, i, s, null, i);
}

fn acbFile(c: *Cri, asset: *const W.Asset, data: W.ByteReader, item: u64) Error!File {
    var l: Loaded = try .load(c, data);
    defer l.drop(c);
    if (item >= l.acb.sounds.len) return c.o.fail(error.NotFound, "there's no such sound in it", .{});
    const s = l.acb.sounds[@intCast(item)];
    if (s.streamed) |id| {
        const from = try c.streamOf(asset, &l.acb, s.port);
        defer from.drop();
        return c.fileIn(from, id);
    }
    const id = s.memory orelse return c.o.explained(error.Unreadable);
    const all = l.acb.inMemory();
    // Shares nothing with it, so it's copied
    const reader = c.o.api.bytes().reader(.{ .bytes = .from(all), .owner = .none }) catch |err| return c.o.failed(err);
    defer reader.drop();
    return c.fileIn(reader, id);
}

/// The `.awb` with what it streams, beside it unless it's a cue sheet.
fn streamOf(c: *Cri, asset: *const W.Asset, acb: *const Acb, port: u32) Error!W.ByteReader {
    const stem = std.fs.path.stem(std.fs.path.basenamePosix(Opener.pathOf(asset)));
    const said = acb.streamName(port) orelse stem;
    for ([_][2][]const u8{ .{ said, ".awb" }, .{ stem, ".awb" }, .{ stem, "_streamfiles.awb" } }) |parts| {
        const name = std.mem.concat(c.o.a, u8, &parts) catch return c.o.explained(error.OutOfMemory);
        defer c.o.a.free(name);
        if (try c.o.beside(asset, name)) |found| return found;
    }
    return c.o.fail(error.NotFound, "it's in {s}.awb, which can't be found", .{said});
}

/// Named by the `.acb` beside it.
fn awbItems(c: *Cri, asset: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    var awb: Awb = Awb.read(c.o.a, data) catch |err| return c.o.explained(err);
    defer awb.deinit(c.o.a);
    var l = try c.acbOf(&asset);
    defer if (l) |*one| one.drop(c);
    var by_id: std.hash_map.Auto(u32, Acb.Sound) = .empty;
    defer by_id.deinit(c.o.a);
    if (l) |*one| {
        const stem = std.fs.path.stem(std.fs.path.basenamePosix(Opener.pathOf(&asset)));
        for (one.acb.sounds) |s| {
            const id = s.streamed orelse continue;
            if (one.acb.streamName(s.port)) |name| if (!std.ascii.eqlIgnoreCase(name, stem)) continue;
            by_id.put(c.o.a, id, s) catch return c.o.explained(error.OutOfMemory);
        }
    }
    for (awb.sounds) |s| try c.add(into, s.id, by_id.get(s.id), s.size, s.id);
}

/// The one an `.awb` goes with, or null.
fn acbOf(c: *Cri, asset: *const W.Asset) Error!?Loaded {
    const stem = std.fs.path.stem(std.fs.path.basenamePosix(Opener.pathOf(asset)));
    const plain = if (std.mem.endsWith(u8, stem, "_streamfiles")) stem[0 .. stem.len - "_streamfiles".len] else stem;
    // Unreal's are named twice, for the package and what's in it
    for ([_][]const u8{ "acb", plain }) |ending| {
        const name = std.mem.concat(c.o.a, u8, &.{ plain, ".", ending }) catch return c.o.explained(error.OutOfMemory);
        defer c.o.a.free(name);
        const file = try c.o.beside(asset, name) orelse continue;
        defer file.drop();
        return try .load(c, file);
    }
    return null;
}

fn awbFile(c: *Cri, _: *const W.Asset, data: W.ByteReader, item: u64) Error!File {
    return c.fileIn(data, std.math.cast(u32, item) orelse return c.o.explained(error.Unreadable));
}

/// Sound `id` of an `.awb`.
fn fileIn(c: *Cri, data: W.ByteReader, id: u32) Error!File {
    var awb: Awb = Awb.read(c.o.a, data) catch |err| return c.o.explained(err);
    defer awb.deinit(c.o.a);
    const s = awb.of(id) orelse return c.o.fail(error.NotFound, "there's no sound {d} in it", .{id});
    return .{ .blob = data.read(s.at, s.size) catch |err| return c.o.failed(err), .key = awb.key };
}

/// By its cue, or `number` if none plays it.
fn add(c: *Cri, into: W.AssetItems, item: u64, sound: ?Acb.Sound, size: ?u64, number: u64) Error!void {
    const cue = if (sound) |s| s.cue else "";
    const nth = if (sound) |s| s.nth else null;
    const name = (if (cue.len == 0) std.fmt.allocPrint(c.o.a, "{d}", .{number}) else if (nth) |n| std.fmt.allocPrint(c.o.a, "{s} {d}", .{ cue, n }) else c.o.a.dupe(u8, cue)) catch return c.o.explained(error.OutOfMemory);
    defer c.o.a.free(name);
    Opener.add(into, item, name, size);
}

const tests = struct {
    test "a sound says its format, encrypted or not" {
        const testing = std.testing;
        try testing.expectEqual(.hca, formatOf("HCA\x00...").?);
        try testing.expectEqual(.hca, formatOf("\xc8\xc3\xc1\x00...").?);
        try testing.expectEqual(.adx, formatOf("\x80\x00\x01\x1c").?);
        try testing.expectEqual(null, formatOf("RIFF"));
        try testing.expectEqual(null, formatOf(""));
    }
};

test {
    _ = tests;
    _ = Table;
    _ = Acb;
    _ = Awb;
}
