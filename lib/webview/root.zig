//! WebView2 in our own window: a page from a folder, embedded files or a URL, with text messages both ways. Uses the installed Evergreen runtime, so no loader DLL ships.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");

pub const View = @import("View.zig");

/// The Evergreen runtime's client id, under EdgeUpdate.
const client_key = "Software\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";

const arch_dir = switch (builtin.cpu.arch) {
    .x86_64 => "x64",
    .x86 => "x86",
    .aarch64 => "arm64",
    else => @compileError("WebView2 has no runtime for this arch"),
};

/// The runtime's `EmbeddedBrowserWebView.dll` for this arch, for the machine or else this user. Null if not installed.
pub fn runtimeDll(gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    const places = [_]Place{ .{ .machine, .x86 }, .{ .user, .native } };
    for (places) |p| {
        const version = try value(gpa, p, "pv") orelse continue;
        defer gpa.free(version);
        const location = try value(gpa, p, "location") orelse continue;
        defer gpa.free(location);
        // An uninstalled runtime leaves 0.0.0.0
        if (version.len == 0 or std.mem.eql(u8, version, "0.0.0.0")) continue;
        return try std.fs.path.join(gpa, &.{ location, version, "EBWebView", arch_dir, "EmbeddedBrowserWebView.dll" });
    }
    return null;
}

const Place = struct { os.registry.Root, os.registry.View };

/// A value of the client's key, or null if it can't be read.
fn value(gpa: std.mem.Allocator, place: Place, name: []const u8) error{OutOfMemory}!?[]u8 {
    return os.registry.stringAlloc(gpa, place[0], place[1], client_key, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unexpected => null,
    };
}

test {
    _ = View;
}

test "the runtime is found where Windows 11 has it" {
    const dll = try runtimeDll(std.testing.allocator) orelse return error.SkipZigTest;
    defer std.testing.allocator.free(dll);
    try std.testing.expect(std.mem.endsWith(u8, dll, "EmbeddedBrowserWebView.dll"));
}
