//! The hostfxr in a .NET's folder, as nethost's `get_hostfxr_path` finds it.

const std = @import("std");
const fxr = @import("fxr.zig");

const Allocator = std.mem.Allocator;

/// The newest `host/fxr/<version>/hostfxr.dll` in `dotnet_root`.
pub fn hostfxr(a: Allocator, io: std.Io, dotnet_root: []const u8) error{OutOfMemory}!?[]u8 {
    const fxr_dir = try std.fs.path.join(a, &.{ dotnet_root, "host", "fxr" });
    defer a.free(fxr_dir);
    var dir = std.Io.Dir.openDirAbsolute(io, fxr_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    // A parsed version points into its name
    var best: ?[]u8 = null;
    defer if (best) |b| a.free(b);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const version = std.SemanticVersion.parse(e.name) catch continue;
        if (best) |b| if (version.order(std.SemanticVersion.parse(b) catch unreachable) != .gt) continue;
        const name = try a.dupe(u8, e.name);
        if (best) |b| a.free(b);
        best = name;
    }
    const path = try std.fs.path.join(a, &.{ fxr_dir, best orelse return null, fxr.library_name });
    if (exists(io, path)) return path;
    a.free(path);
    return null;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

const tests = struct {
    test "the newest hostfxr wins, previews and all" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "8.0.11", "10.0.0-rc.2", "10.0.1", "9.0.0", "not-a-version" }) |v| {
            const sub = try std.fs.path.join(a, &.{ "host", "fxr", v });
            defer a.free(sub);
            try tmp.dir.createDirPath(io, sub);
            const file = try std.fs.path.join(a, &.{ sub, fxr.library_name });
            defer a.free(file);
            try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
        }
        const dotnet_root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(dotnet_root);
        const got = (try hostfxr(a, io, dotnet_root)).?;
        defer a.free(got);
        const want = try std.fs.path.join(a, &.{ dotnet_root, "host", "fxr", "10.0.1", fxr.library_name });
        defer a.free(want);
        try std.testing.expectEqualStrings(want, got);
    }
};

test {
    _ = tests;
}
