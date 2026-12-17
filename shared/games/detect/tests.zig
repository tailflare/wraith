//! A folder of empty files for tests to detect in.

const std = @import("std");
const testing = std.testing;

pub const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,
    state: std.heap.ArenaAllocator,

    /// Ending in `\` is a folder.
    pub fn init(files: []const []const u8) !Tree {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for (files) |f| try put(tmp.dir, f, "");
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator), .state = .init(testing.allocator) };
    }

    pub fn deinit(t: *Tree) void {
        t.state.deinit();
        testing.allocator.free(t.root);
        t.tmp.cleanup();
    }

    pub fn arena(t: *Tree) std.mem.Allocator {
        return t.state.allocator();
    }

    pub fn path(t: *Tree, sub: []const u8) []const u8 {
        return std.fs.path.join(t.arena(), &.{ t.root, sub }) catch @panic("out of memory");
    }

    pub fn write(t: *Tree, sub: []const u8, data: []const u8) !void {
        try put(t.tmp.dir, sub, data);
    }

    fn put(dir: std.Io.Dir, sub: []const u8, data: []const u8) !void {
        const io = testing.io;
        if (std.mem.endsWith(u8, sub, "\\")) return dir.createDirPath(io, sub[0 .. sub.len - 1]);
        if (std.fs.path.dirname(sub)) |d| try dir.createDirPath(io, d);
        try dir.writeFile(io, .{ .sub_path = sub, .data = data });
    }
};
