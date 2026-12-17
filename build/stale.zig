//! Deletes every `.skry` in the first argument's folder except the ones in the rest, to clean up old installs.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var dir = std.Io.Dir.cwd().openDir(init.io, args[1], .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) {} else err;
    defer dir.close(init.io);
    var gone: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(a);
    while (try walker.next(init.io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".skry")) continue;
        const path = try a.dupe(u8, e.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        for (args[2..]) |there| {
            if (std.mem.eql(u8, path, there)) break;
        } else try gone.append(a, path);
    }
    for (gone.items) |path| try dir.deleteFile(init.io, path);
}
