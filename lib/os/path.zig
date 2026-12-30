//! Windows paths: compared as Windows does, ignoring case and slash direction.

const std = @import("std");
const sys = @import("sys.zig");
const FileSystem = sys.Win32.Storage.FileSystem;
const F = sys.Win32.Foundation;

pub fn fold(c: u8) u8 {
    return if (c == '/') '\\' else std.ascii.toLower(c);
}

/// Strips the `\\?\` long path prefix. Some APIs add it, some don't.
pub fn withoutPrefix(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "\\\\?\\") and !std.ascii.startsWithIgnoreCase(path[4..], "UNC\\")) path[4..] else path;
}

pub fn same(a: []const u8, b: []const u8) bool {
    const x = withoutPrefix(a);
    const y = withoutPrefix(b);
    if (x.len != y.len) return false;
    for (x, y) |c, d| {
        if (fold(c) != fold(d)) return false;
    }
    return true;
}

/// Below `dir`, not `dir` itself.
pub fn within(dir: []const u8, path: []const u8) bool {
    const d = std.mem.trimEnd(u8, withoutPrefix(dir), "\\/");
    const p = withoutPrefix(path);
    if (p.len <= d.len) return false;
    for (d, p[0..d.len]) |a, b| {
        if (fold(a) != fold(b)) return false;
    }
    return p[d.len] == '\\' or p[d.len] == '/';
}

/// Each folder `path` is in, nearest first, at most `max`.
pub fn ancestors(path: []const u8, max: usize) Ancestors {
    return .{ .next_dir = std.fs.path.dirname(path), .left = max };
}

pub const Ancestors = struct {
    next_dir: ?[]const u8,
    left: usize,

    pub fn next(a: *Ancestors) ?[]const u8 {
        if (a.left == 0) return null;
        const dir = a.next_dir orelse return null;
        a.left -= 1;
        a.next_dir = std.fs.path.dirname(dir);
        return dir;
    }
};

/// Like `C:\`, one per fixed drive.
pub fn fixedDrives(buf: *[26][3]u8) []const [3]u8 {
    return drivesOf(buf, true);
}

/// As `fixedDrives`, with removable and network ones too.
pub fn drives(buf: *[26][3]u8) []const [3]u8 {
    return drivesOf(buf, false);
}

fn drivesOf(buf: *[26][3]u8, only_fixed: bool) []const [3]u8 {
    // Not in the metadata
    const drive_fixed = 3;
    const mask = FileSystem.GetLogicalDrives();
    var n: usize = 0;
    for (0..26) |i| {
        if (mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
        const letter: u16 = 'A' + @as(u16, @intCast(i));
        const root = [_:0]u16{ letter, ':', '\\' };
        if (only_fixed and FileSystem.GetDriveTypeW(&root) != drive_fixed) continue;
        buf[n] = .{ @intCast(letter), ':', '\\' };
        n += 1;
    }
    return buf[0..n];
}

/// Like `C:\Windows`.
pub fn windowsAlloc(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    var buf: [F.MAX_PATH]u16 = undefined;
    const n = sys.Win32.System.SystemInformation.GetSystemWindowsDirectoryW(&buf[0], buf.len);
    if (n == 0 or n >= buf.len) return error.Unexpected;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..n]);
}

/// Renames a file, even a running exe, which std's rename can't as it asks to write it. Fails if `to` exists.
pub fn move(gpa: std.mem.Allocator, from: []const u8, to: []const u8) error{ OutOfMemory, NotFound, Taken, Unexpected }!void {
    const from_w = try sys.wide(gpa, from) orelse return error.NotFound;
    defer gpa.free(from_w);
    const to_w = try sys.wide(gpa, to) orelse return error.NotFound;
    defer gpa.free(to_w);
    if (sys.ok(FileSystem.MoveFileExW(from_w, to_w, .{}))) return;
    return switch (F.GetLastError()) {
        .ERROR_FILE_NOT_FOUND, .ERROR_PATH_NOT_FOUND => error.NotFound,
        .ERROR_ALREADY_EXISTS, .ERROR_FILE_EXISTS => error.Taken,
        else => error.Unexpected,
    };
}

const tests = struct {
    const testing = std.testing;

    test move {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        const from = try std.fs.path.join(testing.allocator, &.{ dir, "a.txt" });
        defer testing.allocator.free(from);
        const to = try std.fs.path.join(testing.allocator, &.{ dir, "b.txt" });
        defer testing.allocator.free(to);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
        try move(testing.allocator, from, to);
        try testing.expectError(error.NotFound, move(testing.allocator, from, to));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "y" });
        try testing.expectError(error.Taken, move(testing.allocator, from, to));
    }

    test within {
        try testing.expect(within("C:\\Games\\Kai", "c:/games/KAI/bin/kai.exe"));
        try testing.expect(within("C:\\Games\\Kai\\", "C:\\Games\\Kai\\kai.exe"));
        try testing.expect(within("\\\\?\\C:\\Games\\Kai", "C:\\Games\\Kai\\kai.exe"));
        try testing.expect(!within("C:\\Games\\Kai", "C:\\Games\\Kai2\\kai.exe"));
        try testing.expect(!within("C:\\Games\\Kai", "C:\\Games\\Kai"));
    }

    test same {
        try testing.expect(same("C:\\Games\\Kai\\kai.exe", "c:/games/kai/KAI.EXE"));
        try testing.expect(same("\\\\?\\C:\\a", "C:\\a"));
        try testing.expect(!same("C:\\a", "C:\\b"));
    }

    test "a fixed drive" {
        var buf: [26][3]u8 = undefined;
        const fixed = fixedDrives(&buf).len;
        try testing.expect(fixed > 0);
        try testing.expect(drives(&buf).len >= fixed);
    }
};

test {
    _ = tests;
}
