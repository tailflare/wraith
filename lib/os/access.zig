//! Who can add files to a folder.

const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const Security = sys.Win32.Security;
const Authorization = Security.Authorization;
const FileSystem = sys.Win32.Storage.FileSystem;
const Rights = FileSystem.FILE_ACCESS_RIGHTS;

pub const Error = error{ OutOfMemory, NotFound, Denied, Unexpected };

/// Whether this process can add files to `dir`.
pub fn canAdd(gpa: std.mem.Allocator, dir: []const u8) error{ OutOfMemory, NotFound, Unexpected }!bool {
    const h = open(gpa, dir, .FILE_ADD_FILE) catch |err| return switch (err) {
        error.Denied => false,
        else => |e| e,
    };
    _ = F.CloseHandle(h);
    return true;
}

/// Lets the user with `sid` add files to `dir`, and change the ones they add. What's there already stays as it is.
pub fn letAdd(gpa: std.mem.Allocator, dir: []const u8, sid: []const u8) Error!void {
    const h = try open(gpa, dir, .{ .READ_CONTROL = true, .WRITE_DAC = true });
    defer _ = F.CloseHandle(h);
    var now: ?*Security.ACL = null;
    var descriptor: Security.PSECURITY_DESCRIPTOR = @fromBackingInt(0);
    const dacl: Security.OBJECT_SECURITY_INFORMATION = .{ .DACL_SECURITY_INFORMATION = true };
    if (@backingInt(Authorization.GetSecurityInfo(h, .SE_FILE_OBJECT, dacl, null, null, @ptrCast(&now), null, &descriptor)) != 0) return error.Unexpected;
    defer free(descriptor);
    // With none, everyone can
    const old = now orelse return;

    const them = try sidOf(gpa, sid);
    defer free(them);
    const creator = try sidOf(gpa, "S-1-3-0");
    defer free(creator);
    const change: Rights = .{ .FILE_READ_DATA = true, .FILE_WRITE_DATA = true, .FILE_APPEND_DATA = true, .FILE_READ_EA = true, .FILE_WRITE_EA = true, .FILE_EXECUTE = true, .FILE_READ_ATTRIBUTES = true, .FILE_WRITE_ATTRIBUTES = true, .DELETE = true, .READ_CONTROL = true, .SYNCHRONIZE = true };
    var entries = [_]Authorization.EXPLICIT_ACCESS_W{
        entry(them, .FILE_ADD_FILE, .{}),
        entry(creator, change, .{ .OBJECT_INHERIT_ACE = true, .INHERIT_ONLY_ACE = true }),
    };
    var new: *Security.ACL = undefined;
    if (@backingInt(Authorization.SetEntriesInAclW(entries.len, &entries[0], old, &new)) != 0) return error.Unexpected;
    defer _ = F.LocalFree(@fromBackingInt(@bitCast(@intFromPtr(new))));

    const was: *const Security.SECURITY_DESCRIPTOR = @ptrFromInt(@as(usize, @bitCast(@backingInt(descriptor))));
    var next: Security.SECURITY_DESCRIPTOR = undefined;
    const to: Security.PSECURITY_DESCRIPTOR = @fromBackingInt(@bitCast(@intFromPtr(&next)));
    if (!sys.ok(Security.InitializeSecurityDescriptor(to, 1)) or !sys.ok(Security.SetSecurityDescriptorDacl(to, sys.of(true), new, sys.of(false)))) return error.Unexpected;
    // Else Windows forgets which entries came from the folder above
    const mask: Security.SECURITY_DESCRIPTOR_CONTROL = .{ .SE_DACL_AUTO_INHERIT_REQ = true, .SE_DACL_AUTO_INHERITED = true, .SE_DACL_PROTECTED = true };
    const inherits = was.Control.SE_DACL_AUTO_INHERITED;
    if (!sys.ok(Security.SetSecurityDescriptorControl(to, mask, .{ .SE_DACL_AUTO_INHERIT_REQ = inherits, .SE_DACL_AUTO_INHERITED = inherits, .SE_DACL_PROTECTED = was.Control.SE_DACL_PROTECTED }))) return error.Unexpected;
    // Only this folder, where `SetSecurityInfo` goes through all in it
    if (!sys.ok(Security.SetKernelObjectSecurity(h, dacl, to))) return failed();
}

fn open(gpa: std.mem.Allocator, dir: []const u8, access: Rights) Error!F.HANDLE {
    const wide = try sys.wide(gpa, dir) orelse return error.NotFound;
    defer gpa.free(wide);
    const h = FileSystem.CreateFileW(wide, @bitCast(access), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true, .FILE_SHARE_DELETE = true }, null, .OPEN_EXISTING, .{ .FILE_FLAG_BACKUP_SEMANTICS = true }, sys.none(F.HANDLE));
    return if (h == F.INVALID_HANDLE_VALUE) failed() else h;
}

fn failed() Error {
    return switch (F.GetLastError()) {
        .ERROR_FILE_NOT_FOUND, .ERROR_PATH_NOT_FOUND => error.NotFound,
        .ERROR_ACCESS_DENIED => error.Denied,
        else => error.Unexpected,
    };
}

fn entry(sid: Security.PSID, access: Rights, inherited: Security.ACE_FLAGS) Authorization.EXPLICIT_ACCESS_W {
    return .{
        .grfAccessPermissions = @bitCast(access),
        .grfAccessMode = .GRANT_ACCESS,
        .grfInheritance = inherited,
        .Trustee = .{ .pMultipleTrustee = null, .MultipleTrusteeOperation = .NO_MULTIPLE_TRUSTEE, .TrusteeForm = .TRUSTEE_IS_SID, .TrusteeType = .TRUSTEE_IS_UNKNOWN, .ptstrName = @ptrFromInt(@as(usize, @bitCast(@backingInt(sid)))) },
    };
}

/// Free it with `free`.
fn sidOf(gpa: std.mem.Allocator, text: []const u8) Error!Security.PSID {
    const wide = try sys.wide(gpa, text) orelse return error.Unexpected;
    defer gpa.free(wide);
    var sid: Security.PSID = @fromBackingInt(0);
    if (!sys.ok(Authorization.ConvertStringSidToSidW(wide, &sid))) return error.Unexpected;
    return sid;
}

/// Windows' own memory.
fn free(p: anytype) void {
    _ = F.LocalFree(@fromBackingInt(@backingInt(p)));
}

pub const tests = struct {
    const user = @import("user.zig");

    const testing = std.testing;

    /// For tests: everyone can only read `path`, administrators too, until `unlock`.
    pub fn lock(path: []const u8) !void {
        try protect(path, std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;OICI;GRGX;;;WD)"));
    }

    /// Else the test's folder can't be deleted.
    pub fn unlock(path: []const u8) void {
        protect(path, std.unicode.utf8ToUtf16LeStringLiteral("D:(A;OICI;GA;;;WD)")) catch |err| std.log.err("{s} stays locked: {t}", .{ path, err });
    }

    fn protect(path: []const u8, access: [:0]const u16) !void {
        const wide = (try sys.wide(testing.allocator, path)).?;
        defer testing.allocator.free(wide);
        var to: Security.PSECURITY_DESCRIPTOR = @fromBackingInt(0);
        try testing.expect(sys.ok(Authorization.ConvertStringSecurityDescriptorToSecurityDescriptorW(access, Authorization.SDDL_REVISION_1, &to, null)));
        defer free(to);
        try testing.expect(sys.ok(Security.SetFileSecurityW(wide, .{ .DACL_SECURITY_INFORMATION = true }, to)));
    }

    test letAdd {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "game");
        const dir = try tmp.dir.realPathFileAlloc(testing.io, "game", testing.allocator);
        defer testing.allocator.free(dir);
        try testing.expect(try canAdd(testing.allocator, dir));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "game/theirs.txt", .data = "x" });
        const theirs = try tmp.dir.realPathFileAlloc(testing.io, "game/theirs.txt", testing.allocator);
        defer testing.allocator.free(theirs);
        {
            try lock(theirs);
            defer unlock(theirs);
            try lock(dir);
            defer unlock(dir);
            try testing.expect(!try canAdd(testing.allocator, dir));
            try testing.expectError(error.AccessDenied, tmp.dir.writeFile(testing.io, .{ .sub_path = "game/ours.txt", .data = "x" }));

            const sid = try user.sidAlloc(testing.allocator);
            defer testing.allocator.free(sid);
            try letAdd(testing.allocator, dir, sid);
            try testing.expect(try canAdd(testing.allocator, dir));
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "game/ours.txt", .data = "x" });
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "game/ours.txt", .data = "y" });
            try tmp.dir.deleteFile(testing.io, "game/ours.txt");
            // Not what was there
            try testing.expectError(error.AccessDenied, tmp.dir.writeFile(testing.io, .{ .sub_path = "game/theirs.txt", .data = "y" }));
            try testing.expectError(error.NotFound, canAdd(testing.allocator, "C:\\no such folder\\at all"));
        }
        // It'd be left behind
        try tmp.dir.deleteTree(testing.io, "game");
    }
};

test {
    _ = tests;
}
