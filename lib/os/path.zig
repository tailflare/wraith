//! Windows paths: compared as Windows does, ignoring case and slash direction.

const std = @import("std");
const FileSystem = @import("sys.zig").Win32.Storage.FileSystem;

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
    // Not in the metadata
    const drive_fixed = 3;
    const mask = FileSystem.GetLogicalDrives();
    var n: usize = 0;
    for (0..26) |i| {
        if (mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
        const letter: u16 = 'A' + @as(u16, @intCast(i));
        const root = [_:0]u16{ letter, ':', '\\' };
        if (FileSystem.GetDriveTypeW(&root) != drive_fixed) continue;
        buf[n] = .{ @intCast(letter), ':', '\\' };
        n += 1;
    }
    return buf[0..n];
}

const testing = std.testing;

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
    try testing.expect(fixedDrives(&buf).len > 0);
}
