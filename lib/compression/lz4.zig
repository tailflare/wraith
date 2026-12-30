//! LZ4 blocks, and the frames around them.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Error = error{Corrupt};

const magic: u32 = 0x184D2204;

/// The longest header up to its size.
const size_end = 14;

/// The most in one of our frames' blocks.
const block_max = 4 << 20;

/// How far back a copy can be from.
const window = 65535;

/// Where it's written, or nowhere to only count.
const Out = struct {
    bytes: []u8,
    done: usize = 0,
    is_counting: bool = false,

    fn left(o: *const Out) usize {
        return if (o.is_counting) std.math.maxInt(usize) - o.done else o.bytes.len - o.done;
    }

    fn plain(o: *Out, from: []const u8) void {
        const n = @min(from.len, o.left());
        if (!o.is_counting) @memcpy(o.bytes[o.done..][0..n], from[0..n]);
        o.done += n;
    }

    fn again(o: *Out, back: usize, count: usize) void {
        const n = @min(count, o.left());
        // It can overlap what it's writing
        if (!o.is_counting) for (o.bytes[o.done..][0..n], o.done - back..) |*to, i| {
            to.* = o.bytes[i];
        };
        o.done += n;
    }
};

/// Until `into` is full or the block ends. How much there was.
pub fn block(data: []const u8, into: []u8) Error!usize {
    var out: Out = .{ .bytes = into };
    try blockInto(data, &out);
    return out.done;
}

/// What a block decompresses to, from going through it.
pub fn blockSize(data: []const u8) Error!usize {
    var out: Out = .{ .bytes = &.{}, .is_counting = true };
    try blockInto(data, &out);
    return out.done;
}

fn blockInto(data: []const u8, out: *Out) Error!void {
    if (data.len == 0) return error.Corrupt;
    var from = data;
    while (from.len > 0) {
        if (out.left() == 0) return;
        const token = from[0];
        from = from[1..];
        const plain = try length(&from, token >> 4);
        if (plain > from.len) return error.Corrupt;
        out.plain(from[0..plain]);
        from = from[plain..];
        // The last has nothing to copy
        if (out.left() == 0 or from.len == 0) return;
        if (from.len < 2) return error.Corrupt;
        const back = std.mem.readInt(u16, from[0..2], .little);
        from = from[2..];
        if (back == 0 or back > out.done) return error.Corrupt;
        out.again(back, std.math.add(usize, try length(&from, token & 15), 4) catch return error.Corrupt);
        if (from.len == 0 and out.left() > 0) return error.Corrupt;
    }
}

/// 15 continues in the next bytes, until one that isn't 255.
fn length(from: *[]const u8, first: usize) Error!usize {
    var n = first;
    if (first < 15) return n;
    while (true) {
        if (from.len == 0) return error.Corrupt;
        const more = from.*[0];
        from.* = from.*[1..];
        n = std.math.add(usize, n, more) catch return error.Corrupt;
        if (more != 255) return n;
    }
}

/// Until `into` is full or the frame ends. How much there was.
pub fn frame(data: []const u8, into: []u8) FrameError!usize {
    var out: Out = .{ .bytes = into };
    try frameInto(data, &out);
    return out.done;
}

pub fn frameSize(data: []const u8) FrameError!usize {
    var out: Out = .{ .bytes = &.{}, .is_counting = true };
    try frameInto(data, &out);
    return out.done;
}

/// What it says it decompresses to.
pub fn sizeSaid(start: []const u8) ?u64 {
    if (start.len < size_end or std.mem.readInt(u32, start[0..4], .little) != magic or start[4] & 8 == 0) return null;
    return std.mem.readInt(u64, start[6..14], .little);
}

pub const FrameError = Error || error{
    /// It needs a dictionary.
    Unsupported,
};

fn frameInto(data: []const u8, out: *Out) FrameError!void {
    if (data.len < 7 or std.mem.readInt(u32, data[0..4], .little) != magic) return error.Corrupt;
    const flags = data[4];
    if (flags >> 6 != 1) return error.Corrupt;
    if (flags & 1 != 0) return error.Unsupported;
    var from = try after(data[7..], if (flags & 8 != 0) 8 else 0);
    while (out.left() > 0) {
        if (from.len < 4) return error.Corrupt;
        const word = std.mem.readInt(u32, from[0..4], .little);
        if (word == 0) return;
        const size: usize = word & 0x7fff_ffff;
        from = from[4..];
        if (size > from.len) return error.Corrupt;
        if (word >> 31 != 0) out.plain(from[0..size]) else try blockInto(from[0..size], out);
        from = try after(from[size..], if (flags & 16 != 0) 4 else 0);
    }
}

fn after(from: []const u8, n: usize) Error![]const u8 {
    return if (n > from.len) error.Corrupt else from[n..];
}

const table_bits = 14;

/// Where each four bytes were last, by their hash.
const Table = [1 << table_bits]u32;

/// The caller's.
pub fn compressBlock(a: Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const table = try a.create(Table);
    defer a.destroy(table);
    try addBlock(a, data, table, &out);
    return out.toOwnedSlice(a);
}

/// The caller's.
pub fn compressFrame(a: Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const table = try a.create(Table);
    defer a.destroy(table);
    var header: [15]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], magic, .little);
    // Blocks of up to 4 MB that stand alone, and its size
    header[4] = 0x68;
    header[5] = 0x70;
    std.mem.writeInt(u64, header[6..14], data.len, .little);
    header[14] = @truncate(std.hash.XxHash32.hash(0, header[4..14]) >> 8);
    try out.appendSlice(a, &header);
    var from = data;
    while (from.len > 0) {
        const one = from[0..@min(from.len, block_max)];
        from = from[one.len..];
        try addFrameBlock(a, one, table, &out);
    }
    try out.appendSlice(a, &.{ 0, 0, 0, 0 });
    return out.toOwnedSlice(a);
}

/// Reads a frame a block at a time. It can't be moved.
pub const FrameReader = struct {
    a: Allocator,
    from: *std.Io.Reader,

    /// Over `out`, with what blocks copy from before what's read.
    reader: std.Io.Reader,

    /// Room for a block as it's stored, and it decompressed after the window.
    small: []u8,

    flags: u8,
    is_over: bool = false,
    failure: ?FrameError = null,

    pub fn init(f: *FrameReader, a: Allocator, from: *std.Io.Reader) (FrameError || error{ OutOfMemory, ReadFailed })!void {
        const start = from.takeArray(7) catch |err| return if (err == error.ReadFailed) error.ReadFailed else error.Corrupt;
        const flags = start[4];
        if (std.mem.readInt(u32, start[0..4], .little) != magic or flags >> 6 != 1) return error.Corrupt;
        if (flags & 1 != 0) return error.Unsupported;
        const most: usize = switch ((start[5] >> 4) & 7) {
            4 => 64 << 10,
            5 => 256 << 10,
            6 => 1 << 20,
            7 => 4 << 20,
            else => return error.Corrupt,
        };
        if (flags & 8 != 0) from.discardAll(8) catch |err| return if (err == error.ReadFailed) error.ReadFailed else error.Corrupt;
        const small = try a.alloc(u8, most);
        errdefer a.free(small);
        // One more, to tell a block that's too big
        const out = try a.alloc(u8, window + most + 1);
        f.* = .{ .a = a, .from = from, .small = small, .flags = flags, .reader = .{ .vtable = &.{ .stream = stream, .rebase = rebase }, .buffer = out, .seek = 0, .end = 0 } };
    }

    pub fn deinit(f: *FrameReader) void {
        f.a.free(f.small);
        f.a.free(f.reader.buffer);
    }

    /// Fills its buffer and never the writer, which it says by 0.
    fn stream(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const f: *FrameReader = @alignCast(@fieldParentPtr("reader", r));
        if (f.is_over) return error.EndOfStream;
        f.nextBlock() catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.EndOfStream => {
                f.failure = error.Corrupt;
                return error.ReadFailed;
            },
            else => |e| {
                f.failure = e;
                return error.ReadFailed;
            },
        };
        return if (f.is_over) error.EndOfStream else 0;
    }

    /// Only what's been read, past the window, can go.
    fn rebase(r: *std.Io.Reader, _: usize) std.Io.Reader.RebaseError!void {
        const gone = @min(r.seek, r.end -| window);
        std.mem.copyForwards(u8, r.buffer, r.buffer[gone..r.end]);
        r.seek -= gone;
        r.end -= gone;
    }

    fn nextBlock(f: *FrameReader) (FrameError || std.Io.Reader.Error)!void {
        const word = try f.from.takeInt(u32, .little);
        if (word == 0) {
            f.is_over = true;
            return;
        }
        const size: usize = word & 0x7fff_ffff;
        if (size > f.small.len) return error.Corrupt;
        const data = f.small[0..size];
        try f.from.readSliceAll(data);
        if (f.flags & 16 != 0) try f.from.discardAll(4);
        const r = &f.reader;
        try rebase(r, 0);
        const start = r.end;
        var out: Out = .{ .bytes = r.buffer[0..@min(r.buffer.len, start + f.small.len + 1)], .done = start };
        if (word >> 31 != 0) out.plain(data) else try blockInto(data, &out);
        if (out.done - start > f.small.len) return error.Corrupt;
        r.end = out.done;
    }
};

/// Writes a frame a block at a time, without its size.
pub const FrameWriter = struct {
    a: Allocator,
    to: *std.Io.Writer,
    table: *Table,
    data: std.ArrayList(u8),
    small: std.ArrayList(u8) = .empty,

    const most = 256 << 10;

    pub fn init(a: Allocator, to: *std.Io.Writer) error{ OutOfMemory, WriteFailed }!FrameWriter {
        var header: [7]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], magic, .little);
        header[4] = 0x60;
        header[5] = 0x50;
        header[6] = @truncate(std.hash.XxHash32.hash(0, header[4..6]) >> 8);
        try to.writeAll(&header);
        const table = try a.create(Table);
        errdefer a.destroy(table);
        return .{ .a = a, .to = to, .table = table, .data = try .initCapacity(a, most) };
    }

    pub fn deinit(f: *FrameWriter) void {
        f.a.destroy(f.table);
        f.data.deinit(f.a);
        f.small.deinit(f.a);
    }

    pub fn write(f: *FrameWriter, data: []const u8) error{ OutOfMemory, WriteFailed }!void {
        var from = data;
        while (from.len > 0) {
            const n = @min(from.len, most - f.data.items.len);
            f.data.appendSliceAssumeCapacity(from[0..n]);
            from = from[n..];
            if (f.data.items.len == most) try f.send();
        }
    }

    pub fn finish(f: *FrameWriter) error{ OutOfMemory, WriteFailed }!void {
        if (f.data.items.len > 0) try f.send();
        try f.to.writeInt(u32, 0, .little);
    }

    fn send(f: *FrameWriter) error{ OutOfMemory, WriteFailed }!void {
        f.small.clearRetainingCapacity();
        try addFrameBlock(f.a, f.data.items, f.table, &f.small);
        try f.to.writeAll(f.small.items);
        f.data.clearRetainingCapacity();
    }
};

/// A block with its size before it, as it is if that's smaller.
fn addFrameBlock(a: Allocator, data: []const u8, table: *Table, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    const at = out.items.len;
    try out.appendSlice(a, &.{ 0, 0, 0, 0 });
    try addBlock(a, data, table, out);
    var word: u32 = @intCast(out.items.len - at - 4);
    if (word >= data.len) {
        out.shrinkRetainingCapacity(at + 4);
        try out.appendSlice(a, data);
        word = @as(u32, @intCast(data.len)) | (1 << 31);
    }
    std.mem.writeInt(u32, out.items[at..][0..4], word, .little);
}

/// The format has the last copy start 12 bytes from the end, and end 5 from it.
fn addBlock(a: Allocator, data: []const u8, table: *Table, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    @memset(table, 0);
    var plain: usize = 0;
    var at: usize = 0;
    while (at + 12 < data.len) {
        const four = std.mem.readInt(u32, data[at..][0..4], .little);
        const slot = &table[(four *% 2654435761) >> (32 - table_bits)];
        // One past, so 0 is nowhere
        const last = slot.*;
        slot.* = @truncate(at + 1);
        if (last == 0 or last > at or at + 1 - last > window or !std.mem.eql(u8, data[last - 1 ..][0..4], data[at..][0..4])) {
            at += 1;
            continue;
        }
        const most = data.len - 5 - at;
        var n: usize = 4;
        while (n < most and data[last - 1 + n] == data[at + n]) n += 1;
        try addSequence(a, out, data[plain..at], .{ .back = @intCast(at + 1 - last), .count = n });
        at += n;
        plain = at;
    }
    try addSequence(a, out, data[plain..], null);
}

fn addSequence(a: Allocator, out: *std.ArrayList(u8), plain: []const u8, copy: ?struct { back: u16, count: usize }) error{OutOfMemory}!void {
    const more = if (copy) |c| c.count - 4 else 0;
    try out.append(a, (@as(u8, @min(plain.len, 15)) << 4) | @as(u8, @min(more, 15)));
    try addLength(a, out, plain.len);
    try out.appendSlice(a, plain);
    const c = copy orelse return;
    var back: [2]u8 = undefined;
    std.mem.writeInt(u16, &back, c.back, .little);
    try out.appendSlice(a, &back);
    try addLength(a, out, more);
}

fn addLength(a: Allocator, out: *std.ArrayList(u8), n: usize) error{OutOfMemory}!void {
    if (n < 15) return;
    var left = n - 15;
    while (left >= 255) : (left -= 255) try out.append(a, 255);
    try out.append(a, @intCast(left));
}

const tests = struct {
    const testing = std.testing;

    test "a frame from elsewhere, as far as it's wanted" {
        // abc, then 20 more of it, then xy, then a plain block, with checksums and a size
        const data = "\x04\x22\x4D\x18\x7C\x40" ++ "\x1C\x00\x00\x00\x00\x00\x00\x00" ++ "?" ++
            "\x0A\x00\x00\x00" ++ "\x3Fabc\x03\x00\x01\x20xy" ++ "----" ++
            "\x03\x00\x00\x80" ++ "123" ++ "----" ++ "\x00\x00\x00\x00";
        const whole = "abcabcabcabcabcabcabcabxy123";
        try testing.expectEqual(whole.len, sizeSaid(data).?);
        try testing.expectEqual(whole.len, try frameSize(data));
        var out: [64]u8 = undefined;
        for (0..whole.len + 1) |n| {
            try testing.expectEqual(n, try frame(data, out[0..n]));
            try testing.expectEqualStrings(whole[0..n], out[0..n]);
        }
        try testing.expectEqual(whole.len, try frame(data, &out));
        try testing.expectError(error.Corrupt, frame(data[0..30], &out));
        try testing.expectError(error.Corrupt, frame("not a frame", &out));
        try testing.expectError(error.Unsupported, frame("\x04\x22\x4D\x18\x61\x40?????", &out));
    }

    test "blocks that are cut short or wrong" {
        var out: [8]u8 = undefined;
        for ([_][]const u8{ &.{ 0x10, 'a', 2, 0 }, &.{0xF0}, &.{ 0x10, 'a', 1 }, &.{ 0x10, 'a', 1, 0 }, "" }) |data| try testing.expectError(error.Corrupt, block(data, &out));
    }
};

test {
    _ = tests;
}
