const std = @import("std");
const sys = @import("sys.zig");

const Library = @This();
const L = sys.Win32.System.LibraryLoader;

module: sys.Win32.Foundation.HMODULE,

pub const Error = error{ OutOfMemory, InvalidPath, NotLoaded };

/// Finds its dependencies beside it first.
pub fn open(a: std.mem.Allocator, path: []const u8) Error!Library {
    const wide = try sys.wide(a, path) orelse return error.InvalidPath;
    defer a.free(wide);
    const module = L.LoadLibraryExW(wide, sys.none(sys.Win32.Foundation.HANDLE), .{ .LOAD_WITH_ALTERED_SEARCH_PATH = true });
    if (sys.isNull(module)) return error.NotLoaded;
    return .{ .module = module };
}

/// Only if it's already loaded.
pub fn loaded(a: std.mem.Allocator, path: []const u8) Error!?Library {
    const wide = try sys.wide(a, path) orelse return error.InvalidPath;
    defer a.free(wide);
    const module = L.GetModuleHandleW(wide);
    return if (sys.isNull(module)) null else .{ .module = module };
}

/// Only if it's already loaded. Waits until it's initialized, and holds it until closed.
pub fn ready(a: std.mem.Allocator, name: []const u8) ?Library {
    const modules = @import("module.zig");
    const path = (modules.pathOf(a, modules.findBase(name) orelse return null) catch return null) orelse return null;
    defer a.free(path);
    // Loading it again waits until it's initialized
    return open(a, path) catch null;
}

/// `T` is a function pointer type.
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

/// The library containing `address`, without holding it.
pub fn containing(address: *const anyopaque) ?Library {
    return at(@intFromPtr(address), L.GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT);
}

/// Holds it until closed.
pub fn hold(address: usize) ?Library {
    return at(address, 0);
}

fn at(address: usize, flags: u32) ?Library {
    var module: sys.Win32.Foundation.HMODULE = undefined;
    // Passed as a UTF-16 pointer, so made even, in the same page
    if (!sys.ok(L.GetModuleHandleExW(L.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | flags, @ptrFromInt(address & ~@as(usize, 1)), &module))) return null;
    return .{ .module = module };
}

/// Until the process ends.
pub fn pin(address: *const anyopaque) void {
    var module: sys.Win32.Foundation.HMODULE = undefined;
    const flags = L.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | L.GET_MODULE_HANDLE_EX_FLAG_PIN;
    _ = L.GetModuleHandleExW(flags, @ptrCast(@alignCast(address)), &module);
}

/// The exe's if null.
pub fn pathAlloc(l: ?Library, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    return try @import("module.zig").pathOf(a, if (l) |x| x.base() else 0) orelse return error.Unexpected;
}

/// Lets a library unload itself.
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
