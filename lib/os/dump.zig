//! Minidumps, through System32's dbghelp.

const std = @import("std");
const sys = @import("sys.zig");
const module = @import("module.zig");
const F = sys.Win32.Foundation;
const Debug = sys.Win32.System.Diagnostics.Debug;
const FileSystem = sys.Win32.Storage.FileSystem;
const Threading = sys.Win32.System.Threading;

pub const Error = error{ Unavailable, CantOpenProcess, BadPath, CantOpenFile, DumpFailed };

/// An exception in the dumped process, which the dump stops at.
pub const At = struct {
    thread: u32,

    /// Its `EXCEPTION_POINTERS`, there.
    pointers: usize,
};

/// `pid` into `path`.
pub fn writeOf(a: std.mem.Allocator, pid: u32, path: []const u8) Error!void {
    const process = sys.opt(Threading.OpenProcess(.{ .PROCESS_QUERY_INFORMATION = true, .PROCESS_VM_READ = true }, sys.of(false), pid)) orelse return error.CantOpenProcess;
    defer _ = F.CloseHandle(process);
    return write(a, process, pid, path, null);
}

pub fn write(a: std.mem.Allocator, process: F.HANDLE, pid: u32, path: []const u8, at: ?At) Error!void {
    const base = module.systemBase("dbghelp.dll") catch return error.Unavailable;
    const dump: Debug.MiniDumpWriteDump_fn = @ptrFromInt(module.findExport(base, "MiniDumpWriteDump") orelse return error.Unavailable);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(a, path) catch return error.BadPath;
    defer a.free(wide);
    const file = FileSystem.CreateFileW(wide, @bitCast(F.GENERIC_ACCESS_RIGHTS{ .GENERIC_WRITE = true }), .{}, null, .CREATE_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = true }, sys.none(F.HANDLE));
    if (@backingInt(file) == @backingInt(F.INVALID_HANDLE_VALUE)) return error.CantOpenFile;
    defer _ = F.CloseHandle(file);
    var info: Debug.MINIDUMP_EXCEPTION_INFORMATION = if (at) |x| .{ .ThreadId = x.thread, .ExceptionPointers = @ptrFromInt(x.pointers), .ClientPointers = sys.of(true) } else .{};
    const kind: Debug.MINIDUMP_TYPE = .{ .MiniDumpWithIndirectlyReferencedMemory = true, .MiniDumpWithThreadInfo = true, .MiniDumpWithUnloadedModules = true, .MiniDumpWithProcessThreadData = true, .MiniDumpWithFullMemoryInfo = true };
    if (!sys.ok(dump(process, pid, file, kind, if (at != null) &info else null, null, null))) return error.DumpFailed;
}

const tests = struct {
    const processes = @import("process.zig");
    const pipe = @import("pipe.zig");

    test "another process" {
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(dir);
        const path = try std.fs.path.join(a, &.{ dir, "other.dmp" });
        defer a.free(path);
        const cmd = (try processes.envAlloc(a, "ComSpec")).?;
        defer a.free(cmd);
        // It says when it's running, then waits on the pipe till it's killed
        var both = try pipe.pair(a);
        defer both.ours.deinit();
        defer both.theirs.close();
        const other = try processes.spawn(a, cmd, &.{ "/c", "echo up& pause" }, .{ .detached = true, .cwd = "C:\\", .stdio = both.theirs });
        defer other.close();
        defer other.kill();
        var buf: [64]u8 = undefined;
        _ = try both.ours.read(&buf);
        try writeOf(a, other.pid, path);
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, "other.dmp", a, .unlimited);
        defer a.free(bytes);
        try std.testing.expectEqualStrings("MDMP", bytes[0..4]);
    }
};

test {
    _ = tests;
}
