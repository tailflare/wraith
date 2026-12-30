//! Zips. A file in one is stored, deflated or, only to read, zstd. Zip64 where it's needed.

const std = @import("std");
const compression = @import("root.zig");
const Source = @import("Source.zig");
const Unpacker = @import("Unpacker.zig");

const Allocator = std.mem.Allocator;

pub const File = struct {
    /// Relative, with `/`.
    path: []const u8,

    data: []const u8,
};

pub const Error = error{ OutOfMemory, BadZip };

pub const Method = enum(u16) {
    /// Uncompressed, so it's quick to write often.
    stored = 0,

    deflated = 8,
};

const local_sig = 0x04034b50;
const central_sig = 0x02014b50;
const end_sig = 0x06054b50;
const end64_sig = 0x06064b50;
const locator64_sig = 0x07064b50;
const descriptor_sig = 0x08074b50;

/// UTF-8 names.
const utf8_flag = 0x800;

/// Its sizes come after its data.
const descriptor_flag = 8;

/// Its 32-bit field has all bits set, and the real one's in here.
const extra64 = 1;

// Reading

/// A file in a zip.
pub const Entry = struct {
    path: []const u8,

    /// Decompressed.
    size: u64,

    /// In the zip.
    compressed: u64,

    crc: u32,

    /// As the zip has it.
    method: u16,
    flags: u16,

    /// Its local header's.
    offset: u64,

    pub fn isEncrypted(e: *const Entry) bool {
        return e.flags & 1 != 0;
    }
};

pub const ListError = Error || Source.Error;

/// The files in a zip, without folders. Allocated with `a`, which should be an arena.
pub fn list(a: Allocator, source: Source) ListError![]Entry {
    const size = source.size orelse return error.BadZip;
    const end = try findEnd(a, source, size);
    // As many as could fit
    if (end.len > size or end.at > size - end.len or end.count > end.len / 46) return error.BadZip;
    const all = try a.alloc(u8, std.math.cast(usize, end.len) orelse return error.OutOfMemory);
    if (!try source.fill(end.at, all)) return error.BadZip;
    var out: std.ArrayList(Entry) = .empty;
    var at: usize = 0;
    for (0..@intCast(end.count)) |_| {
        const h = try part(all, at, 46);
        if (le(u32, h, 0) != central_sig) return error.BadZip;
        const name_len = le(u16, h, 28);
        const extra_len = le(u16, h, 30);
        const name = try part(all, at + 46, name_len);
        var e: Entry = .{
            .path = name,
            .size = le(u32, h, 24),
            .compressed = le(u32, h, 20),
            .crc = le(u32, h, 16),
            .method = le(u16, h, 10),
            .flags = le(u16, h, 8),
            .offset = le(u32, h, 42),
        };
        try widen(&e, try part(all, at + 46 + name_len, extra_len));
        at += 46 + @as(usize, name_len) + extra_len + le(u16, h, 32);
        // As some tools write them
        std.mem.replaceScalar(u8, @constCast(name), '\\', '/');
        if (name.len == 0 or name[name.len - 1] == '/') continue;
        try out.append(a, e);
    }
    return out.items;
}

/// Reads its 64-bit fields, there for each whose 32-bit one is full.
fn widen(e: *Entry, extra: []const u8) error{BadZip}!void {
    var at: usize = 0;
    while (at + 4 <= extra.len) {
        const id = le(u16, extra, at);
        const data = try part(extra, at + 4, le(u16, extra, at + 2));
        at += 4 + data.len;
        if (id != extra64) continue;
        var i: usize = 0;
        for ([_]*u64{ &e.size, &e.compressed, &e.offset }) |x| if (x.* == 0xFFFF_FFFF) {
            x.* = le(u64, try part(data, i, 8), 0);
            i += 8;
        };
        return;
    }
}

const End = struct { at: u64, len: u64, count: u64 };

/// The end record, looked for back past a comment.
fn findEnd(a: Allocator, source: Source, size: u64) ListError!End {
    const last = try a.alloc(u8, @intCast(@min(size, 20 + 22 + 0xFFFF)));
    defer a.free(last);
    const from = size - last.len;
    if (!try source.fill(from, last)) return error.BadZip;
    if (last.len < 22) return error.BadZip;
    var at = last.len - 22;
    while (le(u32, last, at) != end_sig) {
        if (at == 0) return error.BadZip;
        at -= 1;
    }
    const e = last[at..];
    const end: End = .{ .at = le(u32, e, 16), .len = le(u32, e, 12), .count = le(u16, e, 10) };
    if (at < 20 or le(u32, last, at - 20) != locator64_sig) return end;
    var wide: [56]u8 = undefined;
    if (!try source.fill(le(u64, last, at - 20 + 8), &wide) or le(u32, &wide, 0) != end64_sig) return error.BadZip;
    return .{ .at = le(u64, &wide, 48), .len = le(u64, &wide, 40), .count = le(u64, &wide, 32) };
}

pub const Kind = union(enum) {
    /// As it is, so any part can be read.
    stored,

    compressed: compression.Format,

    /// Encrypted, or in a format we don't read.
    unsupported,
};

pub fn kindOf(e: *const Entry) Kind {
    if (e.isEncrypted()) return .unsupported;
    return switch (e.method) {
        0 => .stored,
        8 => .{ .compressed = .deflate },
        93 => .{ .compressed = .zstd },
        else => .unsupported,
    };
}

/// Where its data starts, after its local header, whose extra field can differ from the list's.
pub fn dataAt(source: Source, e: *const Entry) (error{BadZip} || Source.Error)!u64 {
    var h: [30]u8 = undefined;
    const size = source.size orelse return error.BadZip;
    if (e.offset > size or !try source.fill(e.offset, &h) or le(u32, &h, 0) != local_sig) return error.BadZip;
    const at = e.offset + 30 + le(u16, &h, 26) + le(u16, &h, 28);
    if (at > size or e.compressed > size - at) return error.BadZip;
    return at;
}

pub const ReadError = compression.Error || Source.Error;

/// All of one into `into`, of its size.
pub fn readInto(a: Allocator, source: Source, e: *const Entry, into: []u8) ReadError!void {
    const at = dataAt(source, e) catch |err| return if (err == error.BadZip) error.Corrupt else error.ReadFailed;
    switch (kindOf(e)) {
        .unsupported => return error.Unsupported,
        .stored => {
            if (e.compressed != e.size or !try source.fill(at, into)) return error.Corrupt;
            if (std.hash.Crc32.hash(into) != e.crc) return error.Corrupt;
        },
        .compressed => |format| {
            var u: Unpacker = .{ .a = a, .source = source, .from = at, .end = at + e.compressed, .format = format, .expected = .{ .size = e.size, .crc = e.crc } };
            defer u.deinit();
            if (try u.read(0, into) != into.len) return error.Corrupt;
            // Its end is where it's checked
            var more: [1]u8 = undefined;
            if (try u.read(into.len, &more) != 0) return error.Corrupt;
        },
    }
}

/// No more than its format can make of it, so a bad zip can't ask for gigabytes.
pub fn sizeOf(e: *const Entry) error{Corrupt}!usize {
    const most: u64 = switch (kindOf(e)) {
        .compressed => |format| if (format == .zstd) 1 << 16 else 1100,
        else => 1,
    };
    if (e.size > (e.compressed *| most) +| 64) return error.Corrupt;
    return std.math.cast(usize, e.size) orelse error.Corrupt;
}

/// Every file in `bytes`, without folders. Allocated with `a`, which should be an arena.
pub fn read(a: Allocator, bytes: []const u8) Error![]File {
    const source: Source = .of(&bytes);
    const entries = list(a, source) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadZip;
    const out = try a.alloc(File, entries.len);
    for (entries, out) |*e, *f| {
        const data = try a.alloc(u8, sizeOf(e) catch return error.BadZip);
        readInto(a, source, e, data) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadZip;
        f.* = .{ .path = e.path, .data = data };
    }
    return out;
}

fn part(bytes: []const u8, at: usize, len: usize) error{BadZip}![]const u8 {
    if (at > bytes.len or len > bytes.len - at) return error.BadZip;
    return bytes[at..][0..len];
}

fn le(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

// Writing

/// Writes a zip in order, a file at a time.
pub const Writer = struct {
    a: Allocator,
    to: *std.Io.Writer,
    at: u64 = 0,
    entries: std.ArrayList(Entry) = .empty,

    pub const WriteError = compression.Encoder.WriteError;

    /// More than this could pass 4 GB once it's compressed.
    const most32 = 0xF000_0000;

    pub fn deinit(w: *Writer) void {
        for (w.entries.items) |e| w.a.free(e.path);
        w.entries.deinit(w.a);
    }

    /// Null `level` stores it. So does it being no smaller compressed.
    pub fn add(w: *Writer, path: []const u8, data: []const u8, level: ?compression.Level) WriteError!void {
        const small = if (level) |l| compression.compress(w.a, .deflate, data, l) catch return error.OutOfMemory else null;
        defer if (small) |x| w.a.free(x);
        const is_smaller = if (small) |x| x.len < data.len else false;
        const as = if (is_smaller) small.? else data;
        const e = try w.start(.{
            .path = path,
            .size = data.len,
            .compressed = as.len,
            .crc = std.hash.Crc32.hash(data),
            .method = @backingInt(@as(Method, if (is_smaller) .deflated else .stored)),
            .flags = utf8_flag,
            .offset = w.at,
        }, data.len >= most32);
        try w.to.writeAll(as);
        w.at += e.compressed;
    }

    /// Adds a file that's read in order, `size` big if that's known.
    pub fn addFrom(w: *Writer, path: []const u8, from: *std.Io.Reader, size: ?u64, level: ?compression.Level) (WriteError || error{ReadFailed})!void {
        const is_wide = (size orelse most32) >= most32;
        const e = try w.start(.{
            .path = path,
            .size = 0,
            .compressed = 0,
            .crc = 0,
            .method = @backingInt(@as(Method, if (level != null) .deflated else .stored)),
            .flags = utf8_flag | descriptor_flag,
            .offset = w.at,
        }, is_wide);
        var buffer: [4096]u8 = undefined;
        var counted: Counted = .{ .to = w.to, .writer = .{ .vtable = &.{ .drain = Counted.drain }, .buffer = &buffer } };
        var crc: std.hash.Crc32 = .init();
        var encoder: ?compression.Encoder = null;
        defer if (encoder) |*x| x.deinit();
        if (level) |l| {
            encoder = @as(compression.Encoder, undefined);
            encoder.?.init(w.a, .deflate, &counted.writer, l) catch |err| {
                encoder = null;
                return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
            };
        }
        while (true) {
            const some = from.peekGreedy(1) catch |err| if (err == error.EndOfStream) break else return error.ReadFailed;
            crc.update(some);
            e.size += some.len;
            if (encoder) |*x| try x.write(some) else try counted.writer.writeAll(some);
            from.toss(some.len);
        }
        if (encoder) |*x| try x.finish();
        try counted.writer.flush();
        e.crc = crc.final();
        e.compressed = counted.count;
        // It's bigger than it said
        if (!is_wide and @max(e.size, e.compressed) >= 0xFFFF_FFFF) return error.WriteFailed;
        try w.to.writeInt(u32, descriptor_sig, .little);
        try w.to.writeInt(u32, e.crc, .little);
        if (is_wide) {
            try w.to.writeInt(u64, e.compressed, .little);
            try w.to.writeInt(u64, e.size, .little);
        } else {
            try w.to.writeInt(u32, @intCast(e.compressed), .little);
            try w.to.writeInt(u32, @intCast(e.size), .little);
        }
        w.at += e.compressed + @as(u64, if (is_wide) 24 else 16);
    }

    /// Doesn't flush what it's written to.
    pub fn finish(w: *Writer) WriteError!void {
        const central = w.at;
        for (w.entries.items) |*e| {
            const sizes = @max(e.size, e.compressed) >= 0xFFFF_FFFF;
            const offset = e.offset >= 0xFFFF_FFFF;
            const extra: u16 = @as(u16, if (sizes) 16 else 0) + @as(u16, if (offset) 8 else 0);
            try w.to.writeInt(u32, central_sig, .little);
            try w.to.writeInt(u16, 45, .little);
            try w.header(e, extra > 0, if (sizes) null else .{ @intCast(e.compressed), @intCast(e.size) }, if (extra > 0) extra + 4 else 0);
            // Comment, disk, attributes
            try w.to.splatByteAll(0, 10);
            try w.to.writeInt(u32, if (offset) 0xFFFF_FFFF else @intCast(e.offset), .little);
            try w.to.writeAll(e.path);
            if (extra > 0) {
                try w.to.writeInt(u16, extra64, .little);
                try w.to.writeInt(u16, extra, .little);
                if (sizes) {
                    try w.to.writeInt(u64, e.size, .little);
                    try w.to.writeInt(u64, e.compressed, .little);
                }
                if (offset) try w.to.writeInt(u64, e.offset, .little);
                w.at += extra + 4;
            }
            w.at += 46 + e.path.len;
        }
        const len = w.at - central;
        const count = w.entries.items.len;
        if (count >= 0xFFFF or len >= 0xFFFF_FFFF or central >= 0xFFFF_FFFF) {
            try w.to.writeInt(u32, end64_sig, .little);
            try w.to.writeInt(u64, 44, .little);
            try w.to.writeInt(u16, 45, .little);
            try w.to.writeInt(u16, 45, .little);
            try w.to.splatByteAll(0, 8);
            for ([_]u64{ count, count, len, central }) |x| try w.to.writeInt(u64, x, .little);
            try w.to.writeInt(u32, locator64_sig, .little);
            try w.to.writeInt(u32, 0, .little);
            try w.to.writeInt(u64, w.at, .little);
            try w.to.writeInt(u32, 1, .little);
        }
        try w.to.writeInt(u32, end_sig, .little);
        try w.to.writeInt(u32, 0, .little);
        for (0..2) |_| try w.to.writeInt(u16, @intCast(@min(count, 0xFFFF)), .little);
        for ([_]u64{ len, central }) |x| try w.to.writeInt(u32, @intCast(@min(x, 0xFFFF_FFFF)), .little);
        try w.to.writeInt(u16, 0, .little);
    }

    /// Writes its local header, and lists it.
    fn start(w: *Writer, said: Entry, is_wide: bool) WriteError!*Entry {
        const path = try w.a.dupe(u8, said.path);
        const e = w.entries.addOne(w.a) catch |err| {
            w.a.free(path);
            return err;
        };
        e.* = said;
        e.path = path;
        try w.to.writeInt(u32, local_sig, .little);
        try w.header(e, is_wide, if (is_wide) null else .{ @intCast(e.compressed), @intCast(e.size) }, if (is_wide) 20 else 0);
        try w.to.writeAll(path);
        if (is_wide) {
            try w.to.writeInt(u16, extra64, .little);
            try w.to.writeInt(u16, 16, .little);
            try w.to.writeInt(u64, e.size, .little);
            try w.to.writeInt(u64, e.compressed, .little);
        }
        w.at += 30 + path.len + @as(u64, if (is_wide) 20 else 0);
        return e;
    }

    /// What both headers have. Null `sizes` for them to be in the extra field.
    fn header(w: *Writer, e: *const Entry, is_wide: bool, sizes: ?[2]u32, extra_len: u16) WriteError!void {
        try w.to.writeInt(u16, if (is_wide) 45 else 20, .little);
        try w.to.writeInt(u16, e.flags, .little);
        try w.to.writeInt(u16, e.method, .little);
        // No time
        try w.to.writeInt(u16, 0, .little);
        try w.to.writeInt(u16, 0x21, .little);
        try w.to.writeInt(u32, e.crc, .little);
        for (sizes orelse .{ 0xFFFF_FFFF, 0xFFFF_FFFF }) |x| try w.to.writeInt(u32, x, .little);
        try w.to.writeInt(u16, @intCast(e.path.len), .little);
        try w.to.writeInt(u16, extra_len, .little);
    }
};

/// Counts what goes through it.
const Counted = struct {
    to: *std.Io.Writer,
    count: u64 = 0,
    writer: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const c: *Counted = @alignCast(@fieldParentPtr("writer", w));
        try c.to.writeAll(w.buffered());
        c.count += w.end;
        w.end = 0;
        var n: usize = 0;
        for (data, 1..) |x, i| for (0..if (i == data.len) splat else 1) |_| {
            try c.to.writeAll(x);
            n += x.len;
        };
        c.count += n;
        return n;
    }
};

/// All of `files`, stored or deflated. The caller's.
pub fn write(gpa: Allocator, files: []const File, method: Method) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = .{ .a = gpa, .to = &out.writer };
    defer w.deinit();
    for (files) |f| w.add(f.path, f.data, if (method == .deflated) .normal else null) catch return error.OutOfMemory;
    w.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

const tests = struct {
    const testing = std.testing;

    test "what's written reads back" {
        const files = [_]File{ .{ .path = "addresses.json", .data = "{}" }, .{ .path = "tweaks/fov.rwt", .data = "fov = 90\n" }, .{ .path = "empty.txt", .data = "" } };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (std.enums.values(Method)) |method| {
            const bytes = try write(testing.allocator, &files, method);
            defer testing.allocator.free(bytes);
            const back = try read(arena.allocator(), bytes);
            try testing.expectEqual(files.len, back.len);
            for (files, back) |f, b| {
                try testing.expectEqualStrings(f.path, b.path);
                try testing.expectEqualStrings(f.data, b.data);
            }
        }
        const long: [1 << 20]u8 = @splat('a');
        const small = try write(arena.allocator(), &.{.{ .path = "long.txt", .data = &long }}, .deflated);
        try testing.expect(small.len < 10_000);
        try testing.expectEqualStrings(&long, (try read(arena.allocator(), small))[0].data);
    }

    test "deflated files read, as other tools write them" {
        // `hello hello hello`, deflated by zlib, in a zip with one file `a.txt`
        const text = "hello hello hello";
        const deflated = [_]u8{ 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x90, 0x00 };
        var zip: std.Io.Writer.Allocating = .init(testing.allocator);
        defer zip.deinit();
        const w = &zip.writer;
        const crc = std.hash.Crc32.hash(text);
        try w.writeInt(u32, local_sig, .little);
        try w.writeAll(&.{ 20, 0, 0, 0, 8, 0, 0, 0, 0x21, 0 });
        try w.writeInt(u32, crc, .little);
        try w.writeInt(u32, deflated.len, .little);
        try w.writeInt(u32, text.len, .little);
        try w.writeAll(&.{ 5, 0, 0, 0 });
        try w.writeAll("a.txt");
        try w.writeAll(&deflated);
        const central: u32 = @intCast(zip.written().len);
        try w.writeInt(u32, central_sig, .little);
        try w.writeAll(&.{ 20, 0, 20, 0, 0, 0, 8, 0, 0, 0, 0x21, 0 });
        try w.writeInt(u32, crc, .little);
        try w.writeInt(u32, deflated.len, .little);
        try w.writeInt(u32, text.len, .little);
        try w.writeAll(&.{ 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        try w.writeAll("a.txt");
        const central_len: u32 = @intCast(zip.written().len - central);
        try w.writeInt(u32, end_sig, .little);
        try w.writeAll(&.{ 0, 0, 0, 0, 1, 0, 1, 0 });
        try w.writeInt(u32, central_len, .little);
        try w.writeInt(u32, central, .little);
        try w.writeAll(&.{ 0, 0 });

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const back = try read(arena.allocator(), zip.written());
        try testing.expectEqual(1, back.len);
        try testing.expectEqualStrings(text, back[0].data);
    }

    test "what isn't a zip, or is broken, is refused" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.BadZip, read(testing.allocator, "nope, not a zip at all"));
        const bytes = try write(arena.allocator(), &.{.{ .path = "a.txt", .data = "hello" }}, .stored);
        // Whichever byte's wrong, it's read or refused
        for (bytes) |*b| {
            const was = b.*;
            defer b.* = was;
            for ([_]u8{ 0xFF, 0, was +% 1 }) |to| {
                b.* = to;
                _ = read(arena.allocator(), bytes) catch {};
            }
        }
    }

    test "files added from a reader, some with 64-bit sizes" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const many: [10000][16]u8 = @splat("the same words, ".*);
        const text: []const u8 = @ptrCast(&many);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .{ .a = testing.allocator, .to = &out.writer };
        defer w.deinit();
        for ([_]?compression.Level{ null, .normal }) |level| for ([_]?u64{ null, text.len }) |size| {
            var from: std.Io.Reader = .fixed(text);
            try w.addFrom("a.txt", &from, size, level);
        };
        try w.add("b.txt", "b", .smallest);
        try w.finish();
        const all = try read(a, out.written());
        try testing.expectEqual(5, all.len);
        for (all[0..4]) |f| try testing.expectEqualStrings(text, f.data);
        try testing.expectEqualStrings("b", all[4].data);
    }

    test "more files than 16 bits count" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const files = try arena.allocator().alloc(File, 70000);
        @memset(files, .{ .path = "a", .data = "b" });
        const all = try read(arena.allocator(), try write(arena.allocator(), files, .stored));
        try testing.expectEqual(files.len, all.len);
        try testing.expectEqualStrings("b", all[69999].data);
    }
};

test {
    _ = tests;
}
