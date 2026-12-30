//! Changes to the player's Windows: `wraith` on PATH, starting the launcher at sign-in, and `.wrp` files opening in it.

const std = @import("std");
const os = @import("lib_os");

const W = os.sys.Win32.UI.WindowsAndMessaging;

pub const run_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
pub const run_value = "Wraith";

/// Where `.wrp` files are said to be a kind, and what opens it. Tests point them elsewhere.
pub const Files = struct {
    extension_key: []const u8 = "Software\\Classes\\.wrp",
    kind: []const u8 = "Wraith.Plugin",
    kind_key: []const u8 = "Software\\Classes\\Wraith.Plugin",

    /// The kind `.wrp` files have.
    fn now(f: Files, a: std.mem.Allocator) ?[]const u8 {
        return os.registry.stringAlloc(a, .user, .native, f.extension_key, "") catch null;
    }

    /// Has them open in `exe`. `a` is an arena, here and below.
    pub fn register(f: Files, a: std.mem.Allocator, exe: []const u8) error{ OutOfMemory, Unwritable }!void {
        const all = [_][2][]const u8{
            .{ f.kind_key, "Wraith plugin" },
            .{ try std.fmt.allocPrint(a, "{s}\\DefaultIcon", .{f.kind_key}), try std.fmt.allocPrint(a, "\"{s}\",0", .{exe}) },
            .{ try std.fmt.allocPrint(a, "{s}\\shell\\open\\command", .{f.kind_key}), try std.fmt.allocPrint(a, "\"{s}\" \"%1\"", .{exe}) },
            .{ f.extension_key, f.kind },
        };
        for (all) |x| os.registry.setString(a, .user, x[0], "", x[1], .plain) catch return error.Unwritable;
        os.shell.kindsChanged();
    }

    /// As `register`, unless something opens them already.
    pub fn registerFirst(f: Files, a: std.mem.Allocator, exe: []const u8) error{ OutOfMemory, Unwritable }!void {
        if (f.now(a) == null) try f.register(a, exe);
    }

    pub fn unregister(f: Files, a: std.mem.Allocator) error{Unwritable}!void {
        os.registry.deleteKey(a, .user, f.kind_key) catch return error.Unwritable;
        // Another program may have taken them over
        if (f.now(a)) |kind| if (std.mem.eql(u8, kind, f.kind)) os.registry.deleteKey(a, .user, f.extension_key) catch return error.Unwritable;
        os.shell.kindsChanged();
    }
};

/// Whether the user's PATH has `dir`.
pub fn onPath(a: std.mem.Allocator, dir: []const u8) bool {
    const now = (os.registry.rawStringAlloc(a, .user, "Environment", "Path") catch return false) orelse return false;
    var it = std.mem.tokenizeScalar(u8, now, ';');
    while (it.next()) |p| if (same(p, dir)) return true;
    return false;
}

/// `dir` put on the user's PATH, or taken off, and running programs told.
pub fn setPath(a: std.mem.Allocator, dir: []const u8, on: bool) error{ OutOfMemory, Unreadable, Unwritable }!void {
    const now = os.registry.rawStringAlloc(a, .user, "Environment", "Path") catch return error.Unreadable;
    const next = try pathWith(a, now orelse "", dir, on);
    if (now != null and std.mem.eql(u8, next, now.?)) return;
    os.registry.setString(a, .user, "Environment", "Path", next, .expand) catch return error.Unwritable;
    const what: isize = @bitCast(@intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral("Environment")));
    _ = W.SendMessageTimeoutW(W.HWND_BROADCAST, W.WM_SETTINGCHANGE, @fromBackingInt(0), @fromBackingInt(what), .{ .SMTO_ABORTIFHUNG = true }, 2000, null);
}

/// `path` without `dir`, then with it at the end if `on`.
pub fn pathWith(a: std.mem.Allocator, path: []const u8, dir: []const u8, on: bool) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, ';');
    while (it.next()) |p| {
        if (std.mem.trim(u8, p, " ").len == 0 or same(p, dir)) continue;
        if (out.items.len > 0) try out.append(a, ';');
        try out.appendSlice(a, p);
    }
    if (on) {
        if (out.items.len > 0) try out.append(a, ';');
        try out.appendSlice(a, dir);
    }
    return out.toOwnedSlice(a);
}

fn same(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, std.mem.trim(u8, x, " "), "\\/"), std.mem.trimEnd(u8, y, "\\/"));
}

/// What the Run key holds for the launcher at `exe`: it starts in the tray.
pub fn startupCommand(a: std.mem.Allocator, exe: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "\"{s}\" --tray", .{exe});
}

/// Whether the Run key holds `command`.
pub fn startsWith(a: std.mem.Allocator, command: []const u8) bool {
    const has = (os.registry.stringAlloc(a, .user, .native, run_key, run_value) catch return false) orelse return false;
    return std.ascii.eqlIgnoreCase(has, command);
}

/// `command` put in the Run key, or taken out.
pub fn setStartup(a: std.mem.Allocator, command: []const u8, on: bool) os.registry.Error!void {
    if (on) return os.registry.setString(a, .user, run_key, run_value, command, .plain);
    return os.registry.deleteValue(a, .user, run_key, run_value);
}

const tests = struct {
    test "PATH with a folder added once, or taken off" {
        const a = std.testing.allocator;
        const cases = [_]struct { path: []const u8, on: bool, want: []const u8 }{
            .{ .path = "", .on = true, .want = "C:\\Wraith\\bin" },
            .{ .path = "%SystemRoot%;C:\\Tools", .on = true, .want = "%SystemRoot%;C:\\Tools;C:\\Wraith\\bin" },
            .{ .path = "c:\\wraith\\BIN\\;C:\\Tools;;", .on = true, .want = "C:\\Tools;C:\\Wraith\\bin" },
            .{ .path = "C:\\Tools;C:\\Wraith\\bin;D:\\x", .on = false, .want = "C:\\Tools;D:\\x" },
            .{ .path = "C:\\Wraith\\bin", .on = false, .want = "" },
        };
        for (cases) |c| {
            const got = try pathWith(a, c.path, "C:\\Wraith\\bin", c.on);
            defer a.free(got);
            try std.testing.expectEqualStrings(c.want, got);
        }
    }
};

test {
    _ = tests;
}
