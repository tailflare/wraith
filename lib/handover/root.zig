//! Data a DLL passes to the next one loaded in its process, like a newer build: named lists of plain values in one block. Skips types whose layout changed.

const std = @import("std");

/// The alignment of the block and each list in it.
pub const alignment = 16;

const Header = extern struct {
    magic: u64 = 0x7265_766f_646e_6168,

    /// The whole block's.
    len: u64,
};

/// Then its name and its values, each padded to `alignment`.
const Piece = extern struct {
    tag: u64,
    name_len: u64,
    count: u64,

    /// Its values' size in bytes.
    size: u64,
};

pub const Writer = struct {
    gpa: std.mem.Allocator,

    /// All but the header.
    pieces: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Writer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(w: *Writer) void {
        w.pieces.deinit(w.gpa);
    }

    /// Pointers in `values` must be to things that outlive the writer, never into the block.
    pub fn put(w: *Writer, comptime T: type, name: []const u8, values: []const T) error{OutOfMemory}!void {
        const bytes = std.mem.sliceAsBytes(values);
        const piece: Piece = .{ .tag = comptime tagOf(T), .name_len = name.len, .count = values.len, .size = bytes.len };
        try w.pieces.ensureUnusedCapacity(w.gpa, @sizeOf(Piece) + padded(name.len) + padded(bytes.len));
        w.append(std.mem.asBytes(&piece));
        w.append(name);
        w.append(bytes);
    }

    fn append(w: *Writer, bytes: []const u8) void {
        w.pieces.appendSliceAssumeCapacity(bytes);
        w.pieces.appendNTimesAssumeCapacity(0, padded(bytes.len) - bytes.len);
    }

    /// The block's size.
    pub fn size(w: *const Writer) usize {
        return @sizeOf(Header) + w.pieces.items.len;
    }

    /// Writes the block, `size` long.
    pub fn write(w: *const Writer, block: []align(alignment) u8) void {
        std.debug.assert(block.len == w.size());
        @memcpy(block[0..@sizeOf(Header)], std.mem.asBytes(&Header{ .len = block.len }));
        @memcpy(block[@sizeOf(Header)..], w.pieces.items);
    }
};

/// What was left, good while its block is.
pub const Reader = struct {
    pieces: []align(alignment) const u8,

    /// The block at `address`, or null if it isn't one.
    pub fn at(address: usize) ?Reader {
        if (address == 0 or address % alignment != 0) return null;
        const header: *const Header = @ptrFromInt(address);
        if (header.magic != (Header{ .len = 0 }).magic or header.len < @sizeOf(Header)) return null;
        const block = @as([*]align(alignment) const u8, @ptrFromInt(address))[0..@intCast(header.len)];
        return .{ .pieces = block[@sizeOf(Header)..] };
    }

    /// The values left as `name`, if they're there as `T`s.
    pub fn get(r: Reader, comptime T: type, name: []const u8) ?[]const T {
        comptime std.debug.assert(@alignOf(T) <= alignment);
        var rest = r.pieces;
        while (rest.len >= @sizeOf(Piece)) {
            const piece: *const Piece = @ptrCast(rest.ptr);
            rest = @alignCast(rest[@sizeOf(Piece)..]);
            const name_room = padded(@intCast(piece.name_len));
            const room = name_room + padded(@intCast(piece.size));
            if (room > rest.len) return null;
            const named = std.mem.eql(u8, rest[0..@intCast(piece.name_len)], name);
            const values = rest[name_room..].ptr;
            rest = @alignCast(rest[room..]);
            if (!named) continue;
            if (piece.tag != (comptime tagOf(T)) or piece.size != piece.count * @sizeOf(T)) return null;
            return @as([*]const T, @ptrCast(@alignCast(values)))[0..@intCast(piece.count)];
        }
        return null;
    }

    /// The first entry named `name`, for things there's only one of.
    pub fn one(r: Reader, comptime T: type, name: []const u8) ?T {
        const values = r.get(T, name) orelse return null;
        return if (values.len == 0) null else values[0];
    }
};

fn padded(n: usize) usize {
    return std.mem.alignForward(usize, n, alignment);
}

/// Changes when `T`'s size or its fields' names, offsets or types do. Type names don't count, as they can change between builds.
fn tagOf(comptime T: type) u64 {
    @setEvalBranchQuota(1_000_000);
    var h: std.hash.Fnv1a_64 = .init();
    feed(&h, T);
    return h.final();
}

fn feed(comptime h: *std.hash.Fnv1a_64, comptime T: type) void {
    const info = @typeInfo(T);
    h.update(std.fmt.comptimePrint("{s}/{d}", .{ if (info == .int or info == .float) @typeName(T) else @tagName(info), @sizeOf(T) }));
    switch (info) {
        .bool, .int, .float => {},
        .@"struct" => |s| for (s.field_names, s.field_types) |name, F| {
            h.update(name);
            if (s.layout != .@"bitpack") h.update(std.fmt.comptimePrint("@{d}", .{@offsetOf(T, name)}));
            feed(h, F);
        },
        .array => |a| feed(h, a.child),
        .optional => |o| feed(h, o.child),
        .@"enum" => |e| for (e.field_names, e.field_values) |name, v| h.update(std.fmt.comptimePrint("{s}={d}", .{ name, v })),
        // Doesn't follow its pointers, which could loop
        .pointer => |p| if (p.size == .slice or @typeInfo(p.child) == .@"fn") @compileError("a " ++ @typeName(T) ++ " would point to memory on the writer's side"),
        else => @compileError("a " ++ @typeName(T) ++ " can't be sent"),
    }
}

const tests = struct {
    const testing = std.testing;

    /// A block of what `w` has, as the next would find it.
    fn blockOf(w: *const Writer) ![]align(alignment) u8 {
        const block = try testing.allocator.alignedAlloc(u8, .fromByteUnits(alignment), w.size());
        w.write(block);
        return block;
    }

    const Device = struct { kind: enum { first, second }, object: ?*anyopaque, flags: bitpack struct(u8) { on: bool, _: u7 = 0 } };

    test "lists of any type are found by name" {
        var w: Writer = .init(testing.allocator);
        defer w.deinit();
        const devices = [_]Device{ .{ .kind = .second, .object = null, .flags = .{ .on = true } }, .{ .kind = .first, .object = @ptrFromInt(0x1000), .flags = .{ .on = false } } };
        try w.put(u8, "name", "odd");
        try w.put(Device, "devices", &devices);
        try w.put(u64, "none", &.{});
        const block = try blockOf(&w);
        defer testing.allocator.free(block);

        const r = Reader.at(@intFromPtr(block.ptr)).?;
        try testing.expectEqualStrings("odd", r.get(u8, "name").?);
        const got = r.get(Device, "devices").?;
        try testing.expectEqual(2, got.len);
        try testing.expect(got[0].kind == .second and got[0].flags.on and got[1].object == @as(?*anyopaque, @ptrFromInt(0x1000)));
        try testing.expectEqual(0, r.get(u64, "none").?.len);
        try testing.expectEqual(null, r.one(u64, "none"));
        try testing.expectEqual('o', r.one(u8, "name").?);
        try testing.expectEqual(null, r.get(u8, "missing"));
    }

    test "one whose type has changed isn't read, and the rest are" {
        var w: Writer = .init(testing.allocator);
        defer w.deinit();
        // The same size, as a build before would have had
        const Was = struct {
            const Size = struct { width: u32, height: u32 };
        };
        const Is = struct {
            const Size = struct { height: u32, width: u32 };
        };
        try w.put(Was.Size, "size", &.{.{ .width = 1, .height = 2 }});
        try w.put(u32, "after", &.{3});
        const block = try blockOf(&w);
        defer testing.allocator.free(block);
        const r = Reader.at(@intFromPtr(block.ptr)).?;
        try testing.expectEqual(null, r.get(Is.Size, "size"));
        try testing.expectEqual(null, r.get(i32, "after"));
        try testing.expectEqual(1, r.one(Was.Size, "size").?.width);
        try testing.expectEqual(3, r.one(u32, "after").?);
    }

    test "what isn't a block isn't read" {
        const other: [4]u64 align(alignment) = @splat(0);
        try testing.expectEqual(null, Reader.at(@intFromPtr(&other)));
        try testing.expectEqual(null, Reader.at(0));
    }
};

test {
    _ = tests;
}
