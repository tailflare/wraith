//! Kernel drivers.

const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const Services = sys.Win32.System.Services;

/// Names of the drivers running now. `freeNames` them.
pub fn runningAlloc(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]const []const u8 {
    return list(gpa, 64 * 1024);
}

pub fn freeNames(gpa: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn list(gpa: std.mem.Allocator, first_size: usize) error{ OutOfMemory, Unexpected }![]const []const u8 {
    const manager = sys.opt(Services.OpenSCManagerW(null, null, Services.SC_MANAGER_ENUMERATE_SERVICE)) orelse return error.Unexpected;
    defer _ = Services.CloseServiceHandle(manager);
    var buf = try gpa.alignedAlloc(u8, .of(Services.ENUM_SERVICE_STATUS_PROCESSW), first_size);
    defer gpa.free(buf);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    // Read in chunks, as the reported size can be too small and retrying could loop forever
    var resume_at: u32 = 0;
    for (0..4096) |_| {
        var needed: u32 = 0;
        var count: u32 = 0;
        const ok = sys.ok(Services.EnumServicesStatusExW(manager, .SC_ENUM_PROCESS_INFO, .SERVICE_DRIVER, .SERVICE_ACTIVE, @ptrCast(buf.ptr), @intCast(buf.len), &needed, &count, &resume_at, null));
        const more = !ok and F.GetLastError() == .ERROR_MORE_DATA;
        if (!ok and !more) return error.Unexpected;
        if (more and count == 0) {
            // One entry bigger than the whole buffer
            const size = @max(needed, buf.len) + 4096;
            gpa.free(buf);
            buf = &.{};
            buf = try gpa.alignedAlloc(u8, .of(Services.ENUM_SERVICE_STATUS_PROCESSW), size);
            continue;
        }
        const services: [*]const Services.ENUM_SERVICE_STATUS_PROCESSW = @ptrCast(buf.ptr);
        try names.ensureUnusedCapacity(gpa, count);
        for (services[0..count]) |s| {
            const wide = std.mem.span(@as([*:0]const u16, @ptrCast(s.lpServiceName.?)));
            const utf8 = try gpa.alloc(u8, std.unicode.calcWtf8Len(wide));
            names.appendAssumeCapacity(utf8[0..std.unicode.wtf16LeToWtf8(utf8, wide)]);
        }
        if (!more) return names.toOwnedSlice(gpa);
    }
    return error.Unexpected;
}

const tests = struct {
    test "the file system's driver runs" {
        const names = try runningAlloc(std.testing.allocator);
        defer freeNames(std.testing.allocator, names);
        for (names) |n| {
            if (std.ascii.eqlIgnoreCase(n, "Ntfs") or std.ascii.eqlIgnoreCase(n, "ReFS")) return;
        }
        return error.TestUnexpectedResult;
    }

    test "a small buffer gets the same, a few at a time" {
        const gpa = std.testing.allocator;
        const all = try runningAlloc(gpa);
        defer freeNames(gpa, all);
        // Smaller than one entry, so it grows too
        const bit = try list(gpa, 16);
        defer freeNames(gpa, bit);
        // Drivers can start or stop between the two
        try std.testing.expect(bit.len + 8 >= all.len and all.len + 8 >= bit.len);
    }
};

test {
    _ = tests;
}
