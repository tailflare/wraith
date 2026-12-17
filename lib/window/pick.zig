//! Windows' file and folder picker.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const Com = sys.Win32.System.Com;
const Shell = sys.Win32.UI.Shell;

/// Files it offers, like `Programs` and `*.exe`.
pub const Filter = struct {
    name: []const u8,
    spec: []const u8,
};

pub const Options = struct {
    title: []const u8,

    /// A folder, else a file.
    folder: bool = false,

    /// For a file. All files if it's empty.
    filters: []const Filter = &.{},

    /// The folder it opens in.
    start: ?[]const u8 = null,
};

/// Opens the picker over `owner` with `o`. Null if cancelled. COM must be initialised as single-threaded on this thread.
pub fn pick(gpa: std.mem.Allocator, owner: ?root.Handle, o: Options) error{OutOfMemory}!?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var clsid = Shell.CLSID_FileOpenDialog;
    var iid = Shell.IFileOpenDialog.IID;
    var raw: *anyopaque = undefined;
    if (failed(Com.CoCreateInstance(&clsid, null, .{ .CLSCTX_INPROC_SERVER = true }, &iid, &raw))) return null;
    const p: *Shell.IFileOpenDialog = @ptrCast(@alignCast(raw));
    defer _ = p.Release();
    var options: Shell.FILEOPENDIALOGOPTIONS = .{};
    _ = p.GetOptions(&options);
    options.FOS_PICKFOLDERS = o.folder;
    options.FOS_FORCEFILESYSTEM = true;
    options.FOS_FILEMUSTEXIST = !o.folder;
    _ = p.SetOptions(options);
    _ = p.SetTitle(try wide(a, o.title));
    if (!o.folder and o.filters.len > 0) {
        const specs = try a.alloc(Shell.Common.COMDLG_FILTERSPEC, o.filters.len);
        for (o.filters, specs) |f, *s| s.* = .{ .pszName = try wide(a, f.name), .pszSpec = try wide(a, f.spec) };
        _ = p.SetFileTypes(@intCast(specs.len), &specs[0]);
    }
    if (o.start) |s| folder: {
        var item_iid = Shell.IShellItem.IID;
        var item: *anyopaque = undefined;
        if (failed(Shell.SHCreateItemFromParsingName(try wide(a, s), null, &item_iid, &item))) break :folder;
        const i: *Shell.IShellItem = @ptrCast(@alignCast(item));
        defer _ = i.Release();
        _ = p.SetFolder(i);
    }
    if (failed(p.Show(owner orelse sys.none(F.HWND)))) return null;
    var result: *Shell.IShellItem = undefined;
    if (failed(p.GetResult(&result))) return null;
    defer _ = result.Release();
    var name: *u16 = undefined;
    if (failed(result.GetDisplayName(.SIGDN_FILESYSPATH, &name))) return null;
    defer Com.CoTaskMemFree(name);
    const path: [*:0]const u16 = @ptrCast(name);
    return std.unicode.utf16LeToUtf8Alloc(gpa, std.mem.sliceTo(path, 0)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn wide(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(a, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => a.dupeSentinel(u16, &.{'?'}, 0),
    };
}

fn failed(hr: F.HRESULT) bool {
    return @backingInt(hr) < 0;
}
