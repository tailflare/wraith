//! Compresses and decompresses LZ4, deflate and what's around it, and zstd, which is only read. Zips too. Std alone.

const std = @import("std");
pub const lz4 = @import("lz4.zig");
pub const zip = @import("zip.zig");
pub const Source = @import("Source.zig");
pub const Unpacker = @import("Unpacker.zig");

const flate = std.compress.flate;
const zstd = std.compress.zstd;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;

pub const Format = enum { lz4, lz4_frame, deflate, zlib, gzip, zstd };

pub const Level = enum { fastest, normal, smallest };

pub const Error = error{
    /// Damaged or cut short, or in another format.
    Corrupt,

    /// It needs a dictionary, or can't be compressed.
    Unsupported,

    OutOfMemory,
};

/// Until `into` is full or the data ends. How much there was.
pub fn decompress(a: Allocator, format: Format, data: []const u8, into: []u8) Error!usize {
    switch (format) {
        .lz4 => return lz4.block(data, into),
        .lz4_frame => return lz4.frame(data, into),
        else => {},
    }
    var from: Reader = .fixed(data);
    var d: Decoder = undefined;
    try d.initFixed(a, format, &from);
    defer d.deinit();
    return d.reader().readSliceShort(into) catch d.failure();
}

/// The caller's.
pub fn decompressAll(a: Allocator, format: Format, data: []const u8) Error![]u8 {
    const size = switch (format) {
        .lz4 => try lz4.blockSize(data),
        .lz4_frame => try lz4.frameSize(data),
        else => {
            var from: Reader = .fixed(data);
            var d: Decoder = undefined;
            try d.initFixed(a, format, &from);
            defer d.deinit();
            return d.reader().allocRemaining(a, .unlimited) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.StreamTooLong => unreachable,
                error.ReadFailed => d.failure(),
            };
        },
    };
    const all = try a.alloc(u8, size);
    errdefer a.free(all);
    if (try decompress(a, format, data, all) != size) return error.Corrupt;
    return all;
}

/// What it says it decompresses to. The first 18 bytes are enough.
pub fn sizeOf(format: Format, data: []const u8) ?u64 {
    return switch (format) {
        .lz4_frame => lz4.sizeSaid(data),
        .zstd => if (ZstdHeader.read(data)) |h| h.size else null,
        else => null,
    };
}

/// The caller's.
pub fn compress(a: Allocator, format: Format, data: []const u8, level: Level) Error![]u8 {
    switch (format) {
        .lz4 => return lz4.compressBlock(a, data),
        // With its size, which a stream can't have
        .lz4_frame => return lz4.compressFrame(a, data),
        else => {},
    }
    var out: std.Io.Writer.Allocating = try .initCapacity(a, data.len / 2 + 64);
    defer out.deinit();
    var e: Encoder = undefined;
    e.init(a, format, &out.writer, level) catch |err| return if (err == error.Unsupported) error.Unsupported else error.OutOfMemory;
    defer e.deinit();
    e.write(data) catch return error.OutOfMemory;
    e.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decompresses from a reader, whose buffer has to fit a whole block for zstd. It can't be moved.
pub const Decoder = struct {
    a: Allocator,
    buffer: []u8,
    kind: *Kind,

    const Kind = union(enum) {
        flate: flate.Decompress,
        zstd: zstd.Decompress,
        lz4_frame: lz4.FrameReader,

        /// A block can only be decompressed whole.
        whole: Reader,
    };

    pub fn init(d: *Decoder, a: Allocator, format: Format, from: *Reader) (Error || error{ReadFailed})!void {
        d.a = a;
        if (format == .lz4) return d.initWhole(from);
        d.kind = try a.create(Kind);
        errdefer a.destroy(d.kind);
        if (format == .lz4_frame) {
            d.buffer = &.{};
            d.kind.* = .{ .lz4_frame = undefined };
            return d.kind.lz4_frame.init(a, from);
        }
        // As big as its window
        const window: u32 = if (format == .zstd) (ZstdHeader.read(try startOf(from)) orelse return error.Corrupt).window else 0;
        d.buffer = try a.alloc(u8, if (format == .zstd) @as(usize, window) + zstd.block_size_max else flate.max_window_len);
        d.kind.* = switch (format) {
            .deflate => .{ .flate = .init(from, .raw, d.buffer) },
            .zlib => .{ .flate = .init(from, .zlib, d.buffer) },
            .gzip => .{ .flate = .init(from, .gzip, d.buffer) },
            .zstd => .{ .zstd = .init(from, d.buffer, .{ .window_len = window }) },
            .lz4, .lz4_frame => unreachable,
        };
    }

    /// From memory, which can't fail.
    fn initFixed(d: *Decoder, a: Allocator, format: Format, from: *Reader) Error!void {
        d.init(a, format, from) catch |err| return switch (err) {
            error.ReadFailed => unreachable,
            else => |e| e,
        };
    }

    fn initWhole(d: *Decoder, from: *Reader) !void {
        const data = from.allocRemaining(d.a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ReadFailed;
        defer d.a.free(data);
        d.buffer = try d.a.alloc(u8, try lz4.blockSize(data));
        errdefer d.a.free(d.buffer);
        _ = try lz4.block(data, d.buffer);
        d.kind = try d.a.create(Kind);
        d.kind.* = .{ .whole = .fixed(d.buffer) };
    }

    pub fn deinit(d: *Decoder) void {
        if (d.kind.* == .lz4_frame) d.kind.lz4_frame.deinit();
        d.a.destroy(d.kind);
        d.a.free(d.buffer);
    }

    pub fn reader(d: *Decoder) *Reader {
        return switch (d.kind.*) {
            .whole => |*r| r,
            inline else => |*x| &x.reader,
        };
    }

    /// Why `reader` failed, unless what it reads from did.
    pub fn failure(d: *const Decoder) Error {
        return switch (d.kind.*) {
            .flate, .whole => error.Corrupt,
            .lz4_frame => |x| x.failure orelse error.Corrupt,
            .zstd => |x| if (x.err) |err| (if (err == error.DictionaryIdFlagUnsupported) error.Unsupported else error.Corrupt) else error.Corrupt,
        };
    }

    /// Up to the most `sizeOf` needs.
    fn startOf(from: *Reader) error{ReadFailed}![]const u8 {
        from.fill(18) catch |err| if (err == error.ReadFailed) return error.ReadFailed;
        return from.buffered();
    }
};

/// Compresses into a writer, whose buffer must have over 8 bytes. It can't be moved.
pub const Encoder = struct {
    a: Allocator,
    kind: Kind,

    const Kind = union(enum) {
        flate: *Flate,
        lz4_frame: lz4.FrameWriter,

        /// A block is one piece, so it's compressed at the end.
        whole: struct { to: *std.Io.Writer, data: std.ArrayList(u8) = .empty },
    };

    const Flate = struct { compress: flate.Compress, window: [flate.max_window_len]u8 };

    pub const WriteError = error{ OutOfMemory, WriteFailed };

    pub fn init(e: *Encoder, a: Allocator, format: Format, to: *std.Io.Writer, level: Level) (WriteError || error{Unsupported})!void {
        e.a = a;
        const container: flate.Container = switch (format) {
            .lz4 => {
                e.kind = .{ .whole = .{ .to = to } };
                return;
            },
            .lz4_frame => {
                e.kind = .{ .lz4_frame = try .init(a, to) };
                return;
            },
            .zstd => return error.Unsupported,
            .deflate => .raw,
            .zlib => .zlib,
            .gzip => .gzip,
        };
        const f = try a.create(Flate);
        errdefer a.destroy(f);
        f.compress = try .init(to, &f.window, container, switch (level) {
            .fastest => .fastest,
            .normal => .default,
            .smallest => .best,
        });
        e.kind = .{ .flate = f };
    }

    pub fn deinit(e: *Encoder) void {
        switch (e.kind) {
            .flate => |f| e.a.destroy(f),
            .lz4_frame => |*f| f.deinit(),
            .whole => |*w| w.data.deinit(e.a),
        }
    }

    pub fn write(e: *Encoder, data: []const u8) WriteError!void {
        switch (e.kind) {
            .flate => |f| try f.compress.writer.writeAll(data),
            .lz4_frame => |*f| try f.write(data),
            .whole => |*w| try w.data.appendSlice(e.a, data),
        }
    }

    /// Doesn't flush what it's written to.
    pub fn finish(e: *Encoder) WriteError!void {
        switch (e.kind) {
            .flate => |f| try f.compress.finish(),
            .lz4_frame => |*f| try f.finish(),
            .whole => |*w| {
                const small = try lz4.compressBlock(e.a, w.data.items);
                defer e.a.free(small);
                try w.to.writeAll(small);
            },
        }
    }
};

/// The start of a zstd frame.
const ZstdHeader = struct {
    window: u32,
    size: ?u64,

    /// Null if it isn't one, or its window is over 2 GB.
    fn read(data: []const u8) ?ZstdHeader {
        if (data.len < 6 or std.mem.readInt(u32, data[0..4], .little) != 0xFD2FB528) return null;
        const flags = data[4];
        const is_whole = flags & 0x20 != 0;
        var at: usize = 5;
        var window: u64 = 0;
        if (!is_whole) {
            const base = @as(u64, 1) << @intCast(10 + (data[at] >> 3));
            window = base + base / 8 * (data[at] & 7);
            at += 1;
        }
        at += ([_]usize{ 0, 1, 2, 4 })[flags & 3];
        const n: usize = switch (flags >> 6) {
            0 => @intFromBool(is_whole),
            1 => 2,
            2 => 4,
            else => 8,
        };
        if (at + n > data.len) return null;
        var size: ?u64 = null;
        if (n > 0) {
            var bytes: [8]u8 = @splat(0);
            @memcpy(bytes[0..n], data[at..][0..n]);
            size = std.mem.readInt(u64, &bytes, .little) + @as(u64, if (n == 2) 256 else 0);
        }
        // All of it's the window
        if (is_whole) window = size.?;
        return .{ .window = std.math.cast(u31, @max(window, 1024)) orelse return null, .size = size };
    }
};

const tests = struct {
    const testing = std.testing;

    test "what's compressed comes back" {
        const a = testing.allocator;
        const mixed = try a.alloc(u8, 5 << 20);
        defer a.free(mixed);
        var random: std.Random.DefaultPrng = .init(1);
        // Runs, text and noise, over more than one block of a frame
        for (mixed, 0..) |*c, i| c.* = switch ((i >> 12) & 3) {
            0 => 0,
            1 => "the same words "[i % 15],
            2 => random.random().int(u8),
            else => @truncate(i >> 5),
        };
        for ([_]Format{ .lz4, .lz4_frame, .deflate, .zlib, .gzip }) |format| for ([_]usize{ 0, 1, 12, 13, 14, 300, 70000, mixed.len }) |n| {
            const data = mixed[0..n];
            const small = try compress(a, format, data, .fastest);
            defer a.free(small);
            if (n >= 70000) try testing.expect(small.len < n);
            const all = try decompressAll(a, format, small);
            defer a.free(all);
            try testing.expectEqualSlices(u8, data, all);
            const some = try a.alloc(u8, n / 2);
            defer a.free(some);
            try testing.expectEqual(some.len, try decompress(a, format, small, some));
            try testing.expectEqualSlices(u8, data[0..some.len], some);
            if (n > 14) try testing.expectError(error.Corrupt, decompressAll(a, format, small[0 .. small.len / 2]));
        };
    }

    test "a zstd frame, which can't be made" {
        const a = testing.allocator;
        // One plain block, and one that's a byte many times
        const data = "\x28\xB5\x2F\xFD\x20\x08" ++ "\x18\x00\x00abc" ++ "\x2B\x00\x00z";
        try testing.expectEqual(8, sizeOf(.zstd, data).?);
        const all = try decompressAll(a, .zstd, data);
        defer a.free(all);
        try testing.expectEqualStrings("abczzzzz", all);
        var some: [4]u8 = undefined;
        try testing.expectEqual(4, try decompress(a, .zstd, data, &some));
        try testing.expectEqualStrings("abcz", &some);
        try testing.expectError(error.Unsupported, compress(a, .zstd, "abc", .normal));
        try testing.expectError(error.Corrupt, decompressAll(a, .zstd, data[0..8]));
        try testing.expectError(error.Corrupt, decompressAll(a, .zstd, "not one"));
        // With a dictionary's id
        try testing.expectError(error.Unsupported, decompressAll(a, .zstd, "\x28\xB5\x2F\xFD\x21\x07\x08" ++ "\x19\x00\x00abc"));
    }

    test "data that isn't in its format" {
        for ([_]Format{ .lz4_frame, .zlib, .gzip, .zstd }) |format| {
            try testing.expectError(error.Corrupt, decompressAll(testing.allocator, format, "not in any format"));
            try testing.expectError(error.Corrupt, decompressAll(testing.allocator, format, ""));
        }
    }

    /// Given a few bytes at a time.
    const Slow = struct {
        bytes: []const u8,

        fn source(s: *Slow) Source {
            return .{ .ctx = s, .size = null, .read = read };
        }

        fn read(ctx: *anyopaque, offset: u64, into: []u8) Source.Error!usize {
            const s: *Slow = @ptrCast(@alignCast(ctx));
            if (offset > s.bytes.len) return error.ReadFailed;
            const from = s.bytes[@intCast(offset)..];
            const n = @min(from.len, into.len);
            @memcpy(into[0..n], from[0..n]);
            return n;
        }
    };

    test "a part at a time, forward and back" {
        const a = testing.allocator;
        const data = try a.alloc(u8, 3 << 20);
        defer a.free(data);
        for (data, 0..) |*c, i| c.* = @truncate((i >> 7) ^ i);
        for ([_]Format{ .lz4, .lz4_frame, .deflate, .zlib, .gzip }) |format| {
            var out: std.Io.Writer.Allocating = try .initCapacity(a, 64);
            defer out.deinit();
            var e: Encoder = undefined;
            try e.init(a, format, &out.writer, .fastest);
            defer e.deinit();
            var at: usize = 0;
            while (at < data.len) : (at += 77777) try e.write(data[at..@min(at + 77777, data.len)]);
            try e.finish();
            const all = try decompressAll(a, format, out.written());
            defer a.free(all);
            try testing.expectEqualSlices(u8, data, all);

            var slow: Slow = .{ .bytes = out.written() };
            var u: Unpacker = .{ .a = a, .source = slow.source(), .format = format };
            defer u.deinit();
            var some: [50000]u8 = undefined;
            for ([_]usize{ 0, 50000, 2 << 20, 100, data.len - 10, data.len, data.len + 5, 7 }) |from| {
                const n = try u.read(from, &some);
                const start = @min(from, data.len);
                try testing.expectEqualSlices(u8, data[start..@min(start + some.len, data.len)], some[0..n]);
            }
            slow.bytes = out.written()[0 .. out.written().len / 2];
            // It may have read it all already
            u.deinit();
            try testing.expectError(error.Corrupt, u.read(data.len - 10, &some));
        }
    }
};

test {
    _ = tests;
    _ = lz4;
    _ = zip;
}
