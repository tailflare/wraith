//! Files by relative path, read and written together: a folder's, or a zip's.

const std = @import("std");

pub const zip = @import("zip.zig");

const Allocator = std.mem.Allocator;

pub const File = struct {
    /// Relative, with `/`.
    path: []const u8,
    data: []const u8,
};

/// Relative, with names Windows can have between each `/`, none starting with a dot.
pub fn isValid(path: []const u8) bool {
    if (path.len > 512) return false;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |n| {
        if (n.len == 0 or n[0] == '.' or n[n.len - 1] == '.' or n[n.len - 1] == ' ') return false;
        for (n) |c| if (c < 0x20 or std.mem.findScalar(u8, "\\:*?\"<>|", c) != null) return false;
    }
    return true;
}

/// The files in `folder` and its subfolders, allocated with `a`, preferably an arena. Skips names starting with a dot. Empty if the folder is missing.
pub fn read(a: Allocator, io: std.Io, folder: []const u8) ![]File {
    var out: std.ArrayList(File) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) out.items else err;
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit(io);
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        const path = try a.dupe(u8, e.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        if (!isValid(path)) continue;
        try out.append(a, .{ .path = path, .data = try dir.readFileAlloc(io, e.path, a, .unlimited) });
    }
    return out.items;
}

/// Makes `folder` contain only `files`, except names starting with a dot. Files already the same aren't written. `a` should be an arena.
pub fn write(a: Allocator, io: std.Io, folder: []const u8, files: []const File) !void {
    const there = try read(a, io, folder);
    for (files) |f| {
        if (!isValid(f.path)) return error.InvalidPath;
        const same = for (there) |t| {
            if (std.mem.eql(u8, f.path, t.path)) break std.mem.eql(u8, f.data, t.data);
        } else false;
        if (!same) try writeOne(a, io, try std.fs.path.join(a, &.{ folder, f.path }), f.data);
    }
    for (there) |t| {
        for (files) |f| {
            if (std.ascii.eqlIgnoreCase(f.path, t.path)) break;
        } else try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ folder, t.path }));
    }
}

/// Writes to a temporary file first, so the old one stays until the new one is complete.
pub fn writeOne(a: Allocator, io: std.Io, path: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const folder = std.fs.path.dirname(path) orelse ".";
    try cwd.createDirPath(io, folder);
    const part = try std.fmt.allocPrint(a, "{s}\\.{s}.part", .{ folder, std.fs.path.basename(path) });
    defer a.free(part);
    errdefer cwd.deleteFile(io, part) catch {};
    try cwd.writeFile(io, .{ .sub_path = part, .data = data });
    try cwd.rename(part, cwd, path, io);
}

const testing = std.testing;

test isValid {
    for ([_][]const u8{ "a", "a/b.json", "a b/c" }) |path| try testing.expect(isValid(path));
    for ([_][]const u8{ "", "/a", "a//b", "../a", "a/./b", ".hidden", "a\\b", "c:x", "a/", "a.", "a " }) |path| try testing.expect(!isValid(path));
}

test "a folder's files are as they're written, and no others" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "its" });
    try testing.expectEqual(0, (try read(a, io, folder)).len);
    try write(a, io, folder, &.{ .{ .path = "one.txt", .data = "1" }, .{ .path = "more/two.txt", .data = "2" } });
    try tmp.dir.writeFile(io, .{ .sub_path = "its/.hidden", .data = "h" });
    try write(a, io, folder, &.{.{ .path = "more/two.txt", .data = "22" }});
    const files = try read(a, io, folder);
    try testing.expectEqual(1, files.len);
    try testing.expectEqualStrings("more/two.txt", files[0].path);
    try testing.expectEqualStrings("22", files[0].data);
    try tmp.dir.access(io, "its/.hidden", .{});
    try testing.expectError(error.InvalidPath, write(a, io, folder, &.{.{ .path = "../out.txt", .data = "" }}));
}

test {
    _ = zip;
}
