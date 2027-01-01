const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const Gdi = sys.Win32.Graphics.Gdi;
const Wm = sys.Win32.UI.WindowsAndMessaging;

/// The first, `side` wide, from the nearest size. 8-bit RGBA in `a`, or null without one.
pub fn read(a: std.mem.Allocator, path: []const u8, side: u32) error{ OutOfMemory, Failed }!?[]u8 {
    const wide = try sys.wide(a, path) orelse return null;
    defer a.free(wide);
    const across = std.math.cast(i32, side) orelse return error.Failed;
    var icon = sys.none(Wm.HICON);
    const count = Wm.PrivateExtractIconsW(wide.ptr, 0, across, across, &icon, null, 1, 0);
    if (count == 0 or count == std.math.maxInt(u32) or sys.isNull(icon)) return null;
    defer _ = Wm.DestroyIcon(icon);
    var info: Wm.ICONINFO = undefined;
    if (!sys.ok(Wm.GetIconInfo(icon, &info))) return error.Failed;
    defer for ([_]Gdi.HBITMAP{ info.hbmMask, info.hbmColor }) |b| if (!sys.isNull(b)) {
        _ = Gdi.DeleteObject(@bitCast(b));
    }
    // Only black, white and inverted
    if (sys.isNull(info.hbmColor)) return null;
    const out = try pixelsOf(a, info.hbmColor, side);
    errdefer a.free(out);
    const pixels = std.mem.bytesAsSlice([4]u8, out);
    for (pixels) |*p| std.mem.swap(u8, &p[0], &p[2]);
    for (pixels) |p| {
        if (p[3] != 0) return out;
    }
    // An old one without alpha. Its mask is black where solid
    const mask = try pixelsOf(a, info.hbmMask, side);
    defer a.free(mask);
    for (pixels, std.mem.bytesAsSlice([4]u8, mask)) |*p, m| p[3] = if (m[0] == 0) 255 else 0;
    return out;
}

/// BGRA, top row first.
fn pixelsOf(a: std.mem.Allocator, of: Gdi.HBITMAP, side: u32) error{ OutOfMemory, Failed }![]u8 {
    const out = try a.alloc(u8, @as(usize, side) * side * 4);
    errdefer a.free(out);
    const dc = Gdi.GetDC(sys.none(F.HWND));
    defer _ = Gdi.ReleaseDC(sys.none(F.HWND), dc);
    var info: Gdi.BITMAPINFO = std.mem.zeroes(Gdi.BITMAPINFO);
    info.bmiHeader = .{
        .biSize = @sizeOf(Gdi.BITMAPINFOHEADER),
        .biWidth = @intCast(side),
        .biHeight = -@as(i32, @intCast(side)),
        .biPlanes = 1,
        .biBitCount = 32,
        .biCompression = @backingInt(Gdi.BI_COMPRESSION.BI_RGB),
        .biSizeImage = 0,
        .biXPelsPerMeter = 0,
        .biYPelsPerMeter = 0,
        .biClrUsed = 0,
        .biClrImportant = 0,
    };
    if (Gdi.GetDIBits(dc, of, 0, side, out.ptr, &info, .DIB_RGB_COLORS) != side) return error.Failed;
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "a program's icon, and none of what has none" {
        const a = testing.allocator;
        const found = (try read(a, "C:\\Windows\\explorer.exe", 48)) orelse return error.NoIcon;
        defer a.free(found);
        try testing.expectEqual(48 * 48 * 4, found.len);
        var solid: usize = 0;
        for (std.mem.bytesAsSlice([4]u8, found)) |p| solid += @intFromBool(p[3] == 255);
        try testing.expect(solid > 100 and solid < 48 * 48);
        try testing.expectEqual(null, try read(a, "C:\\Windows\\System32\\ntdll.dll", 48));
        try testing.expectEqual(null, try read(a, "C:\\not\\there.exe", 48));
    }
};

test {
    _ = tests;
}
