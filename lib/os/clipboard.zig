//! The clipboard: its text, and pictures. Another program holding it is waited for, 100 ms at most.

const std = @import("std");
const sys = @import("sys.zig");
const thread = @import("thread.zig");
const F = sys.Win32.Foundation;
const Memory = sys.Win32.System.Memory;
const Exchange = sys.Win32.System.DataExchange;
const Gdi = sys.Win32.Graphics.Gdi;
const Wm = sys.Win32.UI.WindowsAndMessaging;
const Kind = sys.Win32.System.Ole.CLIPBOARD_FORMAT;

pub const Error = error{
    OutOfMemory,

    /// Another program is using it.
    Busy,

    Failed,
};

/// Replaces the contents. Invalid UTF-8 is replaced with the replacement character.
pub fn setText(a: std.mem.Allocator, text: []const u8) Error!void {
    const wide = std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(text)}) catch return error.OutOfMemory;
    defer a.free(wide);
    const units = try sys.wide(a, wide) orelse return error.Failed;
    defer a.free(units);
    return set(.CF_UNICODETEXT, &.{std.mem.sliceAsBytes(units[0 .. units.len + 1])});
}

/// Allocated with `a`, or null if there's no text. Unpaired surrogates become WTF-8.
pub fn textAlloc(a: std.mem.Allocator) Error!?[]u8 {
    const bytes = try get(a, .CF_UNICODETEXT) orelse return null;
    defer a.free(bytes);
    const units = try a.alloc(u16, bytes.len / 2);
    defer a.free(units);
    @memcpy(std.mem.sliceAsBytes(units), bytes[0 .. units.len * 2]);
    return try std.unicode.wtf16LeToWtf8Alloc(a, units[0 .. std.mem.findScalar(u16, units, 0) orelse units.len]);
}

/// Replaces the contents with a picture, BGRA in sRGB from the top left with no gaps.
pub fn setPicture(width: u32, height: u32, pixels: []const u8) Error!void {
    std.debug.assert(pixels.len == @as(usize, width) * height * 4);
    return set(.CF_DIBV5, &.{ std.mem.asBytes(&headerOf(width, height, pixels.len)), pixels });
}

fn headerOf(width: u32, height: u32, size: usize) Gdi.BITMAPV5HEADER {
    return .{
        .bV5Size = @sizeOf(Gdi.BITMAPV5HEADER),
        .bV5Width = @intCast(width),
        // From the top
        .bV5Height = -@as(i32, @intCast(height)),
        .bV5Planes = 1,
        .bV5BitCount = 32,
        .bV5Compression = .BI_BITFIELDS,
        .bV5SizeImage = @intCast(size),
        .bV5RedMask = 0x00FF0000,
        .bV5GreenMask = 0x0000FF00,
        .bV5BlueMask = 0x000000FF,
        .bV5AlphaMask = 0xFF000000,
        // LCS_sRGB
        .bV5CSType = 0x73524742,
        // LCS_GM_IMAGES
        .bV5Intent = 4,
    };
}

/// The picture as a BMP file, allocated with `a`, or null if there's none.
pub fn pictureAlloc(a: std.mem.Allocator) Error!?[]u8 {
    const dib = try get(a, .CF_DIBV5) orelse return null;
    defer a.free(dib);
    return try bmpOf(a, dib);
}

/// `dib` with the file's own header, which says where its pixels are.
fn bmpOf(a: std.mem.Allocator, dib: []const u8) Error![]u8 {
    const info = @sizeOf(Gdi.BITMAPINFOHEADER);
    if (dib.len < info) return error.Failed;
    const size = std.mem.readInt(u32, dib[0..4], .little);
    const bits = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    const colors = std.mem.readInt(u32, dib[32..36], .little);
    // Bigger headers include them
    const masks: u64 = if (size == info and compression == @backingInt(Gdi.BI_COMPRESSION.BI_BITFIELDS)) 12 else 0;
    const palette: u64 = 4 * @as(u64, if (colors == 0 and bits <= 8) @as(u32, 1) << @intCast(bits) else colors);
    const at = 14 + size + masks + palette;
    if (at - 14 > dib.len) return error.Failed;
    const out = try a.alloc(u8, 14 + dib.len);
    @memset(out[0..14], 0);
    out[0..2].* = "BM".*;
    std.mem.writeInt(u32, out[2..6], @truncate(out.len), .little);
    std.mem.writeInt(u32, out[10..14], @intCast(at), .little);
    @memcpy(out[14..], dib);
    return out;
}

/// Replaces the contents with `parts`, joined.
fn set(kind: Kind, parts: []const []const u8) Error!void {
    var size: usize = 0;
    for (parts) |p| size += p.len;
    const memory = sys.opt(Memory.GlobalAlloc(.{ .GMEM_MOVEABLE = true }, size)) orelse return error.OutOfMemory;
    var given = false;
    defer if (!given) {
        _ = F.GlobalFree(memory);
    };
    {
        const to: [*]u8 = @ptrCast(Memory.GlobalLock(memory) orelse return error.Failed);
        defer _ = Memory.GlobalUnlock(memory);
        var at: usize = 0;
        for (parts) |p| {
            @memcpy(to[at..][0..p.len], p);
            at += p.len;
        }
    }
    const opened: Opened = try .init();
    defer opened.deinit();
    if (!sys.ok(Exchange.EmptyClipboard())) return error.Failed;
    if (sys.isNull(Exchange.SetClipboardData(@intCast(@backingInt(kind)), sys.as(F.HANDLE, memory)))) return error.Failed;
    given = true;
}

/// The contents as `kind`, which Windows converts if it can, or null.
fn get(a: std.mem.Allocator, kind: Kind) Error!?[]u8 {
    const opened: Opened = try .init();
    defer opened.deinit();
    const memory = sys.as(F.HGLOBAL, sys.opt(Exchange.GetClipboardData(@intCast(@backingInt(kind)))) orelse return null);
    const from: [*]const u8 = @ptrCast(Memory.GlobalLock(memory) orelse return error.Failed);
    defer _ = Memory.GlobalUnlock(memory);
    return try a.dupe(u8, from[0..Memory.GlobalSize(memory)]);
}

/// The open clipboard, with our own window, which is needed to set it.
const Opened = struct {
    owner: F.HWND,

    fn init() Error!Opened {
        const owner = sys.opt(Wm.CreateWindowExW(.{}, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), null, .{}, 0, 0, 0, 0, Wm.HWND_MESSAGE, sys.none(Wm.HMENU), sys.none(F.HINSTANCE), null)) orelse return error.Failed;
        errdefer _ = Wm.DestroyWindow(owner);
        var tries: u32 = 0;
        while (!sys.ok(Exchange.OpenClipboard(owner))) : (tries += 1) {
            if (tries == 10) return error.Busy;
            thread.sleepMs(10);
        }
        return .{ .owner = owner };
    }

    fn deinit(o: Opened) void {
        _ = Exchange.CloseClipboard();
        _ = Wm.DestroyWindow(o.owner);
    }
};

const tests = struct {
    const testing = std.testing;

    test "a picture's bitmap is a BMP file with its header" {
        const a = testing.allocator;
        const pixels = [_]u8{ 0, 0, 255, 9, 255, 0, 0, 7 };
        const dib = try std.mem.concat(a, u8, &.{ std.mem.asBytes(&headerOf(1, 2, pixels.len)), &pixels });
        defer a.free(dib);
        const file = try bmpOf(a, dib);
        defer a.free(file);
        try testing.expectEqual(14 + 124, std.mem.readInt(u32, file[10..14], .little));
        try testing.expectEqualSlices(u8, &pixels, file[14 + 124 ..]);
        try testing.expectError(error.Failed, bmpOf(a, dib[0..20]));
    }
};

test {
    _ = tests;
}
