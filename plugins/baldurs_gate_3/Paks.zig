//! Finds which pak or loose file the game uses for a path. When several have it, like patches, the first one the game checks wins.

const std = @import("std");
const Pak = @import("Pak.zig");

const Paks = @This();

allocator: std.mem.Allocator,

/// Over the rest, as several threads read while more is listed.
lock: std.Io.Mutex = .init,
sources: std.ArrayList(Source) = .empty,

/// By `keyOf` its path.
files: std.hash_map.Auto(u64, File) = .empty,

const io = std.Io.Threaded.global_single_threaded.io();

const Source = struct {
    /// The pak, or the folder loose files are in, with a slash on its end.
    path: []const u8,
    kind: Kind,

    /// The game searches lower ones first.
    order: usize,
};

pub const Kind = enum { loose, pak, solid };

pub const File = struct {
    source: u32,

    /// For a loose file, only its size is known.
    place: Pak.Place,
};

pub fn deinit(p: *Paks) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    for (p.sources.items) |s| p.allocator.free(s.path);
    p.sources.deinit(p.allocator);
    p.files.deinit(p.allocator);
    p.sources = .empty;
    p.files = .empty;
}

/// Its number, which is the same each time, and whether it's new.
pub fn add(p: *Paks, path: []const u8, kind: Kind, order: usize) error{OutOfMemory}!struct { u32, bool } {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    for (p.sources.items, 0..) |*s, i| if (std.mem.eql(u8, s.path, path)) {
        s.order = order;
        return .{ @intCast(i), false };
    };
    try p.sources.ensureUnusedCapacity(p.allocator, 1);
    p.sources.appendAssumeCapacity(.{ .path = try p.allocator.dupe(u8, path), .kind = kind, .order = order });
    return .{ @intCast(p.sources.items.len - 1), true };
}

/// All of it's packed as one.
pub fn setSolid(p: *Paks, source: u32) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.sources.items[source].kind = .solid;
}

/// Adds the files, clearing `is_first` for ones the game finds somewhere else first.
pub fn put(p: *Paks, paths: []const []const u8, files: []const File, is_first: []bool) error{OutOfMemory}!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    try p.files.ensureUnusedCapacity(p.allocator, @intCast(paths.len));
    for (paths, files, is_first) |path, file, *is| {
        const at = p.files.getOrPutAssumeCapacity(keyOf(path));
        is.* = !at.found_existing or p.sources.items[file.source].order <= p.sources.items[at.value_ptr.source].order;
        if (is.*) at.value_ptr.* = file;
    }
}

pub const Found = struct {
    /// The pak, or the loose file itself.
    path: []const u8,
    kind: Kind,
    place: Pak.Place,
    allocator: std.mem.Allocator,

    pub fn deinit(f: Found) void {
        f.allocator.free(f.path);
    }
};

pub fn find(p: *Paks, path: []const u8) error{OutOfMemory}!?Found {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    const file = p.files.get(keyOf(path)) orelse return null;
    const s = p.sources.items[file.source];
    return .{ .path = try std.mem.concat(p.allocator, u8, &.{ s.path, if (s.kind == .loose) path else "" }), .kind = s.kind, .place = file.place, .allocator = p.allocator };
}

/// In any case, as Windows has a loose one.
fn keyOf(path: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    var buffer: [64]u8 = undefined;
    var left = path;
    while (left.len > 0) {
        const some = left[0..@min(left.len, buffer.len)];
        for (some, buffer[0..some.len]) |c, *to| to.* = std.ascii.toLower(c);
        h.update(buffer[0..some.len]);
        left = left[some.len..];
    }
    return h.final();
}

test "the one the game looks in first counts, whichever's listed first" {
    const testing = std.testing;
    const place = struct {
        fn place(size: u32) Pak.Place {
            return .{ .start = 1, .packed_size = size, .size = size, .part = 0, .packing = .none };
        }
    }.place;
    var p: Paks = .{ .allocator = testing.allocator };
    defer p.deinit();
    const old, const is_new = try p.add("Example.pak", .pak, 5);
    try testing.expect(is_new);
    var is_first: [2]bool = undefined;
    try p.put(&.{ "Public/a.lsf", "Public/b.lsf" }, &.{ .{ .source = old, .place = place(1) }, .{ .source = old, .place = place(2) } }, &is_first);
    try testing.expectEqual([2]bool{ true, true }, is_first);
    const patch, _ = try p.add("Patch.pak", .pak, 4);
    const last, _ = try p.add("Last.pak", .pak, 6);
    const loose, _ = try p.add("Data/", .loose, 0);
    try p.put(&.{"Public/A.lsf"}, &.{.{ .source = patch, .place = place(3) }}, is_first[0..1]);
    try testing.expect(is_first[0]);
    try p.put(&.{"Public/a.lsf"}, &.{.{ .source = last, .place = place(4) }}, is_first[0..1]);
    try testing.expect(!is_first[0]);
    const found = (try p.find("public/a.lsf")).?;
    defer found.deinit();
    try testing.expectEqualStrings("Patch.pak", found.path);
    try testing.expectEqual(3, found.place.size);
    try p.put(&.{"Public/b.lsf"}, &.{.{ .source = loose, .place = place(5) }}, is_first[0..1]);
    const beside = (try p.find("Public/b.lsf")).?;
    defer beside.deinit();
    try testing.expectEqualStrings("Data/Public/b.lsf", beside.path);
    try testing.expectEqual(null, try p.find("Public/c.lsf"));
    try testing.expectEqual(.{ old, false }, try p.add("Example.pak", .pak, 7));
}
