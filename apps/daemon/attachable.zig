//! Finds installed games that are running, by the exes running from their folders.

const std = @import("std");
const os = @import("lib_os");
const games = @import("shared_games");
const C = @import("shared_commands").Commands;
const W = @import("wraith").Wraith;
const Image = @import("processes.zig").Image;

const Candidate = struct {
    image: *const Image,

    /// The exe is known to be the game's.
    known: bool,

    size: u64,

    fn isBetter(x: Candidate, than: Candidate) bool {
        return if (x.known != than.known) x.known else x.size > than.size;
    }
};

/// Which of `installs` are running, with the known game exe, or else the biggest. Results point into `installs` and `images`.
pub fn find(a: std.mem.Allocator, io: std.Io, installs: []const W.Install, images: []const Image) error{OutOfMemory}![]C.Attachable {
    const best = try a.alloc(?Candidate, installs.len);
    defer a.free(best);
    @memset(best, null);
    for (images) |*image| {
        const i = ownerOf(installs, image.path) orelse continue;
        const exe = installs[i].launch.gameExe.optional();
        const x: Candidate = .{ .image = image, .known = exe != null and os.path.same(exe.?, image.path), .size = sizeOf(io, image.path) };
        if (best[i] == null or x.isBetter(best[i].?)) best[i] = x;
    }
    var out: std.ArrayList(C.Attachable) = .empty;
    errdefer out.deinit(a);
    for (installs, best) |*g, b| if (b) |x| try out.append(a, .{ .id = g.id, .pid = x.image.pid, .exe = .from(x.image.path) });
    return out.toOwnedSlice(a);
}

/// The install with this exe, or else the deepest folder containing it, as they can be nested.
fn ownerOf(installs: []const W.Install, path: []const u8) ?usize {
    var found: ?usize = null;
    for (installs, 0..) |*g, i| {
        const exe = g.launch.gameExe.optional();
        if (exe) |x| if (os.path.same(x, path)) return i;
        if (games.detect.exes.isIn(g.dir.slice(), path) and (found == null or g.dir.len > installs[found.?].dir.len)) found = i;
    }
    const g = &installs[found orelse return null];
    // Its launcher, which starts the game
    if (g.launch.gameExe.optional() != null) if (games.stores.exeOf(g.launch.start)) |starts| if (os.path.same(starts, path)) return null;
    return found;
}

fn sizeOf(io: std.Io, path: []const u8) u64 {
    return (std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0).size;
}

const tests = struct {
    const testing = std.testing;

    fn installAt(id: []const u8, dir: []const u8, exe: ?[]const u8, starts: ?[]const u8) W.Install {
        var g = std.mem.zeroes(W.Install);
        g.id = .from(id);
        g.dir = .from(dir);
        g.launch = .{ .start = if (starts) |x| games.stores.startExe(x) else games.stores.start_none, .gameExe = .from(exe) };
        return g;
    }

    test "a game's running if an exe of its folder is, but for its launcher and the like" {
        const installs = [_]W.Install{
            installAt("all", "C:\\Games", null, null),
            installAt("known", "C:\\Games\\Known", "C:\\Games\\Known\\bin\\game.exe", "C:\\Games\\Known\\start.exe"),
            installAt("still", "C:\\Games\\Still", null, null),
        };
        const images = [_]Image{
            .{ .pid = 1, .path = "C:\\Games\\Known\\start.exe" },
            .{ .pid = 2, .path = "C:\\Games\\Known\\other.exe" },
            .{ .pid = 3, .path = "c:\\games\\known\\BIN\\game.exe" },
            .{ .pid = 4, .path = "C:\\Games\\Still\\UnityCrashHandler64.exe" },
            .{ .pid = 5, .path = "C:\\Elsewhere\\game.exe" },
        };
        const found = try find(testing.allocator, testing.io, &installs, &images);
        defer testing.allocator.free(found);
        try testing.expectEqual(1, found.len);
        try testing.expectEqualStrings("known", found[0].id.slice());
        try testing.expectEqual(3, found[0].pid);
    }
};

test {
    _ = tests;
}
