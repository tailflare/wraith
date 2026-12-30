//! Win32 from skry-libs, and what its thin types need to read naturally.

const std = @import("std");

pub const Win32 = @import("win32").Win32;

const F = Win32.Foundation;

/// Whether a `BOOL` is true.
pub fn ok(b: F.BOOL) bool {
    return @backingInt(b) != 0;
}

pub fn of(v: bool) F.BOOL {
    return @fromBackingInt(@intFromBool(v));
}

/// Whether a thin handle, like `HWND`, is zero.
pub fn isNull(h: anytype) bool {
    return @backingInt(h) == 0;
}

/// A thin handle as an optional, null when zero.
pub fn opt(h: anytype) ?@TypeOf(h) {
    return if (@backingInt(h) == 0) null else h;
}

/// The zero of thin type `T`.
pub fn none(comptime T: type) T {
    return @fromBackingInt(0);
}

/// Thin value `v` as thin type `T`, like an `HGLOBAL` as the `HANDLE` it is.
pub fn as(comptime T: type, v: anytype) T {
    return @fromBackingInt(@backingInt(v));
}

/// `text` as the UTF-16 Windows takes, in `a`, unpaired surrogates included, as file names can have them. Null if it isn't text.
pub fn wide(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(a, text) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

const tests = struct {
    test wide {
        const a = std.testing.allocator;
        const lone = (try wide(a, "a\xED\xA0\x80")).?;
        defer a.free(lone);
        try std.testing.expectEqualSlices(u16, &.{ 'a', 0xD800 }, lone);
        try std.testing.expectEqual(null, try wide(a, "\xFF"));
    }

    test "thin values" {
        try std.testing.expect(ok(of(true)) and !ok(of(false)));
        try std.testing.expect(isNull(none(F.HWND)));
        try std.testing.expectEqual(null, opt(none(F.HANDLE)));
    }

    test "calls go through the linked exports" {
        try std.testing.expectEqual(std.os.windows.GetCurrentProcessId(), Win32.System.Threading.GetCurrentProcessId());
    }
};

test {
    _ = tests;
}
