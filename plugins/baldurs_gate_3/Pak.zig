//! Reads `LSPK` paks. Big ones are split into parts, like `Textures_1.pak`. Only on threads that can block.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Pak = @This();

pub const Error = error{
    OutOfMemory,

    /// It isn't a pak, or it ends early.
    Unreadable,

    /// An unsupported version or compression.
    Unsupported,
    NotFound,
    Failed,
};

/// Its file list, each `item_size` bytes.
list: []const u8,

/// All of it is packed as one, so no file can be read alone.
is_solid: bool,

const version = 18;
const header_size = 40;
const item_size = 272;
const path_size = 256;

/// More than any has.
const most_items = 1 << 24;

/// Where a file is, and how it's packed there.
pub const Place = struct {
    start: u64,
    packed_size: u32,

    /// As read.
    size: u32,
    part: u8,
    packing: Packing,
};

pub const Packing = enum(u4) { none, zlib, lz4, zstd, _ };

pub fn open(a: Allocator, io: Io, path: []const u8) Error!Pak {
    const file = try openFile(io, path);
    defer file.close(io);
    var h: [header_size]u8 = undefined;
    try all(file, io, 0, &h);
    if (!std.mem.startsWith(u8, &h, "LSPK")) return error.Unreadable;
    if (int(u32, &h, 4) != version) return error.Unsupported;
    const at = int(u64, &h, 8);
    var sizes: [8]u8 = undefined;
    try all(file, io, at, &sizes);
    const count = int(u32, &sizes, 0);
    const packed_size = int(u32, &sizes, 4);
    if (count > most_items or packed_size > int(u32, &h, 16)) return error.Unreadable;
    const block = try a.alloc(u8, packed_size);
    defer a.free(block);
    try all(file, io, at + sizes.len, block);
    const list = try a.alloc(u8, @as(usize, count) * item_size);
    errdefer a.free(list);
    unpack(block, list) catch return error.Unreadable;
    return .{ .list = list, .is_solid = h[20] & 4 != 0 };
}

pub fn deinit(p: *Pak, a: Allocator) void {
    a.free(p.list);
}

pub fn len(p: *const Pak) usize {
    return p.list.len / item_size;
}

/// In `list`.
pub fn pathAt(p: *const Pak, i: usize) []const u8 {
    const text = p.list[i * item_size ..][0..path_size];
    return text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse path_size];
}

/// Null for one that a patch took out.
pub fn placeAt(p: *const Pak, i: usize) ?Place {
    const item = p.list[i * item_size ..][path_size..];
    const start = int(u32, item, 0) | (@as(u64, int(u16, item, 4)) << 32);
    if (start == 0xbeefdeadbeef) return null;
    const packing: Packing = @fromBackingInt(@as(u4, @truncate(item[7])));
    const packed_size = int(u32, item, 8);
    return .{ .start = start, .packed_size = packed_size, .size = if (packing == .none) packed_size else int(u32, item, 12), .part = item[6], .packing = packing };
}

/// Reads the file at `place` from `offset` into `into`. Returns the bytes read, which is less only at its end.
pub fn read(a: Allocator, io: Io, path: []const u8, place: Place, offset: u64, into: []u8) Error!usize {
    if (offset >= place.size) return 0;
    const from: usize = @intCast(offset);
    const wanted = into[0..@min(into.len, place.size - from)];
    const part = try partOf(a, path, place.part);
    defer a.free(part);
    const file = try openFile(io, part);
    defer file.close(io);
    switch (place.packing) {
        .none => try all(file, io, place.start + from, wanted),
        .lz4 => {
            const block = try a.alloc(u8, place.packed_size);
            defer a.free(block);
            try all(file, io, place.start, block);
            // Only unpacked as far as needed
            if (from == 0) {
                unpack(block, wanted) catch return error.Unreadable;
                return wanted.len;
            }
            const whole = try a.alloc(u8, from + wanted.len);
            defer a.free(whole);
            unpack(block, whole) catch return error.Unreadable;
            @memcpy(wanted, whole[from..]);
        },
        else => return error.Unsupported,
    }
    return wanted.len;
}

/// The caller's.
fn partOf(a: Allocator, path: []const u8, part: u8) error{OutOfMemory}![]const u8 {
    if (part == 0) return a.dupe(u8, path);
    const ending = std.fs.path.extension(path);
    return std.fmt.allocPrint(a, "{s}_{d}{s}", .{ path[0 .. path.len - ending.len], part, ending });
}

fn openFile(io: Io, path: []const u8) Error!Io.File {
    return Io.Dir.cwd().openFile(io, path, .{}) catch |err| if (err == error.FileNotFound) error.NotFound else error.Failed;
}

fn all(file: Io.File, io: Io, offset: u64, into: []u8) Error!void {
    const got = file.readPositionalAll(io, into, offset) catch return error.Failed;
    if (got != into.len) return error.Unreadable;
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// Unpacks an LZ4 block until `out` is full.
fn unpack(block: []const u8, out: []u8) error{Corrupt}!void {
    var from = block;
    var done: usize = 0;
    while (done < out.len) {
        if (from.len == 0) return error.Corrupt;
        const token = from[0];
        from = from[1..];
        const plain = try lengthOf(&from, token >> 4);
        if (plain > from.len) return error.Corrupt;
        const n = @min(plain, out.len - done);
        @memcpy(out[done..][0..n], from[0..n]);
        done += n;
        if (done == out.len) return;
        from = from[plain..];
        if (from.len < 2) return error.Corrupt;
        const back = int(u16, from, 0);
        from = from[2..];
        if (back == 0 or back > done) return error.Corrupt;
        const same = @min(try lengthOf(&from, token & 15) + 4, out.len - done);
        // It can overlap what it's writing
        for (out[done..][0..same], done - back..) |*to, i| to.* = out[i];
        done += same;
    }
}

/// 15 continues in the next bytes, until one that isn't 255.
fn lengthOf(from: *[]const u8, first: usize) error{Corrupt}!usize {
    var n = first;
    if (first < 15) return n;
    while (true) {
        if (from.len == 0) return error.Corrupt;
        const more = from.*[0];
        from.* = from.*[1..];
        n += more;
        if (more != 255) return n;
    }
}

const testing = std.testing;

/// `bytes` as a block that packs nothing.
fn plainBlock(a: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, 0xF0);
    var left = bytes.len - 15;
    while (left >= 255) : (left -= 255) try out.append(a, 255);
    try out.append(a, @intCast(left));
    try out.appendSlice(a, bytes);
    return out.items;
}

test "what's in one, and in its parts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // abc, then 20 more of it, then xy
    const block = [_]u8{ 0x3F, 'a', 'b', 'c', 3, 0, 1, 0x20, 'x', 'y' };
    const whole = "abcabcabcabcabcabcabcabxy";
    var items: [4][item_size]u8 = @splat(@splat(0));
    const starts = [_]u64{ header_size, 3, 0xbeefdeadbeef, header_size };
    for (&items, [_][]const u8{ "Public/a.lsf", "Public/b.lsf", "Public/gone.lsf", "Public/c.lsf" }, starts, [_]u8{ 0, 1, 0, 0 }, [_]u8{ 0x42, 0, 0, 0x43 }, [_]u32{ block.len, 4, 0, block.len }, [_]u32{ whole.len, 0, 0, whole.len }) |*item, path, start, part, packing, packed_size, size| {
        @memcpy(item[0..path.len], path);
        std.mem.writeInt(u48, item[256..262], @intCast(start), .little);
        item[262] = part;
        item[263] = packing;
        std.mem.writeInt(u32, item[264..268], packed_size, .little);
        std.mem.writeInt(u32, item[268..272], size, .little);
    }
    const list = try plainBlock(a, @ptrCast(&items));
    var header: [header_size]u8 = @splat(0);
    @memcpy(header[0..4], "LSPK");
    std.mem.writeInt(u32, header[4..8], version, .little);
    std.mem.writeInt(u64, header[8..16], header_size + block.len, .little);
    std.mem.writeInt(u32, header[16..20], @intCast(list.len + 8), .little);
    var sizes: [8]u8 = undefined;
    std.mem.writeInt(u32, sizes[0..4], items.len, .little);
    std.mem.writeInt(u32, sizes[4..8], @intCast(list.len), .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "Example.pak", .data = try std.mem.concat(a, u8, &.{ &header, &block, &sizes, list }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "Example_1.pak", .data = "---part" });
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "Example.pak" });

    const p: Pak = try .open(a, io, path);
    try testing.expectEqual(4, p.len());
    try testing.expect(!p.is_solid);
    try testing.expectEqualStrings("Public/b.lsf", p.pathAt(1));
    try testing.expectEqual(null, p.placeAt(2));
    var into: [64]u8 = undefined;
    try testing.expectEqualStrings(whole, into[0..try read(a, io, path, p.placeAt(0).?, 0, &into)]);
    try testing.expectEqualStrings(whole[20..], into[0..try read(a, io, path, p.placeAt(0).?, 20, &into)]);
    try testing.expectEqualStrings("cab", into[0..try read(a, io, path, p.placeAt(0).?, 2, into[0..3])]);
    try testing.expectEqualStrings("part", into[0..try read(a, io, path, p.placeAt(1).?, 0, &into)]);
    try testing.expectEqual(0, try read(a, io, path, p.placeAt(1).?, 4, &into));
    try testing.expectError(error.Unsupported, read(a, io, path, p.placeAt(3).?, 0, &into));

    try tmp.dir.writeFile(io, .{ .sub_path = "Example.pak", .data = header[0..20] });
    try testing.expectError(error.Unreadable, open(a, io, path));
}

test "a block that's cut short or wrong" {
    var out: [8]u8 = undefined;
    for ([_][]const u8{ &.{ 0x10, 'a', 2, 0 }, &.{0xF0}, &.{ 0x10, 'a' }, "" }) |block| try testing.expectError(error.Corrupt, unpack(block, &out));
}
