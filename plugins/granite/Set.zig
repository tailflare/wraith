//! Reads Granite tile sets: textures packed in one huge one, cut into tiles stored in `.gtp` page files. Tiles are read when needed. Format from LSLib.

const std = @import("std");
const blocks = @import("blocks.zig");
const fastlz = @import("fastlz.zig");
const Allocator = std.mem.Allocator;

const Set = @This();

pub const Error = error{
    OutOfMemory,

    /// It isn't laid out as a tile set is, or a file ends early.
    Unreadable,

    /// An unsupported version or kind of tile.
    Unsupported,
    NotFound,
    Failed,
};

/// Reads `file`, a page file or the `.gts` if empty, from `offset`. Returns the bytes read, less only at its end. Called from any thread, several at once.
pub const Read = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, file: []const u8, offset: u64, into: []u8) Error!usize,

    fn some(r: Read, file: []const u8, offset: u64, into: []u8) Error![]u8 {
        return into[0..@min(into.len, try r.run(r.context, file, offset, into))];
    }

    fn all(r: Read, offset: u64, into: []u8) Error!void {
        if ((try r.some("", offset, into)).len != into.len) return error.Unreadable;
    }

    /// `count` items of `size` bytes, from the `.gts`.
    fn items(r: Read, a: Allocator, offset: u64, count: u64, size: usize) Error![]u8 {
        // More than any set has, so it isn't one
        if (count > most / size) return error.Unreadable;
        const into = try a.alloc(u8, @intCast(count * size));
        try r.all(offset, into);
        return into;
    }

    const most = 1 << 30;
};

pub const Format = enum { bc3, bc3_srgb, bc5, bc7, bc7_srgb };

pub const Texture = struct {
    name: []const u8,
    width: u32,
    height: u32,
    x: u32,
    y: u32,
};

const Level = struct { width: u32, height: u32, offset: u64 };

/// How some of its tiles are packed.
const Packing = union(enum) {
    /// As blocks, through FastLZ.
    blocks,

    /// All one colour.
    flat,
    unknown,
};

read: Read,
arena: std.heap.ArenaAllocator,
textures: []const Texture,
layers: []const Format,

/// Its page files' names.
files: []const []const u8,
levels: []const Level,
packings: std.hash_map.Auto(u32, Packing),
page_size: u32,
tile_size: u32,

/// The border around each tile, repeating its neighbors.
border: u32,
tiles: struct { count: u32, offset: u64 },
ids: struct { count: u32, offset: u64 },

const header_size = 192;

/// Where a tile is in its files.
const Tile = struct { file: u16, page: u16, chunk: u16, id: u32 };
const tile_info_size = 12;

pub fn open(gpa: Allocator, read: Read) Error!Set {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var h: [header_size]u8 = undefined;
    try read.all(0, &h);
    if (!std.mem.eql(u8, h[0..4], "GRPG")) return error.Unreadable;
    // A page file's hash is twice as long from version 6
    const file_size: usize = switch (int(u32, &h, 4)) {
        5 => 536,
        6 => 544,
        else => return error.Unsupported,
    };
    const tile_size = int(u32, &h, 52);
    const border = int(u32, &h, 60);
    const page_size = int(u32, &h, 128);
    if (tile_size != int(u32, &h, 56)) return error.Unsupported;
    if (tile_size % 4 != 0 or border % 4 != 0 or tile_size > 4096 or border >= tile_size / 2 or page_size > 64 << 20 or page_size < 32) return error.Unreadable;

    const level_bytes = try read.items(a, int(u64, &h, 44), int(u32, &h, 40), 16);
    const levels = try a.alloc(Level, level_bytes.len / 16);
    for (levels, 0..) |*l, i| l.* = .{ .width = int(u32, level_bytes, i * 16), .height = int(u32, level_bytes, i * 16 + 4), .offset = int(u64, level_bytes, i * 16 + 8) };

    const file_bytes = try read.items(gpa, int(u64, &h, 136), int(u32, &h, 132), file_size);
    defer gpa.free(file_bytes);
    const files = try a.alloc([]const u8, file_bytes.len / file_size);
    for (files, 0..) |*f, i| f.* = try text(a, file_bytes[i * file_size ..][0..512]);

    // The values of layers whose tiles are packed as BC3
    var is_bc3: std.StaticBitSet(256) = .empty;
    var packings: std.hash_map.Auto(u32, Packing) = .empty;
    const packing_bytes = try read.items(gpa, int(u64, &h, 160), int(u32, &h, 156), 20);
    defer gpa.free(packing_bytes);
    for (0..packing_bytes.len / 20) |i| try packings.put(a, int(u32, packing_bytes, i * 20), switch (int(u32, packing_bytes, i * 20 + 4)) {
        0 => .flat,
        9 => blk: {
            var how: [56]u8 = undefined;
            if (int(u32, packing_bytes, i * 20 + 8) < how.len) break :blk .unknown;
            try read.all(int(u64, packing_bytes, i * 20 + 12), &how);
            if (std.mem.eql(u8, how[44..48], "BC3 ")) is_bc3.set(how[41]);
            break :blk if (std.mem.startsWith(u8, how[2..], "lz77\x00") and std.mem.startsWith(u8, how[18..], "fastlz0.1.0")) .blocks else .unknown;
        },
        else => .unknown,
    });

    const layers = try a.alloc(Format, int(u32, &h, 28) & 0xff);
    const layer_bytes = try read.items(a, int(u64, &h, 32), layers.len, 8);
    for (layers, 0..) |*l, i| l.* = formatOf(int(u32, layer_bytes, i * 8), is_bc3) orelse return error.Unsupported;

    const meta = try read.items(gpa, int(u64, &h, 148), int(u32, &h, 144), 1);
    defer gpa.free(meta);
    var textures: std.ArrayList(Texture) = .empty;
    try listTextures(a, &textures, meta, 0);
    return .{
        .read = read,
        .arena = arena,
        .textures = textures.items,
        .layers = layers,
        .files = files,
        .levels = levels,
        .packings = packings,
        .page_size = page_size,
        .tile_size = tile_size,
        .border = border,
        .tiles = .{ .count = int(u32, &h, 68), .offset = int(u64, &h, 72) },
        .ids = .{ .count = int(u32, &h, 88), .offset = int(u64, &h, 92) },
    };
}

/// A layer's, by what its values are.
fn formatOf(values: u32, is_bc3: std.StaticBitSet(256)) ?Format {
    if (values < 256 and is_bc3.isSet(values)) return if (values == 1) .bc3_srgb else .bc3;
    return switch (values) {
        1 => .bc7_srgb,
        2 => .bc5,
        4 => .bc7,
        else => null,
    };
}

pub fn deinit(s: *Set) void {
    s.arena.deinit();
}

/// The nodes in `bytes`, each with a name, kind, length and contents.
const Nodes = struct {
    bytes: []const u8,
    at: usize = 0,

    const Node = struct { name: [4]u8, kind: u8, bytes: []const u8 };
    const tree = 1;
    const string = 2;

    fn next(n: *Nodes) Error!?Node {
        if (n.at >= n.bytes.len) return null;
        const left = n.bytes[n.at..];
        if (left.len < 8) return error.Unreadable;
        var len: usize = int(u16, left, 6);
        var from: usize = 8;
        if (left[5] == 1) {
            if (left.len < 12) return error.Unreadable;
            len |= @as(usize, int(u32, left, 8) & 0xffff) << 16;
            from = 12;
        }
        if (len > left.len - from) return error.Unreadable;
        n.at += std.mem.alignForward(usize, from + len, 4);
        return .{ .name = left[0..4].*, .kind = left[4], .bytes = left[from..][0..len] };
    }
};

fn listTextures(a: Allocator, out: *std.ArrayList(Texture), bytes: []const u8, depth: usize) Error!void {
    if (depth > 16) return error.Unreadable;
    var all: Nodes = .{ .bytes = bytes };
    while (try all.next()) |n| {
        if (n.kind != Nodes.tree) continue;
        if (!std.mem.eql(u8, &n.name, "TXTR")) {
            try listTextures(a, out, n.bytes, depth + 1);
            continue;
        }
        var t: Texture = .{ .name = "", .width = 0, .height = 0, .x = 0, .y = 0 };
        var its: Nodes = .{ .bytes = n.bytes };
        while (try its.next()) |x| {
            if (x.kind == Nodes.string and std.mem.eql(u8, &x.name, "NAME")) t.name = try text(a, x.bytes);
            inline for (.{ .{ "WDTH", "width" }, .{ "HGHT", "height" }, .{ "XXXX", "x" }, .{ "YYYY", "y" } }) |named| if (std.mem.eql(u8, &x.name, named[0])) {
                if (x.bytes.len < 4) return error.Unreadable;
                @field(t, named[1]) = int(u32, x.bytes, 0);
            };
        }
        if (t.width == 0 or t.height == 0 or @max(t.width, t.height, t.x, t.y) > 1 << 20) return error.Unreadable;
        try out.append(a, t);
    }
}

/// UTF-16 up to where it ends.
fn text(a: Allocator, bytes: []const u8) Error![]const u8 {
    const units = try a.alloc(u16, bytes.len / 2);
    defer a.free(units);
    for (units, 0..) |*u, i| u.* = int(u16, bytes, i * 2);
    const end = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
    return std.unicode.utf16LeToUtf8Alloc(a, units[0..end]) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// The textures with tiles in `file`, in order.
pub fn texturesIn(s: *const Set, a: Allocator, file: usize) Error![]const u32 {
    if (file >= s.files.len) return error.NotFound;
    const there = try a.alloc(bool, s.textures.len);
    defer a.free(there);
    @memset(there, false);
    const ids = try s.read.items(a, s.ids.offset, s.ids.count, 4);
    defer a.free(ids);
    const infos = try s.read.items(a, s.tiles.offset, s.tiles.count, tile_info_size);
    defer a.free(infos);
    for (0..s.tiles.count) |i| {
        const tile = tileAt(infos[i * tile_info_size ..]);
        if (tile.file != file or tile.id >= s.ids.count) continue;
        const id = int(u32, ids, tile.id * @as(usize, 4));
        const level: u5 = @intCast((id >> 4) & 0xf);
        const size = @as(u64, s.tile_size - 2 * s.border) << level;
        const x = (id >> 20) * size;
        const y = ((id >> 8) & 0xfff) * size;
        for (s.textures, there) |t, *is| if (!is.* and x < t.x + t.width and t.x < x + size and y < t.y + t.height and t.y < y + size) {
            is.* = true;
        };
    }
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(a);
    for (there, 0..) |is, i| if (is) try out.append(a, @intCast(i));
    return out.toOwnedSlice(a);
}

fn tileAt(bytes: []const u8) Tile {
    return .{ .file = int(u16, bytes, 0), .page = int(u16, bytes, 2), .chunk = int(u16, bytes, 4), .id = int(u32, bytes, 8) };
}

/// One layer of a texture with all its levels, biggest first, each half the last.
pub const Picture = struct {
    format: Format,
    width: u32,
    height: u32,
    levels: u32,

    /// Its caller's.
    bytes: []u8,
};

/// A tile a picture needs, and its place there.
const Wanted = struct {
    /// Among all the set's.
    number: u32,
    tile: Tile = undefined,

    /// In blocks, from the picture's left and top. Negative if it starts before.
    x: i64,
    y: i64,
    level: Place,

    fn before(_: void, a: Wanted, b: Wanted) bool {
        return if (a.tile.file != b.tile.file) a.tile.file < b.tile.file else if (a.tile.page != b.tile.page) a.tile.page < b.tile.page else a.tile.chunk < b.tile.chunk;
    }
};

/// Where a level starts in a picture, and its size in blocks.
const Place = struct { start: usize, width: usize, height: usize };

const no_tile: u32 = 1 << 31;

/// `texture`'s `layer`, from the biggest level with all its tiles to the last made of whole blocks.
pub fn picture(s: *const Set, gpa: Allocator, texture: usize, layer: usize) Error!Picture {
    if (texture >= s.textures.len or layer >= s.layers.len) return error.NotFound;
    const t = s.textures[texture];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var wanted: std.ArrayList(Wanted) = .empty;
    var first: u5 = 0;
    var levels: u32 = 0;
    var size: usize = 0;
    for (s.levels, 0..) |l, i| {
        if (i > 20) break;
        const level: u5 = @intCast(i);
        if ((t.x | t.y | t.width | t.height) & ((@as(u32, 4) << level) - 1) != 0) break;
        const place: Place = .{ .start = size, .width = (t.width >> level) / 4, .height = (t.height >> level) / 4 };
        const had = wanted.items.len;
        if (!try s.want(a, &wanted, l, layer, (t.x >> level) / 4, (t.y >> level) / 4, place)) {
            wanted.shrinkRetainingCapacity(had);
            if (levels > 0) break;
            continue;
        }
        if (levels == 0) first = level;
        levels += 1;
        size += place.width * place.height * blocks.size;
    }
    if (levels == 0) return error.NotFound;
    try s.locate(a, wanted.items);
    std.mem.sort(Wanted, wanted.items, {}, Wanted.before);

    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    const across = s.tile_size / 4;
    // Each has the next level of itself after it
    const unpacked = try a.alloc(u8, blocks.size * (@as(usize, across) * across + @as(usize, across) / 2 * (across / 2)));
    const page = try a.alloc(u8, s.page_size);
    var there: []const u8 = "";
    for (wanted.items, 0..) |w, i| {
        if (i == 0 or w.tile.file != wanted.items[i - 1].tile.file or w.tile.page != wanted.items[i - 1].tile.page) {
            if (w.tile.file >= s.files.len) return error.Unreadable;
            there = try s.read.some(s.files[w.tile.file], @as(u64, w.tile.page) * s.page_size, page);
        }
        if (i == 0 or Wanted.before({}, wanted.items[i - 1], w)) try s.unpack(there, w.tile, s.layers[layer], unpacked);
        s.put(unpacked, w, out);
    }
    return .{ .format = s.layers[layer], .width = t.width >> first, .height = t.height >> first, .levels = levels, .bytes = out };
}

/// Adds the tiles for `place`'s size at `x`, `y` on level `l`, in blocks. False if one is missing.
fn want(s: *const Set, a: Allocator, out: *std.ArrayList(Wanted), l: Level, layer: usize, x: u32, y: u32, place: Place) Error!bool {
    const inside = (s.tile_size - 2 * s.border) / 4;
    const left = x / inside;
    const right = (x + place.width - 1) / inside;
    const top = y / inside;
    const bottom = (y + place.height - 1) / inside;
    if (right >= l.width or bottom >= l.height) return false;
    const row = try a.alloc(u8, (right + 1 - left) * s.layers.len * 4);
    defer a.free(row);
    for (top..bottom + 1) |ty| {
        try s.read.all(l.offset + (@as(u64, ty) * l.width + left) * s.layers.len * 4, row);
        for (left..right + 1) |tx| {
            const number = int(u32, row, ((tx - left) * s.layers.len + layer) * 4);
            if (number & no_tile != 0) return false;
            try out.append(a, .{ .number = number, .x = @as(i64, @intCast(tx * inside)) - x, .y = @as(i64, @intCast(ty * inside)) - y, .level = place });
        }
    }
    return true;
}

/// Where each tile is, read together where they're near each other.
fn locate(s: *const Set, a: Allocator, wanted: []Wanted) Error!void {
    std.mem.sort(Wanted, wanted, {}, struct {
        fn before(_: void, x: Wanted, y: Wanted) bool {
            return x.number < y.number;
        }
    }.before);
    const near = 4096;
    const bytes = try a.alloc(u8, near * tile_info_size);
    var i: usize = 0;
    while (i < wanted.len) {
        const from = wanted[i].number;
        var end = i;
        while (end < wanted.len and wanted[end].number - from < near) end += 1;
        const last = wanted[end - 1].number;
        if (last >= s.tiles.count) return error.Unreadable;
        try s.read.all(s.tiles.offset + @as(u64, from) * tile_info_size, bytes[0 .. (last + 1 - from) * tile_info_size]);
        for (wanted[i..end]) |*w| w.tile = tileAt(bytes[(w.number - from) * tile_info_size ..]);
        i = end;
    }
}

/// A tile of `page`, what there is of it, as blocks.
fn unpack(s: *const Set, page: []const u8, tile: Tile, format: Format, into: []u8) Error!void {
    // The file's own header is before its first
    const starts: usize = if (tile.page == 0) 24 else 0;
    if (page.len < starts + 4 or tile.chunk >= int(u32, page, starts)) return error.Unreadable;
    const at_start = starts + 4 + @as(usize, tile.chunk) * 4;
    if (page.len < at_start + 4) return error.Unreadable;
    const at: usize = int(u32, page, at_start);
    if (at > page.len or page.len - at < 12) return error.Unreadable;
    const len = int(u32, page, at + 8);
    if (len > page.len - at - 12) return error.Unreadable;
    const bytes = page[at + 12 ..][0..len];
    switch (s.packings.get(int(u32, page, at + 4)) orelse return error.Unreadable) {
        .blocks => {
            const made = fastlz.unpack(bytes, into) catch |err| return switch (err) {
                error.Unsupported => error.Unsupported,
                error.Corrupt => error.Unreadable,
            };
            const across = s.tile_size / 4;
            if (made < @as(usize, across) * across * blocks.size) return error.Unreadable;
        },
        .flat => {
            const one = switch (format) {
                .bc3, .bc3_srgb => blocks.bc3(if (bytes.len < 4) return error.Unreadable else bytes[0..4].*),
                .bc5 => blocks.bc5(if (bytes.len < 2) return error.Unreadable else bytes[0..2].*),
                .bc7, .bc7_srgb => blocks.bc7(if (bytes.len < 4) return error.Unreadable else bytes[0..4].*),
            };
            for (0..into.len / blocks.size) |i| into[i * blocks.size ..][0..blocks.size].* = one;
        },
        .unknown => return error.Unsupported,
    }
}

/// Copies the inside of a tile, without its border, to its place in `out`.
fn put(s: *const Set, tile: []const u8, w: Wanted, out: []u8) void {
    const across = s.tile_size / 4;
    const border = s.border / 4;
    const inside = across - 2 * border;
    const left: usize = @intCast(@max(0, -w.x));
    const right: usize = @intCast(@min(inside, @as(i64, @intCast(w.level.width)) - w.x));
    const top: usize = @intCast(@max(0, -w.y));
    const bottom: usize = @intCast(@min(inside, @as(i64, @intCast(w.level.height)) - w.y));
    for (top..bottom) |y| {
        const from = ((y + border) * across + border + left) * blocks.size;
        const row: usize = @intCast(w.y + @as(i64, @intCast(y)));
        const column: usize = @intCast(w.x + @as(i64, @intCast(left)));
        const to = w.level.start + (row * w.level.width + column) * blocks.size;
        @memcpy(out[to..][0 .. (right - left) * blocks.size], tile[from..][0 .. (right - left) * blocks.size]);
    }
}

test formatOf {
    var is_bc3: std.StaticBitSet(256) = .empty;
    for ([_]u32{ 1, 2, 4, 8, 300 }, [_]?Format{ .bc7_srgb, .bc5, .bc7, null, null }) |values, is| try std.testing.expectEqual(is, formatOf(values, is_bc3));
    is_bc3.set(1);
    is_bc3.set(8);
    for ([_]u32{ 1, 2, 8 }, [_]?Format{ .bc3_srgb, .bc5, .bc3 }) |values, is| try std.testing.expectEqual(is, formatOf(values, is_bc3));
}

test {
    _ = blocks;
    _ = fastlz;
}
