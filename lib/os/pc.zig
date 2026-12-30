//! This PC.

const std = @import("std");
const sys = @import("sys.zig");
const Info = sys.Win32.System.SystemInformation;

/// Its name, like `DESKTOP-ABC123`, in `gpa`.
pub fn name(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    var len: u32 = 0;
    _ = Info.GetComputerNameExW(.ComputerNamePhysicalDnsHostname, null, &len);
    if (len == 0) return error.Unexpected;
    const buf = try gpa.alloc(u16, len);
    defer gpa.free(buf);
    if (!sys.ok(Info.GetComputerNameExW(.ComputerNamePhysicalDnsHostname, @ptrCast(buf.ptr), &len))) return error.Unexpected;
    return std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..len]) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
}

const tests = struct {
    test "this PC has a name" {
        const got = try name(std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expect(got.len > 0);
    }
};

test {
    _ = tests;
}
