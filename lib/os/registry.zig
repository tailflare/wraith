//! Reads the registry, and writes under the current user. Only what's needed so far.

const std = @import("std");
const sys = @import("sys.zig");
const Registry = sys.Win32.System.Registry;

pub const Root = enum { machine, user };

/// `x86` is the 32-bit view, where 32-bit installers write.
pub const View = enum { native, x86 };

pub const Error = error{ OutOfMemory, Unexpected };

/// A string value, expanded. Null if it doesn't exist.
pub fn stringAlloc(gpa: std.mem.Allocator, root: Root, view: View, key: []const u8, value: []const u8) Error!?[]u8 {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const value_w = try sys.wide(gpa, value) orelse return error.Unexpected;
    defer gpa.free(value_w);
    const flags: Registry.REG_ROUTINE_FLAGS = .{ .RRF_RT_REG_SZ = true, .RRF_RT_REG_EXPAND_SZ = true, .RRF_SUBKEY_WOW6432KEY = view == .x86 };
    var len: u32 = 0;
    if (Registry.RegGetValueW(handleOf(root), key_w, value_w, flags, null, null, &len) != .NO_ERROR) return null;
    const buf = try gpa.alloc(u16, len / 2 + 1);
    defer gpa.free(buf);
    len = @intCast(buf.len * 2);
    if (Registry.RegGetValueW(handleOf(root), key_w, value_w, flags, null, buf.ptr, &len) != .NO_ERROR) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.sliceTo(buf[0 .. len / 2], 0));
}

/// A number. Null if it doesn't exist.
pub fn dword(root: Root, key: [*:0]const u16, value: [*:0]const u16) ?u32 {
    var out: u32 = 0;
    var len: u32 = @sizeOf(u32);
    return if (Registry.RegGetValueW(handleOf(root), key, value, .{ .RRF_RT_REG_DWORD = true }, null, &out, &len) == .NO_ERROR) out else null;
}

/// A string value without expanding `%VARS%`, like for `PATH`. Null if it doesn't exist.
pub fn rawStringAlloc(gpa: std.mem.Allocator, root: Root, key: []const u8, value: []const u8) Error!?[]u8 {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const value_w = try sys.wide(gpa, value) orelse return error.Unexpected;
    defer gpa.free(value_w);
    const flags: Registry.REG_ROUTINE_FLAGS = .{ .RRF_RT_REG_SZ = true, .RRF_RT_REG_EXPAND_SZ = true, .RRF_NOEXPAND = true };
    var len: u32 = 0;
    if (Registry.RegGetValueW(handleOf(root), key_w, value_w, flags, null, null, &len) != .NO_ERROR) return null;
    const buf = try gpa.alloc(u16, len / 2 + 1);
    defer gpa.free(buf);
    len = @intCast(buf.len * 2);
    if (Registry.RegGetValueW(handleOf(root), key_w, value_w, flags, null, buf.ptr, &len) != .NO_ERROR) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.sliceTo(buf[0 .. len / 2], 0));
}

/// Plain, or `expand` for one holding `%VARS%`.
pub const StringKind = enum { plain, expand };

/// Sets a string value, creating `key` if needed.
pub fn setString(gpa: std.mem.Allocator, root: Root, key: []const u8, value: []const u8, data: []const u8, kind: StringKind) Error!void {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const value_w = try sys.wide(gpa, value) orelse return error.Unexpected;
    defer gpa.free(value_w);
    const data_w = try sys.wide(gpa, data) orelse return error.Unexpected;
    defer gpa.free(data_w);
    const reg_kind: Registry.REG_VALUE_TYPE = if (kind == .expand) .REG_EXPAND_SZ else .REG_SZ;
    const len: u32 = @intCast((data_w.len + 1) * 2);
    if (Registry.RegSetKeyValueW(handleOf(root), key_w, value_w, @backingInt(reg_kind), @ptrCast(data_w.ptr), len) != .NO_ERROR) return error.Unexpected;
}

/// Sets a number, creating `key` if needed.
pub fn setDword(gpa: std.mem.Allocator, root: Root, key: []const u8, value: []const u8, data: u32) Error!void {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const value_w = try sys.wide(gpa, value) orelse return error.Unexpected;
    defer gpa.free(value_w);
    var copy = data;
    if (Registry.RegSetKeyValueW(handleOf(root), key_w, value_w, @backingInt(Registry.REG_VALUE_TYPE.REG_DWORD), @ptrCast(&copy), @sizeOf(u32)) != .NO_ERROR) return error.Unexpected;
}

/// Deletes a key and everything in it, if it exists.
pub fn deleteKey(gpa: std.mem.Allocator, root: Root, key: []const u8) Error!void {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const got = Registry.RegDeleteTreeW(handleOf(root), key_w);
    if (got != .NO_ERROR and got != .ERROR_FILE_NOT_FOUND) return error.Unexpected;
}

/// Deletes a value, if it exists.
pub fn deleteValue(gpa: std.mem.Allocator, root: Root, key: []const u8, value: []const u8) Error!void {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    const value_w = try sys.wide(gpa, value) orelse return error.Unexpected;
    defer gpa.free(value_w);
    const got = Registry.RegDeleteKeyValueW(handleOf(root), key_w, value_w);
    if (got != .NO_ERROR and got != .ERROR_FILE_NOT_FOUND) return error.Unexpected;
}

/// The subkeys of `key`, or none if it's missing. Free with `freeNames`.
pub fn subkeysAlloc(gpa: std.mem.Allocator, root: Root, view: View, key: []const u8) Error![]const []const u8 {
    const key_w = try sys.wide(gpa, key) orelse return error.Unexpected;
    defer gpa.free(key_w);
    var h: Registry.HKEY = undefined;
    const access = Registry.REG_SAM_FLAGS.KEY_READ.with(.{ .KEY_WOW64_32KEY = view == .x86 });
    if (Registry.RegOpenKeyExW(handleOf(root), key_w, 0, access, &h) != .NO_ERROR) return &.{};
    defer _ = Registry.RegCloseKey(h);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var i: u32 = 0;
    while (true) : (i += 1) {
        // Key names are at most 255 characters
        var buf: [256]u16 = undefined;
        var len: u32 = buf.len;
        const got = Registry.RegEnumKeyExW(h, i, &buf[0], &len, null, null, null, null);
        if (got == .ERROR_NO_MORE_ITEMS) break;
        if (got != .NO_ERROR) return error.Unexpected;
        const name = try std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..len]);
        names.append(gpa, name) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return names.toOwnedSlice(gpa);
}

pub fn freeNames(gpa: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn handleOf(root: Root) Registry.HKEY {
    return if (root == .machine) Registry.HKEY_LOCAL_MACHINE else Registry.HKEY_CURRENT_USER;
}

const tests = struct {
    const testing = std.testing;

    /// Each architecture's tests have their own, as they run at once.
    const test_key = "Software\\Wraith\\Tests\\" ++ @tagName(@import("builtin").cpu.arch);

    test "Windows' own folder" {
        const gpa = testing.allocator;
        const root = (try stringAlloc(gpa, .machine, .native, "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", "SystemRoot")).?;
        defer gpa.free(root);
        try testing.expect(std.ascii.endsWithIgnoreCase(root, "\\Windows"));
        try testing.expectEqual(null, try stringAlloc(gpa, .machine, .native, "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", "NoSuchValue"));
        const version = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion");
        try testing.expect(dword(.machine, version, std.unicode.utf8ToUtf16LeStringLiteral("CurrentMajorVersionNumber")).? >= 10);
        try testing.expectEqual(null, dword(.machine, version, std.unicode.utf8ToUtf16LeStringLiteral("NoSuchValue")));
    }

    test "a value written, read as stored, and deleted" {
        const gpa = testing.allocator;
        const key = test_key;
        try setString(gpa, .user, key, "Example", "%SystemRoot%\\example", .expand);
        const raw = (try rawStringAlloc(gpa, .user, key, "Example")).?;
        defer gpa.free(raw);
        try testing.expectEqualStrings("%SystemRoot%\\example", raw);
        const expanded = (try stringAlloc(gpa, .user, .native, key, "Example")).?;
        defer gpa.free(expanded);
        try testing.expect(std.mem.indexOfScalar(u8, expanded, '%') == null);
        try deleteValue(gpa, .user, key, "Example");
        try deleteValue(gpa, .user, key, "Example");
        try testing.expectEqual(null, try rawStringAlloc(gpa, .user, key, "Example"));
    }

    test "a number, and a key deleted with all in it" {
        const gpa = testing.allocator;
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        try setDword(gpa, .user, test_key ++ "\\Deleted\\Inner", "Example", 7);
        try testing.expectEqual(7, dword(.user, L(test_key ++ "\\Deleted\\Inner"), L("Example")));
        try deleteKey(gpa, .user, test_key ++ "\\Deleted");
        try deleteKey(gpa, .user, test_key ++ "\\Deleted");
        try testing.expectEqual(null, dword(.user, L(test_key ++ "\\Deleted\\Inner"), L("Example")));
    }

    test "subkeys, in both views" {
        const gpa = testing.allocator;
        for ([_]View{ .native, .x86 }) |view| {
            const names = try subkeysAlloc(gpa, .machine, view, "SOFTWARE\\Microsoft");
            defer freeNames(gpa, names);
            for (names) |n| {
                if (std.ascii.eqlIgnoreCase(n, "Windows")) break;
            } else return error.TestUnexpectedResult;
        }
        try testing.expectEqual(0, (try subkeysAlloc(gpa, .user, .native, "Software\\NoSuchKeyAtAll")).len);
    }
};

test {
    _ = tests;
}
