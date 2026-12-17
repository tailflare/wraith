//! The user this process runs as.

const std = @import("std");
const sys = @import("sys.zig");
const com = @import("com.zig");
const F = sys.Win32.Foundation;
const Security = sys.Win32.Security;
const Threading = sys.Win32.System.Threading;

/// The user's SID as text, like `S-1-5-21-...`. Elevated or not, it's the same user.
pub fn sidAlloc(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    var token: F.HANDLE = undefined;
    if (!sys.ok(Threading.OpenProcessToken(Threading.GetCurrentProcess(), .{ .TOKEN_QUERY = true }, &token))) return error.Unexpected;
    defer _ = F.CloseHandle(token);
    var needed: u32 = 0;
    _ = Security.GetTokenInformation(token, .TokenUser, null, 0, &needed);
    const info = try gpa.alignedAlloc(u8, .of(usize), needed);
    defer gpa.free(info);
    if (!sys.ok(Security.GetTokenInformation(token, .TokenUser, info.ptr, needed, &needed))) return error.Unexpected;
    const user: *const Security.TOKEN_USER = @ptrCast(info.ptr);
    var text: *u16 = undefined;
    if (!sys.ok(Security.Authorization.ConvertSidToStringSidW(user.User.Sid, &text))) return error.Unexpected;
    defer _ = F.LocalFree(@fromBackingInt(@intCast(@intFromPtr(text))));
    const chars: [*:0]u16 = @ptrCast(text);
    return std.unicode.utf16LeToUtf8Alloc(gpa, std.mem.span(chars)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unexpected,
    };
}

/// Their Pictures folder, or null if they have none.
pub fn picturesAlloc(gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    const Shell = sys.Win32.UI.Shell;
    var id = Shell.FOLDERID_Pictures;
    var text: *u16 = undefined;
    if (!com.ok(Shell.SHGetKnownFolderPath(&id, 0, sys.none(F.HANDLE), &text))) return null;
    defer sys.Win32.System.Com.CoTaskMemFree(text);
    const chars: [*:0]u16 = @ptrCast(text);
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(chars));
}

test "a SID" {
    const sid = try sidAlloc(std.testing.allocator);
    defer std.testing.allocator.free(sid);
    try std.testing.expect(std.mem.startsWith(u8, sid, "S-1-"));
}
