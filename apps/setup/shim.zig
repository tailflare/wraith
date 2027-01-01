//! `wraith.exe` on PATH. Runs the current version's, or `--wraith`'s, with the same arguments, console and exit code.

const std = @import("std");
const os = @import("lib_os");
const current = @import("install_current");

const Console = os.sys.Win32.System.Console;

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--wraith")) {
        if (args.len == 2) {
            std.debug.print("--wraith needs a Wraith checkout or a wraith.exe.\n", .{});
            return 2;
        }
        const exe = try built(a, io, args[2]);
        std.Io.Dir.cwd().access(io, exe, .{}) catch {
            std.debug.print("{s} isn't there. Build Wraith first.\n", .{exe});
            return 1;
        };
        return run(a, io, exe, args[3..]);
    }
    const self = try os.Library.pathAlloc(null, a);
    const dir = std.fs.path.dirname(std.fs.path.dirname(self) orelse ".") orelse ".";
    const bin = try current.bin(a, io, dir) orelse {
        std.debug.print("Wraith's files aren't in {s}. Run its setup again.\n", .{dir});
        return 1;
    };
    return run(a, io, try std.fs.path.join(a, &.{ bin, "wraith.exe" }), args[1..]);
}

/// The one at `path`, or built in a checkout there.
fn built(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return path;
    dir.close(io);
    return std.fs.path.join(a, &.{ path, "zig-out", "bin", "wraith.exe" });
}

fn run(a: std.mem.Allocator, io: std.Io, exe: []const u8, args: []const [:0]const u8) !u8 {
    const argv = try a.alloc([]const u8, args.len + 1);
    argv[0] = exe;
    for (args, argv[1..]) |arg, *to| to.* = arg;
    // Ctrl+C reaches both, and the child handles it. It'd inherit a null handler and ignore it
    _ = Console.SetConsoleCtrlHandler(pressed, os.sys.of(true));
    var child = try std.process.spawn(io, .{ .argv = argv });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

/// Stops Ctrl+C and Ctrl+Break from ending this.
fn pressed(key: u32) callconv(.winapi) os.sys.Win32.Foundation.BOOL {
    return os.sys.of(key == Console.CTRL_C_EVENT or key == Console.CTRL_BREAK_EVENT);
}

const tests = struct {
    test "a checkout's own build, or an exe as it is" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        const exe = try built(a, io, ".");
        defer a.free(exe);
        try std.testing.expectEqualStrings("." ++ std.fs.path.sep_str ++ "zig-out" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "wraith.exe", exe);
        try std.testing.expectEqualStrings("nowhere/wraith.exe", try built(a, io, "nowhere/wraith.exe"));
    }
};

test {
    _ = tests;
}
