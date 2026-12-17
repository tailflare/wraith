//! `wraith.exe` in an install's `bin`, the folder on PATH: runs the current version's `wraith.exe` with the same arguments and console, and exits as it does.

const std = @import("std");
const os = @import("lib_os");
const current = @import("install_current");

const Console = os.sys.Win32.System.Console;

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const self = try os.Library.pathAlloc(null, a);
    const dir = std.fs.path.dirname(std.fs.path.dirname(self) orelse ".") orelse ".";
    const bin = try current.bin(a, io, dir) orelse {
        std.debug.print("Wraith's files aren't in {s}. Run its setup again.\n", .{dir});
        return 1;
    };
    const args = try init.minimal.args.toSlice(a);
    const argv = try a.alloc([]const u8, args.len);
    argv[0] = try std.fs.path.join(a, &.{ bin, "wraith.exe" });
    for (args[1..], argv[1..]) |arg, *to| to.* = arg;
    // Ctrl+C reaches both, and the real one decides what it means
    _ = Console.SetConsoleCtrlHandler(null, os.sys.of(true));
    var child = try std.process.spawn(io, .{ .argv = argv });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}
