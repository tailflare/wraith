//! A loaded library, and its exports.

const std = @import("std");
const sys = @import("sys.zig");

const Library = @This();
const L = sys.Win32.System.LibraryLoader;

module: sys.Win32.Foundation.HMODULE,

pub const Error = error{ OutOfMemory, InvalidPath, NotLoaded };

/// Loads `path`, its own dependencies found beside it first.
pub fn open(a: std.mem.Allocator, path: []const u8) Error!Library {
    const wide = try sys.wide(a, path) orelse return error.InvalidPath;
    defer a.free(wide);
    const module = L.LoadLibraryExW(wide, sys.none(sys.Win32.Foundation.HANDLE), .{ .LOAD_WITH_ALTERED_SEARCH_PATH = true });
    if (sys.isNull(module)) return error.NotLoaded;
    return .{ .module = module };
}

/// `path` if it's loaded already, without loading it again.
pub fn loaded(a: std.mem.Allocator, path: []const u8) Error!?Library {
    const wide = try sys.wide(a, path) orelse return error.InvalidPath;
    defer a.free(wide);
    const module = L.GetModuleHandleW(wide);
    return if (sys.isNull(module)) null else .{ .module = module };
}

/// `name` if it's loaded already, held until this is closed, once it's initialized.
pub fn ready(a: std.mem.Allocator, name: []const u8) ?Library {
    const modules = @import("module.zig");
    const path = (modules.pathOf(a, modules.findBase(name) orelse return null) catch return null) orelse return null;
    defer a.free(path);
    // Loading it again waits until it's initialized
    return open(a, path) catch null;
}

/// Export `name` as `T`, a function pointer type.
pub fn find(l: Library, comptime T: type, name: [*:0]const u8) ?T {
    const address = L.GetProcAddress(l.module, name) orelse return null;
    return @ptrCast(address);
}

pub fn base(l: Library) usize {
    return @bitCast(@backingInt(l.module));
}

pub fn close(l: Library) void {
    _ = sys.Win32.Foundation.FreeLibrary(l.module);
}

/// The one holding `address`, like this code's DLL, without holding it loaded.
pub fn containing(address: *const anyopaque) ?Library {
    return at(@intFromPtr(address), L.GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT);
}

/// The one containing `address`, which stays loaded until this is closed.
pub fn hold(address: usize) ?Library {
    return at(address, 0);
}

fn at(address: usize, flags: u32) ?Library {
    var module: sys.Win32.Foundation.HMODULE = undefined;
    // It's passed as UTF-16, so even, which is in the same page
    if (!sys.ok(L.GetModuleHandleExW(L.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | flags, @ptrFromInt(address & ~@as(usize, 1)), &module))) return null;
    return .{ .module = module };
}

/// Keeps the one containing `address` loaded until the process ends.
pub fn pin(address: *const anyopaque) void {
    var module: sys.Win32.Foundation.HMODULE = undefined;
    const flags = L.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | L.GET_MODULE_HANDLE_EX_FLAG_PIN;
    _ = L.GetModuleHandleExW(flags, @ptrCast(@alignCast(address)), &module);
}

/// Its path, or the exe's for null.
pub fn pathAlloc(l: ?Library, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    return try @import("module.zig").pathOf(a, if (l) |x| x.base() else 0) orelse return error.Unexpected;
}

/// Unloads it and ends this thread, so its own code can unload it.
pub fn closeAndExitThread(l: Library, code: u32) noreturn {
    L.FreeLibraryAndExitThread(l.module, code);
    unreachable;
}

const tests = struct {
    test "kernel32's exports" {
        const k = try open(std.testing.allocator, "kernel32.dll");
        defer k.close();
        const Id = *const fn () callconv(.winapi) u32;
        try std.testing.expectEqual(std.os.windows.GetCurrentProcessId(), k.find(Id, "GetCurrentProcessId").?());
        try std.testing.expectEqual(null, k.find(Id, "NotAnExport"));
        try std.testing.expectError(error.NotLoaded, open(std.testing.allocator, "nothing-here.example.dll"));
        try std.testing.expect(try loaded(std.testing.allocator, "kernel32.dll") != null);
        try std.testing.expectEqual(null, try loaded(std.testing.allocator, "nothing-here.example.dll"));
        const held = ready(std.testing.allocator, "kernel32.dll").?;
        defer held.close();
        try std.testing.expectEqual(k.base(), held.base());
        try std.testing.expectEqual(null, ready(std.testing.allocator, "nothing-here.example.dll"));
        const ours = containing(@ptrCast(&open)).?;
        const exe = try pathAlloc(ours, std.testing.allocator);
        defer std.testing.allocator.free(exe);
        const self = try pathAlloc(null, std.testing.allocator);
        defer std.testing.allocator.free(self);
        try std.testing.expectEqualStrings(self, exe);
    }
};

test {
    _ = tests;
}
