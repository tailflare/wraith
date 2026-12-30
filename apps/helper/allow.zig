//! `--allow <sid> <exe>`: lets a user add files beside a game's exe. Started as administrator, by the daemon.

const std = @import("std");
const os = @import("lib_os");

pub fn run(a: std.mem.Allocator, io: std.Io, sid: []const u8, exe: []const u8) !void {
    if (!std.fs.path.isAbsolute(exe)) return error.NotAnExe;
    // Links in it are followed, so it's the folder that changes that's checked
    const path = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, a);
    if (!std.ascii.endsWithIgnoreCase(path, ".exe")) return error.NotAnExe;
    const dir = std.fs.path.dirname(path) orelse return error.NotAnExe;
    const windows = try os.path.windowsAlloc(a);
    if (os.path.same(windows, dir) or os.path.within(windows, dir)) return error.NotAGame;
    try os.access.letAdd(a, dir, sid);
}

const tests = struct {
    test run {
        const t = std.testing;
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const windows = try os.path.windowsAlloc(arena.allocator());
        const cmd = try std.fs.path.join(arena.allocator(), &.{ windows, "System32", "cmd.exe" });
        try t.expectError(error.NotAGame, run(arena.allocator(), t.io, "S-1-1-0", cmd));
        try t.expectError(error.NotAnExe, run(arena.allocator(), t.io, "S-1-1-0", "game.exe"));
    }
};

test {
    _ = tests;
}
