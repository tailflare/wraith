//! Games added by hand, by exe, saved as ZON.

const std = @import("std");
const os = @import("lib_os");
const files = @import("files.zig");

const Saved = struct {
    exes: []const []const u8 = &.{},
};

/// Empty if the file is missing or broken.
pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}![]const []const u8 {
    const text = try files.read(arena, io, path) orelse return &.{};
    const source = try arena.dupeSentinel(u8, text, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const saved = std.zon.parse.fromSlice(Saved, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diagnostics, .ignore_unknown_fields = true }) catch return &.{};
    return saved.exes;
}

/// Nothing if it's there already.
pub fn add(arena: std.mem.Allocator, io: std.Io, path: []const u8, exe: []const u8) error{ OutOfMemory, Unexpected }!void {
    const exes = try read(arena, io, path);
    for (exes) |e| {
        if (os.path.same(e, exe)) return;
    }
    try write(arena, io, path, try std.mem.concat(arena, []const u8, &.{ exes, &.{exe} }));
}

pub fn write(arena: std.mem.Allocator, io: std.Io, path: []const u8, exes: []const []const u8) error{ OutOfMemory, Unexpected }!void {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.zon.stringify.serialize(Saved{ .exes = exes }, .{}, &out.writer) catch return error.OutOfMemory;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch return error.Unexpected;
    cwd.writeFile(io, .{ .sub_path = path, .data = out.written() }) catch return error.Unexpected;
}

test "add, once, then write fewer" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "settings", "games.zon" });

    try testing.expectEqual(0, (try read(a, testing.io, path)).len);
    try add(a, testing.io, path, "C:\\Games\\Kai\\kai.exe");
    try add(a, testing.io, path, "c:/games/kai/KAI.exe");
    try add(a, testing.io, path, "D:\\Other\\other.exe");
    try testing.expectEqual(2, (try read(a, testing.io, path)).len);
    try write(a, testing.io, path, &.{"C:\\Games\\Kai\\kai.exe"});
    try testing.expectEqualStrings("C:\\Games\\Kai\\kai.exe", (try read(a, testing.io, path))[0]);
}
