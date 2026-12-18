//! Secrets in Windows' Credential Manager, the current user's, as generic credentials.

const std = @import("std");
const sys = @import("sys.zig");
const Cred = sys.Win32.Security.Credentials;

pub const Error = error{ OutOfMemory, Unexpected };

/// What's saved as one `target`. The caller frees both.
pub const Saved = struct { user: []u8, secret: []u8 };

/// What's saved as `target`, in `gpa`, or null if there's nothing.
pub fn read(gpa: std.mem.Allocator, target: []const u8) Error!?Saved {
    const target_w = try wide(gpa, target);
    defer gpa.free(target_w);
    var got: *Cred.CREDENTIALW = undefined;
    if (!sys.ok(Cred.CredReadW(target_w, .CRED_TYPE_GENERIC, 0, &got))) return null;
    defer Cred.CredFree(@ptrCast(got));
    const user: []u8 = if (got.UserName) |u| std.unicode.utf16LeToUtf8Alloc(gpa, std.mem.sliceTo(@as([*:0]const u16, @ptrCast(u)), 0)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected else try gpa.dupe(u8, "");
    errdefer gpa.free(user);
    const blob: [*]const u8 = @ptrCast(got.CredentialBlob orelse return .{ .user = user, .secret = try gpa.dupe(u8, "") });
    return .{ .user = user, .secret = try gpa.dupe(u8, blob[0..got.CredentialBlobSize]) };
}

/// Saves `secret` as `target`, named `user`, on this PC only.
pub fn write(gpa: std.mem.Allocator, target: []const u8, user: []const u8, secret: []const u8) Error!void {
    const target_w = try wide(gpa, target);
    defer gpa.free(target_w);
    const user_w = try wide(gpa, user);
    defer gpa.free(user_w);
    var c: Cred.CREDENTIALW = std.mem.zeroes(Cred.CREDENTIALW);
    c.Type = .CRED_TYPE_GENERIC;
    c.TargetName = @ptrCast(target_w.ptr);
    c.UserName = @ptrCast(user_w.ptr);
    c.CredentialBlobSize = @intCast(secret.len);
    c.CredentialBlob = @ptrCast(@constCast(secret.ptr));
    c.Persist = .CRED_PERSIST_LOCAL_MACHINE;
    if (!sys.ok(Cred.CredWriteW(&c, 0))) return error.Unexpected;
}

/// Deletes what's saved as `target`, if anything is.
pub fn delete(gpa: std.mem.Allocator, target: []const u8) Error!void {
    const target_w = try wide(gpa, target);
    defer gpa.free(target_w);
    _ = Cred.CredDeleteW(target_w, .CRED_TYPE_GENERIC, 0);
}

fn wide(gpa: std.mem.Allocator, text: []const u8) Error![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, text) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
}

const testing = std.testing;

test "a secret is saved, read and deleted" {
    const gpa = testing.allocator;
    const target = "Wraith test secret";
    try write(gpa, target, "someone", "hush");
    const got = (try read(gpa, target)).?;
    defer gpa.free(got.user);
    defer gpa.free(got.secret);
    try testing.expectEqualStrings("someone", got.user);
    try testing.expectEqualStrings("hush", got.secret);
    try delete(gpa, target);
    try testing.expectEqual(null, try read(gpa, target));
}
