//! A fixed-size temporary file, mapped a window at a time, for data too big for memory. Deleted when closed or the process ends. Only written parts use disk, and writes fault if it's full.

const Mapped = @This();

const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const FileSystem = sys.Win32.Storage.FileSystem;
const Memory = sys.Win32.System.Memory;

/// How much a `Window` maps at once. Less on x86, which has little address space.
pub const window_len: usize = if (@sizeOf(usize) == 8) 256 << 20 else 8 << 20;

/// Where views can start.
const granularity = 64 << 10;

file: F.HANDLE,
mapping: F.HANDLE,
len: u64,

pub const Error = error{ OpenFailed, TooBig };

/// A file at `path`, replaced if it's there, of `len` bytes, all zero.
pub fn create(a: std.mem.Allocator, path: []const u8, len: u64) Error!Mapped {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(a, path) catch return error.OpenFailed;
    defer a.free(wide);
    const file = FileSystem.CreateFileW(wide, @bitCast(F.GENERIC_ACCESS_RIGHTS{ .GENERIC_READ = true, .GENERIC_WRITE = true }), .{ .FILE_SHARE_READ = true, .FILE_SHARE_DELETE = true }, null, .CREATE_ALWAYS, .{ .FILE_ATTRIBUTE_TEMPORARY = true, .FILE_FLAG_DELETE_ON_CLOSE = true }, sys.none(F.HANDLE));
    if (file == F.INVALID_HANDLE_VALUE) return error.OpenFailed;
    errdefer _ = F.CloseHandle(file);
    // Sparse, else Windows gives it all its disk space up front
    var returned: u32 = 0;
    _ = sys.Win32.System.IO.DeviceIoControl(file, sys.Win32.System.Ioctl.FSCTL_SET_SPARSE, null, 0, null, 0, &returned, null);
    const size = @max(len, 1);
    if (!sys.ok(FileSystem.SetFilePointerEx(file, @intCast(size), null, .FILE_BEGIN)) or !sys.ok(FileSystem.SetEndOfFile(file))) return error.TooBig;
    const mapping = sys.opt(Memory.CreateFileMappingW(file, null, .{ .PAGE_READWRITE = true }, @truncate(size >> 32), @truncate(size), null)) orelse return error.TooBig;
    return .{ .file = file, .mapping = mapping, .len = len };
}

/// Every `Window` on it is closed first.
pub fn close(m: *Mapped) void {
    _ = F.CloseHandle(m.mapping);
    _ = F.CloseHandle(m.file);
}

/// One view of a file, moved when another part is needed. Use from one thread.
pub const Window = struct {
    of: *const Mapped,
    base: u64 = 0,
    view: ?[*]u8 = null,
    len: usize = 0,

    /// `n` bytes from `offset`, up to a window's size. Valid until the next call.
    pub fn at(w: *Window, offset: u64, n: usize) error{MapFailed}![]u8 {
        if (w.view) |v| if (offset >= w.base and offset + n <= w.base + w.len) return v[@intCast(offset - w.base)..][0..n];
        w.close();
        const base = offset - offset % granularity;
        const want = @max(window_len, @as(usize, @intCast(offset - base)) + n);
        const len: usize = @intCast(@min(@as(u64, want), w.of.len - base));
        if (offset + n > base + len) return error.MapFailed;
        const view = sys.opt(Memory.MapViewOfFile(w.of.mapping, .FILE_MAP_ALL_ACCESS, @truncate(base >> 32), @truncate(base), len)) orelse return error.MapFailed;
        w.view = @ptrFromInt(@as(usize, @bitCast(@backingInt(view))));
        w.base = base;
        w.len = len;
        return w.view.?[@intCast(offset - base)..][0..n];
    }

    pub fn close(w: *Window) void {
        if (w.view) |v| _ = Memory.UnmapViewOfFile(@fromBackingInt(@bitCast(@intFromPtr(v))));
        w.view = null;
    }
};

const tests = struct {
    test "what's written is there, a window at a time" {
        const testing = std.testing;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        const path = try std.fs.path.join(testing.allocator, &.{ dir, "mapped.bin" });
        defer testing.allocator.free(path);
        // Past a window, so the second write moves it
        const len: u64 = window_len + 3 * granularity;
        var m = try create(testing.allocator, path, len);
        defer m.close();
        var w: Window = .{ .of = &m };
        defer w.close();
        @memcpy(try w.at(10, 4), "abcd");
        @memcpy(try w.at(len - 4, 4), "wxyz");
        try testing.expectEqualStrings("abcd", try w.at(10, 4));
        try testing.expectEqualStrings("wxyz", try w.at(len - 4, 4));
        // Untouched, it reads zero
        try testing.expectEqual(0, (try w.at(len / 2, 1))[0]);
    }
};

test {
    _ = tests;
}
