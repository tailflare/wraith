//! A file's version resource: its version numbers and strings.

const std = @import("std");
const sys = @import("sys.zig");
const FileSystem = sys.Win32.Storage.FileSystem;

/// `major.minor.patch.build`
pub const Version = struct {
    major: u16,
    minor: u16,
    patch: u16,
    build: u16,

    fn of(ms: u32, ls: u32) Version {
        return .{ .major = @truncate(ms >> 16), .minor = @truncate(ms), .patch = @truncate(ls >> 16), .build = @truncate(ls) };
    }

    /// `1.2.3.4`.
    pub fn format(v: Version, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}.{d}", .{ v.major, v.minor, v.patch, v.build });
    }
};

pub const Versions = struct { file: Version, product: Version };

/// Null if there's no version resource, which is common for games.
pub fn ofFile(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?Versions {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer gpa.free(wide);
    const data = try load(gpa, wide) orelse return null;
    defer gpa.free(data);
    return fixedOf(data);
}

/// The numbers, and strings like `"DXVK"` that say what a DLL really is.
pub const FileInfo = struct {
    versions: ?Versions = null,
    description: []const u8 = "",
    product_name: []const u8 = "",
    company_name: []const u8 = "",

    pub fn deinit(f: *FileInfo, gpa: std.mem.Allocator) void {
        inline for (.{ "description", "product_name", "company_name" }) |name| gpa.free(@field(f, name));
        f.* = undefined;
    }
};

/// Null if there's no version resource.
pub fn fileInfo(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?FileInfo {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer gpa.free(wide);
    const data = try load(gpa, wide) orelse return null;
    defer gpa.free(data);

    var info: FileInfo = .{ .versions = fixedOf(data) };
    // Strings are under the first listed language, else US English Unicode
    var lang: u32 = 0x0409_04B0;
    if (query(data, std.unicode.utf8ToUtf16LeStringLiteral("\\VarFileInfo\\Translation"))) |translation| if (translation.len >= 4) {
        const pair: *align(1) const [2]u16 = @ptrCast(translation.ptr);
        lang = (@as(u32, pair[0]) << 16) | pair[1];
    };
    info.description = try stringOf(gpa, data, lang, "FileDescription");
    errdefer gpa.free(info.description);
    info.product_name = try stringOf(gpa, data, lang, "ProductName");
    errdefer gpa.free(info.product_name);
    info.company_name = try stringOf(gpa, data, lang, "CompanyName");
    return info;
}

/// The version resource of the file at `wide`, null if it has none.
fn load(gpa: std.mem.Allocator, wide: [:0]const u16) error{OutOfMemory}!?[]align(4) u8 {
    const size = FileSystem.GetFileVersionInfoSizeW(wide, null);
    if (size == 0) return null;
    const data = try gpa.alignedAlloc(u8, .of(u32), size);
    if (!sys.ok(FileSystem.GetFileVersionInfoW(wide, 0, size, data.ptr))) {
        gpa.free(data);
        return null;
    }
    return data;
}

/// The value at `path` in `data`, its length as the resource gives it.
fn query(data: []align(4) u8, path: [:0]const u16) ?[]const u8 {
    var value: *anyopaque = undefined;
    var len: u32 = 0;
    if (!sys.ok(FileSystem.VerQueryValueW(data.ptr, path, &value, &len))) return null;
    return @as([*]const u8, @ptrCast(value))[0..len];
}

fn fixedOf(data: []align(4) u8) ?Versions {
    const V = FileSystem.VS_FIXEDFILEINFO;
    const bytes = query(data, std.unicode.utf8ToUtf16LeStringLiteral("\\")) orelse return null;
    if (bytes.len < @sizeOf(V)) return null;
    const f: *align(1) const V = @ptrCast(bytes.ptr);
    if (f.dwSignature != @as(u32, @bitCast(FileSystem.VS_FFI_SIGNATURE))) return null;
    return .{ .file = .of(f.dwFileVersionMS, f.dwFileVersionLS), .product = .of(f.dwProductVersionMS, f.dwProductVersionLS) };
}

/// Empty if it's missing.
fn stringOf(gpa: std.mem.Allocator, data: []align(4) u8, lang: u32, comptime key: []const u8) error{OutOfMemory}![]const u8 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "\\StringFileInfo\\{x:0>8}\\" ++ key, .{lang}) catch unreachable;
    var wide: [64:0]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide, path) catch unreachable;
    wide[n] = 0;
    const value = query(data, wide[0..n :0]) orelse return gpa.dupe(u8, "");
    if (value.len == 0) return gpa.dupe(u8, "");
    const chars: [*]align(1) const u16 = @ptrCast(value.ptr);
    // In characters, the terminator included
    var end: usize = value.len;
    while (end > 0 and chars[end - 1] == 0) end -= 1;
    const copy = try gpa.alloc(u16, end);
    defer gpa.free(copy);
    for (copy, 0..) |*c, i| c.* = chars[i];
    return std.unicode.utf16LeToUtf8Alloc(gpa, copy) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else gpa.dupe(u8, "");
}

test "a system DLL's" {
    const gpa = std.testing.allocator;
    var dir: [sys.Win32.Foundation.MAX_PATH]u16 = undefined;
    const n = sys.Win32.System.SystemInformation.GetSystemDirectoryW(&dir[0], dir.len);
    const system = try std.unicode.utf16LeToUtf8Alloc(gpa, dir[0..n]);
    defer gpa.free(system);
    const path = try std.fs.path.join(gpa, &.{ system, "kernel32.dll" });
    defer gpa.free(path);
    try std.testing.expect((try ofFile(gpa, path)).?.file.major >= 6);
    try std.testing.expectEqual(null, try ofFile(gpa, "C:\\no\\such.dll"));
    var info = (try fileInfo(gpa, path)).?;
    defer info.deinit(gpa);
    try std.testing.expect(info.versions.?.file.major >= 6);
    try std.testing.expect(std.mem.indexOf(u8, info.company_name, "Microsoft") != null);
    try std.testing.expect(info.description.len > 0);
}
