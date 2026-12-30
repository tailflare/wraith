//! This user's daemon: its pipe, and reaching it.

const std = @import("std");
const os = @import("lib_os");
const build_info = @import("build_info");

/// The daemon's pipe name, `wraith-dev-<SID>` or `wraith-release-<SID>`, so dev builds never reach the installed daemon.
pub fn pipeName(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    const sid = try os.user.sidAlloc(gpa);
    defer gpa.free(sid);
    return std.fmt.allocPrint(gpa, "wraith-{s}-{s}", .{ if (build_info.release) "release" else "dev", sid });
}

/// To this user's daemon if it's running.
pub fn find(gpa: std.mem.Allocator) !?os.pipe.Connection {
    const name = try pipeName(gpa);
    defer gpa.free(name);
    return os.pipe.connect(gpa, name, 2000) catch |err| if (err == error.NotFound) null else err;
}

/// To this user's daemon, starting it from beside this code's exe or DLL first if it isn't running.
pub fn connect(gpa: std.mem.Allocator) !os.pipe.Connection {
    if (try find(gpa)) |c| return c;
    const name = try pipeName(gpa);
    defer gpa.free(name);
    const self = try os.Library.pathAlloc(os.Library.containing(@ptrCast(&connect)), gpa);
    defer gpa.free(self);
    const exe = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(self) orelse ".", "wraith-daemon.exe" });
    defer gpa.free(exe);
    const started = try os.process.spawn(gpa, exe, &.{}, .{ .detached = true });
    started.close();
    // Ready once its pipe is there
    for (0..250) |_| {
        if (os.pipe.connect(gpa, name, 2000)) |c| return c else |err| if (err != error.NotFound) return err;
        os.thread.sleepMs(20);
    }
    return error.TimedOut;
}

const tests = struct {
    test "the daemon's pipe is this user's" {
        const name = try pipeName(std.testing.allocator);
        defer std.testing.allocator.free(name);
        try std.testing.expect(std.mem.startsWith(u8, name, "wraith-dev-S-1-"));
    }
};

test {
    _ = tests;
}
