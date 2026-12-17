//! Zips, stored or deflated.

const std = @import("std");
const File = @import("root.zig").File;

pub const Error = error{ OutOfMemory, BadZip };

pub const Method = enum(u16) {
    /// Uncompressed, so it's quick to write often.
    stored = 0,

    deflated = 8,
};

pub fn write(gpa: std.mem.Allocator, files: []const File, method: Method) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    writeTo(gpa, &out.writer, files, method) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// What a file's two headers say.
const Entry = struct {
    file: File,
    method: Method,
    crc: u32,

    /// In the zip.
    len: u32,
    offset: u32,
};

fn writeTo(gpa: std.mem.Allocator, w: *std.Io.Writer, files: []const File, method: Method) !void {
    const entries = try gpa.alloc(Entry, files.len);
    defer gpa.free(entries);
    var at: u32 = 0;
    for (files, entries) |f, *e| {
        const deflated = if (method == .deflated) try deflate(gpa, f.data) else null;
        defer if (deflated) |d| gpa.free(d);
        const data = deflated orelse f.data;
        e.* = .{ .file = f, .method = method, .crc = std.hash.Crc32.hash(f.data), .len = @intCast(data.len), .offset = at };
        try header(w, e, .local);
        try w.writeAll(data);
        at += 30 + @as(u32, @intCast(f.path.len + data.len));
    }
    const central = at;
    for (entries) |*e| {
        try header(w, e, .central);
        at += 46 + @as(u32, @intCast(e.file.path.len));
    }
    try w.writeInt(u32, end_sig, .little);
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u16, @intCast(files.len), .little);
    try w.writeInt(u16, @intCast(files.len), .little);
    try w.writeInt(u32, at - central, .little);
    try w.writeInt(u32, central, .little);
    try w.writeInt(u16, 0, .little);
}

const local_sig = 0x04034b50;
const central_sig = 0x02014b50;
const end_sig = 0x06054b50;

/// UTF-8 names.
const utf8_flag = 0x800;

fn header(w: *std.Io.Writer, e: *const Entry, kind: enum { local, central }) !void {
    try w.writeInt(u32, if (kind == .local) local_sig else central_sig, .little);
    if (kind == .central) try w.writeInt(u16, 20, .little);
    try w.writeInt(u16, 20, .little);
    try w.writeInt(u16, utf8_flag, .little);
    try w.writeInt(u16, @backingInt(e.method), .little);
    // No time
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u16, 0x21, .little);
    try w.writeInt(u32, e.crc, .little);
    try w.writeInt(u32, e.len, .little);
    try w.writeInt(u32, @intCast(e.file.data.len), .little);
    try w.writeInt(u16, @intCast(e.file.path.len), .little);
    try w.writeInt(u16, 0, .little);
    if (kind == .central) {
        // Comment, disk, attributes
        try w.writeInt(u16, 0, .little);
        try w.writeInt(u16, 0, .little);
        try w.writeInt(u16, 0, .little);
        try w.writeInt(u32, 0, .little);
        try w.writeInt(u32, e.offset, .little);
    }
    try w.writeAll(e.file.path);
}

fn deflate(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    const flate = std.compress.flate;
    // Its own state's too big for a stack
    const Deflating = struct { compress: flate.Compress, window: [flate.max_window_len]u8 };
    const d = try gpa.create(Deflating);
    defer gpa.destroy(d);
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, data.len / 2 + 64);
    defer out.deinit();
    d.compress = try .init(&out.writer, &d.window, .raw, .default);
    try d.compress.writer.writeAll(data);
    try d.compress.finish();
    return out.toOwnedSlice();
}

/// Every file in `bytes`, without folders. Names and data are allocated with `a`, which can be an arena.
pub fn read(a: std.mem.Allocator, bytes: []const u8) Error![]File {
    const end = findEnd(bytes) orelse return error.BadZip;
    const count = le(u16, try part(bytes, end, 22), 10);
    var at: u64 = le(u32, try part(bytes, end, 22), 16);
    var out: std.ArrayList(File) = .empty;
    for (0..count) |_| {
        const h = try part(bytes, at, 46);
        if (le(u32, h, 0) != central_sig) return error.BadZip;
        const name_len = le(u16, h, 28);
        const name = try part(bytes, at + 46, name_len);
        at += 46 + @as(u64, name_len) + le(u16, h, 30) + le(u16, h, 32);
        if (name.len == 0 or name[name.len - 1] == '/') continue;
        const len = le(u32, h, 24);

        // The data is after the local header, whose extra field can differ from the central one
        const from: u64 = le(u32, h, 42);
        const l = try part(bytes, from, 30);
        if (le(u32, l, 0) != local_sig) return error.BadZip;
        const raw = try part(bytes, from + 30 + le(u16, l, 26) + le(u16, l, 28), le(u32, h, 20));
        // No more than deflate can make of it, so a bad zip can't ask for gigabytes
        if (len > 1100 * @as(u64, raw.len) + 64) return error.BadZip;
        const data = try a.alloc(u8, len);
        switch (le(u16, h, 10)) {
            0 => {
                if (raw.len != len) return error.BadZip;
                @memcpy(data, raw);
            },
            8 => inflate(a, raw, data) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadZip,
            else => return error.BadZip,
        }
        if (std.hash.Crc32.hash(data) != le(u32, h, 16)) return error.BadZip;
        try out.append(a, .{ .path = try a.dupe(u8, name), .data = data });
    }
    return out.toOwnedSlice(a);
}

fn part(bytes: []const u8, at: u64, len: u64) error{BadZip}![]const u8 {
    if (at + len > bytes.len) return error.BadZip;
    return bytes[@intCast(at)..][0..@intCast(len)];
}

fn inflate(a: std.mem.Allocator, raw: []const u8, out: []u8) !void {
    var input: std.Io.Reader = .fixed(raw);
    // It reads through its window, too big for a task's stack
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var d: std.compress.flate.Decompress = .init(&input, .raw, window);
    try d.reader.readSliceAll(out);
}

/// The end record, looked for back past a comment.
fn findEnd(bytes: []const u8) ?usize {
    if (bytes.len < 22) return null;
    var at = bytes.len - 22;
    const lowest = at -| 0xFFFF;
    while (true) : (at -= 1) {
        if (le(u32, bytes, at) == end_sig) return at;
        if (at == lowest) return null;
    }
}

fn le(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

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
