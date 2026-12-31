//! Opens the sounds in FMOD's `.bank` and `.fsb`.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Opener = @import("Opener.zig");
const Fsb = @import("fmod/Fsb.zig");
const Mp3 = @import("fmod/Mp3.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Fmod = @This();

o: Opener,
handlers: [2]Skry.Owned = @splat(.none),

const Error = Opener.Error;

pub fn start(f: *Fmod) void {
    const with: W.AssetHandler = .{ .sound = .init(f, sound), .items = .init(f, items), .read = .init(f, read) };
    f.handlers = .{ f.o.handle("bank", with), f.o.handle("fsb", with) };
}

/// Waits for what's being opened.
pub fn stop(f: *Fmod) void {
    for (f.handlers) |h| h.drop();
}

/// Its sounds are numbered as they come.
fn items(f: *Fmod, _: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    var all: Fsb = Fsb.read(f.o.a, data) catch |err| return f.o.explained(err);
    defer all.deinit(f.o.a);
    for (all.sounds, 0..) |s, i| {
        var number: [20]u8 = undefined;
        Opener.add(into, i, if (s.name.len > 0) s.name else std.fmt.bufPrint(&number, "{d}", .{i}) catch unreachable, s.size);
    }
}

/// One of them, and all in `arena` but what's in `file`, which is an `.fsb` of its own.
const One = struct {
    about: Fsb.Sound,
    file: Skry.Blob,

    /// Its channels' MP3s, if it's MPEG.
    parts: []const []const u8,
};

/// Drop its file.
fn one(f: *Fmod, arena: std.mem.Allocator, data: W.ByteReader, item: u64) Error!One {
    const all = Fsb.read(arena, data) catch |err| return f.o.explained(err);
    if (item >= all.sounds.len) return f.o.fail(error.NotFound, "there's no such sound in it", .{});
    const s = all.sounds[@intCast(item)];
    const bytes = data.read(s.at, s.size) catch |err| return f.o.failed(err);
    defer bytes.owner.drop();
    const file = f.blobOf(&.{ s.head, bytes.bytes.slice() }) orelse return f.o.explained(error.OutOfMemory);
    errdefer file.owner.drop();
    return .{ .about = s, .file = file, .parts = if (s.is_mpeg) Mp3.split(arena, bytes.bytes.slice(), s.channels) catch return f.o.explained(error.OutOfMemory) else &.{} };
}

fn blobOf(f: *Fmod, parts: []const []const u8) ?Skry.Blob {
    var size: usize = 0;
    for (parts) |p| size += p.len;
    const blob = f.o.api.runtime().blob(size);
    if (blob.owner.table == null) return null;
    var at: usize = 0;
    for (parts) |p| {
        @memcpy(@constCast(blob.bytes.slice())[at..][0..p.len], p);
        at += p.len;
    }
    return blob;
}

/// An `.mp3` if that's all it is, or an `.fsb` of its own.
fn read(f: *Fmod, _: W.Asset, data: W.ByteReader, item: u64) Error!Skry.Blob {
    var arena: std.heap.ArenaAllocator = .init(f.o.a);
    defer arena.deinit();
    const s = try f.one(arena.allocator(), data, item);
    if (s.parts.len != 1) return s.file;
    defer s.file.owner.drop();
    return f.blobOf(s.parts) orelse f.o.explained(error.OutOfMemory);
}

fn sound(f: *Fmod, _: W.Asset, data: W.ByteReader, item: u64) Error!W.Sound {
    var arena: std.heap.ArenaAllocator = .init(f.o.a);
    defer arena.deinit();
    const s = try f.one(arena.allocator(), data, item);
    defer s.file.owner.drop();
    if (!s.about.is_mpeg) return f.o.open(s.file, .fsb, .{});
    if (s.parts.len == 0) return f.o.explained(error.Unreadable);
    const loop: ?W.SoundLoop = if (s.about.loop) |l| .{ .start = l.start -| decoder_delay, .end = l.end -| decoder_delay } else null;
    var opened: std.ArrayList(W.Sound) = .empty;
    errdefer for (opened.items) |x| x.drop();
    for (s.parts) |p| {
        const file = f.blobOf(&.{p}) orelse return f.o.explained(error.OutOfMemory);
        defer file.owner.drop();
        opened.append(arena.allocator(), try f.o.open(file, .mp3, .{ .loop = .from(loop) })) catch return f.o.explained(error.OutOfMemory);
    }
    if (opened.items.len == 1) return opened.items[0];
    return Joined.create(f, opened.items, loop) catch f.o.explained(error.OutOfMemory);
}

/// Frames of an MP3's start that Windows leaves out, and FMOD doesn't.
const decoder_delay = 528;

/// Several sounds played at once, their channels side by side.
const Joined = struct {
    f: *Fmod,
    parts: []W.Sound,
    about: W.SoundInfo,

    /// Takes `parts`, unless it fails.
    fn create(f: *Fmod, parts: []const W.Sound, loop: ?W.SoundLoop) error{OutOfMemory}!W.Sound {
        const j = try f.o.a.create(Joined);
        errdefer f.o.a.destroy(j);
        j.* = .{ .f = f, .parts = try f.o.a.dupe(W.Sound, parts), .about = parts[0].info() };
        j.about.loop = .from(loop);
        for (parts[1..]) |p| {
            const its = p.info();
            j.about.channels += its.channels;
            j.about.length = @min(j.about.length, its.length);
        }
        return .from(j);
    }

    pub fn drop(j: *Joined) void {
        for (j.parts) |p| p.drop();
        j.f.o.a.free(j.parts);
        j.f.o.a.destroy(j);
    }

    pub fn info(j: *Joined) W.SoundInfo {
        return j.about;
    }

    pub fn read(j: *Joined, at: u64, count: u64) W.AudioError.Error!Skry.Blob {
        const r = j.f.o.api.runtime();
        const frame = @as(usize, j.about.channels) * @sizeOf(f32);
        const n: usize = @intCast(@min(count, j.about.length -| at));
        var blob = r.blob(n * frame);
        if (n > 0 and blob.owner.table == null) return rt.explain(r, error.Failed, "out of memory", .{});
        errdefer blob.owner.drop();
        const to = @constCast(blob.bytes.slice());
        var got = n;
        var before: usize = 0;
        for (j.parts) |p| {
            const size = @as(usize, p.info().channels) * @sizeOf(f32);
            const some = try p.read(at, n);
            defer some.owner.drop();
            const from = some.bytes.slice();
            got = @min(got, from.len / size);
            for (0..got) |i| @memcpy(to[i * frame + before ..][0..size], from[i * size ..][0..size]);
            before += size;
        }
        blob.bytes = .from(to[0 .. got * frame]);
        return blob;
    }

    /// Only Wraith reads it, in tasks.
    pub fn readAsync(_: *Joined, _: u64, _: u64) Skry.Promise(skry.Result(W.AudioError, Skry.Blob)) {
        return .none;
    }
};

test {
    _ = Fsb;
    _ = Mp3;
}
