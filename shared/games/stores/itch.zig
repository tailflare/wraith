//! itch.io games, by butler's `.itch\receipt.json.gz`. Listing all of them needs the itch app's database, which isn't read yet.

const std = @import("std");
const stores = @import("root.zig");
const files = @import("files.zig");

pub fn discover(_: std.mem.Allocator, _: std.Io, _: stores.Places, _: *std.ArrayList(stores.Found)) stores.Error!void {}

pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, _: stores.Places) stores.Error!?stores.Found {
    var dirs = @import("lib_os").path.ancestors(exe, files.max_depth);
    while (dirs.next()) |dir| {
        const compressed = try files.read(arena, io, try std.fs.path.join(arena, &.{ dir, ".itch", "receipt.json.gz" })) orelse continue;
        const text = try gunzip(arena, compressed) orelse continue;
        const receipt = std.json.parseFromSliceLeaky(Receipt, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
        const g = receipt.game orelse continue;
        return .{ .store = .itch, .key = try std.fmt.allocPrint(arena, "{d}", .{g.id}), .name = g.title, .dir = dir };
    }
    return null;
}

const Receipt = struct {
    game: ?struct {
        id: u64,
        title: ?[]const u8 = null,
    } = null,
};

fn gunzip(arena: std.mem.Allocator, compressed: []const u8) stores.Error!?[]u8 {
    var in: std.Io.Reader = .fixed(compressed);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Decompress = .init(&in, .gzip, window);
    return gzip.reader.allocRemaining(arena, .limited(files.max_file)) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}
