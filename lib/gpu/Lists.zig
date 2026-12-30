//! Which of a frame's draws wrote each pixel, as `spots.slang` lays it out: how many entries, the last of each block and tile, then the entries. Reference counted.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Shared = @import("Shared.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const Lists = @This();

/// How many words are in a row of the texture.
const across = Shaders.listsAcross;

/// One tile, in pixels.
const tile = [2]u32{ Shaders.block[0] * Shaders.tileWidth, Shaders.block[1] * Shaders.tileHeight };

const entry_words = @sizeOf(Shaders.Entry) / 4;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),
room: Room,

/// A copy of the texture, once the frame's over. Null if `words` were read by themselves.
it: ?*Shared = null,

/// For what follows, as a game records on any thread.
lock: os.sync.Mutex = .{},

/// The targets there are lists for.
sizes: std.ArrayList(Tiles) = .empty,

/// How many words their blocks and tiles take, even if there's no room for them.
heads: u32 = 0,

/// How many draws there are.
draws: u32 = 0,

/// What's in the texture, once it's been read.
words: []const u32 = &.{},

/// A draw's number, and the size of what it's drawn into.
pub const Added = struct { draw: u32, width: u32, height: u32 };

/// A pixel of targets of a size.
pub const Place = struct { width: u32, height: u32, x: u32, y: u32 };

/// 16 MB as it is, which few frames need more than.
pub const Room = struct {
    heads: u32 = 1 << 20,
    entries: u32 = (3 << 20) / entry_words - 1,

    fn first(r: Room) u32 {
        return 1 + r.heads;
    }

    /// Of a texture with that much, whose pixels are words.
    pub fn size(r: Room) error{OutOfMemory}![2]u32 {
        const rows = (r.first() + @as(u64, r.entries) * entry_words + across - 1) / across;
        // No API has them bigger
        if (rows > 16384) return error.OutOfMemory;
        return .{ across, @intCast(rows) };
    }
};

const Tiles = struct {
    width: u32,
    height: u32,

    /// Where its blocks' lists are, then its tiles'.
    first: u32,

    fn count(t: Tiles) [2]u32 {
        return .{ std.math.divCeil(u32, t.width, tile[0]) catch unreachable, std.math.divCeil(u32, t.height, tile[1]) catch unreachable };
    }

    /// Where its tiles' lists are.
    fn tiles(t: Tiles) u32 {
        const n = t.count();
        return t.first + n[0] * n[1] * Shaders.tileWidth * Shaders.tileHeight;
    }

    fn end(t: Tiles) u32 {
        const n = t.count();
        return t.tiles() + n[0] * n[1];
    }
};

pub fn create(a: std.mem.Allocator, room: Room) error{OutOfMemory}!*Lists {
    const l = try a.create(Lists);
    l.* = .{ .a = a, .room = room };
    return l;
}

pub fn retain(l: *Lists) void {
    l.refs.retain();
}

/// Any thread.
pub fn release(l: *Lists) void {
    if (!l.refs.release()) return;
    if (l.it) |x| x.release();
    l.sizes.deinit(l.a);
    l.a.free(l.words);
    l.a.destroy(l);
}

/// For another frame, whose texture is 0 again.
pub fn clear(l: *Lists) void {
    l.lock.lock();
    defer l.lock.unlock();
    l.draws = 0;
}

/// The next draw's number, which has written nothing yet.
pub fn next(l: *Lists, width: u32, height: u32) Added {
    l.lock.lock();
    defer l.lock.unlock();
    defer l.draws += 1;
    return .{ .draw = l.draws, .width = width, .height = height };
}

/// What `csSpots` is given for a draw, and how often it's run.
pub const Adding = struct {
    added: Added,
    how: Shaders.Lists,
    groups: [2]u32,
};

/// Adds a draw into a target of this size.
pub fn add(l: *Lists, width: u32, height: u32, samples: u32) root.Error!Adding {
    const t = try l.tilesOf(width, height);
    const added = l.next(width, height);
    return .{
        .added = added,
        .how = .{ .across = t.count()[0], .blocks = t.first, .tiles = t.tiles(), .entries = l.room.first(), .draw = added.draw, .room = l.room.entries, .width = width, .height = height, .samples = samples },
        .groups = t.count(),
    };
}

fn tilesOf(l: *Lists, width: u32, height: u32) root.Error!Tiles {
    l.lock.lock();
    defer l.lock.unlock();
    const t = l.find(width, height) orelse t: {
        const t: Tiles = .{ .width = width, .height = height, .first = 1 + l.heads };
        try l.sizes.append(l.a, t);
        l.heads = t.end() - 1;
        break :t t;
    };
    return if (t.end() > l.room.first()) error.Unsupported else t;
}

fn find(l: *const Lists, width: u32, height: u32) ?Tiles {
    return for (l.sizes.items) |t| {
        if (t.width == width and t.height == height) break t;
    } else null;
}

/// Has what its texture had, as far as that's used.
pub fn give(l: *Lists, bytes: []const u8) error{OutOfMemory}!void {
    const used = @min(std.mem.readInt(u32, bytes[0..4], .little), l.room.entries);
    const words = try l.a.alloc(u32, l.room.first() + used * entry_words);
    @memcpy(std.mem.sliceAsBytes(words), bytes[0 .. words.len * 4]);
    l.a.free(l.words);
    l.words = words;
}

/// How much a frame like this one takes, if there was too little.
pub fn needed(l: *const Lists) ?Room {
    if (l.words.len == 0) return null;
    const used = l.words[0];
    if (used <= l.room.entries and l.heads <= l.room.heads) return null;
    // The next can need more
    return .{ .heads = @max(l.heads +| l.heads / 4, l.room.heads), .entries = @max(used +| used / 4, l.room.entries) };
}

/// Sets a bit in `out` for each draw that wrote the pixel at `p`.
pub fn at(l: *const Lists, p: Place, out: *std.DynamicBitSetUnmanaged) void {
    if (p.x >= p.width or p.y >= p.height or l.words.len == 0) return;
    const t = l.find(p.width, p.height) orelse return;
    if (t.end() > l.room.first()) return;
    const n = t.count()[0];
    const x = p.x % Shaders.block[0];
    const y = p.y % Shaders.block[1];
    l.follow(t.first + p.y / Shaders.block[1] * n * Shaders.tileWidth + p.x / Shaders.block[0], @as(u32, 1) << @intCast(y * Shaders.block[0] + x), out);
    l.follow(t.tiles() + p.y / tile[1] * n + p.x / tile[0], std.math.maxInt(u32), out);
}

/// How many pixels each draw wrote, in `a`.
pub fn pixels(l: *const Lists, a: std.mem.Allocator) error{OutOfMemory}![]u32 {
    const out = try a.alloc(u32, l.draws);
    @memset(out, 0);
    if (l.words.len == 0) return out;
    for (l.sizes.items) |t| {
        if (t.end() > l.room.first()) continue;
        for (t.first..t.tiles()) |head| {
            var each = l.entriesOf(head);
            while (each.next()) |e| if (e.draw < out.len) {
                out[e.draw] += @popCount(e.bits);
            };
        }
        const across_it = t.count()[0];
        for (t.tiles()..t.end(), 0..) |head, i| {
            const x: u32 = @intCast((i % across_it) * tile[0]);
            const y: u32 = @intCast((i / across_it) * tile[1]);
            var each = l.entriesOf(head);
            while (each.next()) |e| if (e.draw < out.len) {
                out[e.draw] += @as(u32, @min(tile[0], t.width - x)) * @min(tile[1], t.height - y);
            };
        }
    }
    return out;
}

fn follow(l: *const Lists, head: u32, bits: u32, out: *std.DynamicBitSetUnmanaged) void {
    var each = l.entriesOf(head);
    while (each.next()) |e| {
        // One can be added late, by a list that ran after the frame
        if (e.bits & bits != 0 and e.draw < out.bit_length) out.set(e.draw);
    }
}

const Entries = struct {
    l: *const Lists,
    at: u32,

    fn next(x: *Entries) ?Shaders.Entry {
        if (x.at == 0 or x.at > x.l.room.entries) return null;
        const e = std.mem.bytesToValue(Shaders.Entry, std.mem.sliceAsBytes(x.l.words[x.l.room.first() + (x.at - 1) * entry_words ..][0..entry_words]));
        x.at = e.next;
        return e;
    }
};

fn entriesOf(l: *const Lists, head: usize) Entries {
    return .{ .l = l, .at = l.words[head] };
}

const tests = struct {
    const testing = std.testing;

    test "which draws wrote a pixel, by its block and its tile" {
        const a = testing.allocator;
        const room: Room = .{ .heads = 300, .entries = 4 };
        const l = try Lists.create(a, room);
        defer l.release();
        const one = try l.add(70, 6, 1);
        try testing.expectEqual([2]u32{ 2, 1 }, one.groups);
        _ = try l.add(70, 6, 1);
        try testing.expectEqual(258, l.heads);
        // The next size has no room, but is told of
        try testing.expectError(error.Unsupported, l.add(64, 64, 1));
        var words: [301 + 4 * entry_words]u32 = @splat(0);
        words[0] = 2;
        words[one.how.blocks + 1] = 1;
        words[one.how.tiles] = 2;
        words[301..][0..6].* = .{ 0, 1 << 9, 1, 0, 0xFFFFFFFF, 0 };
        try l.give(std.mem.sliceAsBytes(&words));
        for ([_][2]u32{ .{ 9, 1 }, .{ 8, 1 }, .{ 65, 1 } }, [_][2]bool{ .{ true, true }, .{ true, false }, .{ false, false } }) |p, wanted| {
            var out: std.DynamicBitSetUnmanaged = try .initEmpty(a, l.draws);
            defer out.deinit(a);
            l.at(.{ .width = 70, .height = 6, .x = p[0], .y = p[1] }, &out);
            for (wanted, 0..) |x, i| try testing.expectEqual(x, out.isSet(i));
        }
        const wrote = try l.pixels(a);
        defer a.free(wrote);
        try testing.expectEqualSlices(u32, &.{ 64 * 6, 1 }, wrote);
        try testing.expectEqual(387 + 387 / 4, l.needed().?.heads);
    }
};

test {
    _ = tests;
}
