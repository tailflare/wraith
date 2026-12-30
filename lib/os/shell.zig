//! Explorer's side of things: shortcuts and the user's folders.

const std = @import("std");
const sys = @import("sys.zig");
const com = @import("com.zig");
const Shell = sys.Win32.UI.Shell;
const Com = sys.Win32.System.Com;

/// One of the user's folders, wherever they've moved it.
pub const Folder = enum { desktop, documents, downloads, pictures, start_menu };

/// Null if they have none.
pub fn folderAlloc(gpa: std.mem.Allocator, folder: Folder) error{OutOfMemory}!?[]u8 {
    var id = switch (folder) {
        .desktop => Shell.FOLDERID_Desktop,
        .documents => Shell.FOLDERID_Documents,
        .downloads => Shell.FOLDERID_Downloads,
        .pictures => Shell.FOLDERID_Pictures,
        .start_menu => Shell.FOLDERID_Programs,
    };
    var text: *u16 = undefined;
    if (!com.ok(Shell.SHGetKnownFolderPath(&id, 0, sys.none(sys.Win32.Foundation.HANDLE), &text))) return null;
    defer Com.CoTaskMemFree(text);
    const chars: [*:0]u16 = @ptrCast(text);
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(chars));
}

/// Tells Explorer that what opens a kind of file changed.
pub fn kindsChanged() void {
    const what: Shell.SHCNE_ID = .{ .SHCNE_ASSOCCHANGED = true };
    Shell.SHChangeNotify(@bitCast(what), .{}, null, null);
}

/// Makes a `.lnk` at `path` to the exe `target`, with its icon, replacing any there. COM must be initialised on this thread.
pub fn shortcut(gpa: std.mem.Allocator, path: []const u8, target: []const u8, description: []const u8) error{ OutOfMemory, Unexpected }!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var class = Shell.CLSID_ShellLink;
    var made: *anyopaque = undefined;
    if (!com.ok(Com.CoCreateInstance(&class, null, .{ .CLSCTX_INPROC_SERVER = true }, @constCast(&Shell.IShellLinkW.IID), &made))) return error.Unexpected;
    defer com.release(made);
    const link: *Shell.IShellLinkW = @ptrCast(@alignCast(made));
    const exe = try sys.wide(a, target) orelse return error.Unexpected;
    if (!com.ok(link.SetPath(exe))) return error.Unexpected;
    _ = link.SetDescription(try sys.wide(a, description) orelse return error.Unexpected);
    _ = link.SetWorkingDirectory(try sys.wide(a, std.fs.path.dirname(target) orelse ".") orelse return error.Unexpected);
    _ = link.SetIconLocation(exe, 0);
    const file = com.query(Com.IPersistFile, made) orelse return error.Unexpected;
    defer com.release(file);
    if (!com.ok(file.Save(try sys.wide(a, path) orelse return error.Unexpected, sys.of(true)))) return error.Unexpected;
}

const tests = struct {
    const testing = std.testing;

    test "a shortcut to an exe" {
        _ = Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true }));
        defer Com.CoUninitialize();
        const a = testing.allocator;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        defer a.free(dir);
        const path = try std.fs.path.join(a, &.{ dir, "Example.lnk" });
        defer a.free(path);
        const self = try @import("Library.zig").pathAlloc(null, a);
        defer a.free(self);
        try shortcut(a, path, self, "An example");
        try testing.expect((try tmp.dir.statFile(testing.io, "Example.lnk", .{})).size > 0);
    }

    test "the user's folders" {
        for (std.enums.values(Folder)) |folder| {
            const path = (try folderAlloc(testing.allocator, folder)) orelse return error.TestUnexpectedResult;
            defer testing.allocator.free(path);
            try testing.expect(std.fs.path.isAbsolute(path));
        }
    }
};

test {
    _ = tests;
}
