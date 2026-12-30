//! The folders picked from before, in a file every picker shares.

const std = @import("std");

const Memory = @This();

const Allocator = std.mem.Allocator;

/// The last folder of each tag.
last: []const Last = &.{},

/// Whatever the tag, the newest first.
recent: []const []const u8 = &.{},

pub const Last = struct { tag: []const u8, folder: []const u8 };

/// How many of `recent` are worth showing.
const most_recent = 8;

/// What's in the file at `path`, all in `a`. Empty if it's missing or damaged.
pub fn read(a: Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!Memory {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{};
    return std.json.parseFromSliceLeaky(Memory, a, text, .{ .ignore_unknown_fields = true }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else .{};
}

pub fn of(m: *const Memory, tag: []const u8) ?[]const u8 {
    for (m.last) |l| if (std.mem.eql(u8, l.tag, tag)) return l.folder;
    return null;
}

/// With `folder` as the last of `tag`, sharing the rest with `m`.
pub fn with(m: *const Memory, a: Allocator, tag: []const u8, folder: []const u8) error{OutOfMemory}!Memory {
    var last: std.ArrayList(Last) = .empty;
    try last.append(a, .{ .tag = tag, .folder = folder });
    for (m.last) |l| if (!std.mem.eql(u8, l.tag, tag)) try last.append(a, l);
    var recent: std.ArrayList([]const u8) = .empty;
    try recent.append(a, folder);
    for (m.recent) |r| if (recent.items.len < most_recent and !std.ascii.eqlIgnoreCase(r, folder)) try recent.append(a, r);
    return .{ .last = last.items, .recent = recent.items };
}

/// Saves that `folder` was the last of `tag`, and leaves the other tags as they are.
pub fn save(a: Allocator, io: std.Io, path: []const u8, tag: []const u8, folder: []const u8) !void {
    const now = try (try read(a, io, path)).with(a, tag, folder);
    const text = try std.json.Stringify.valueAlloc(a, now, .{ .whitespace = .indent_2 });
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = path, .data = text });
}

const tests = struct {
    const testing = std.testing;

    test "each tag has its last folder, and the recent ones are every tag's" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "new", "folders.json" });
        try testing.expectEqual(null, (try read(a, testing.io, path)).of("import"));
        try save(a, testing.io, path, "import", "C:\\one");
        try save(a, testing.io, path, "", "C:\\two");
        try save(a, testing.io, path, "import", "C:\\three");
        try save(a, testing.io, path, "export", "c:\\TWO");
        const m = try read(a, testing.io, path);
        try testing.expectEqualStrings("C:\\three", m.of("import").?);
        try testing.expectEqualStrings("C:\\two", m.of("").?);
        try testing.expectEqualStrings("c:\\TWO", m.of("export").?);
        try testing.expectEqual(3, m.recent.len);
        try testing.expectEqualStrings("c:\\TWO", m.recent[0]);
        try testing.expectEqualStrings("C:\\one", m.recent[2]);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "new/folders.json", .data = "{ not json" });
        try testing.expectEqual(0, (try read(a, testing.io, path)).recent.len);
    }
};

test {
    _ = tests;
}
