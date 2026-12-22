//! Releases made, installed, replaced and refused.

const std = @import("std");
const Install = @import("Install.zig");
const Site = @import("fake.zig");
const Why = @import("Why.zig");
const keys = @import("keys.zig");
const releases = @import("releases.zig");

const testing = std.testing;

test "each release is added, used, and replaces the last" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const site: Site = .init(a, io, top);
    const source = try site.source();
    const install: Install = .{ .dir = try std.fs.path.join(a, &.{ top, "install" }) };
    var why: Why = .{ .a = a };
    try testing.expectEqual(null, try install.version(a, io));

    const Seen = struct {
        done: u64 = 0,
        total: u64 = 1,

        fn hear(ctx: ?*anyopaque, done: u64, total: u64) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.* = .{ .done = done, .total = total };
        }
    };
    for ([_][]const u8{ "1.9.0", "1.10.0", "1.11.0-alpha.1" }) |v| {
        errdefer std.debug.print("{s}\n", .{why.text});
        try site.publish(v);
        try testing.expectEqualStrings(v, try releases.find(a, io, source, .newest, &why));
        const r = try releases.release(a, io, source, v, &why);
        var seen: Seen = .{};
        try install.add(a, io, source, r, .{ .progress = .{ .ctx = &seen, .func = Seen.hear } }, &why);
        try testing.expectEqual(r.framework.size, seen.done);
        try testing.expectEqual(r.framework.size, seen.total);
        try install.use(a, io, v, &why);
        // There already, so nothing's downloaded
        try install.add(a, io, .{ .url = "nowhere" }, r, .{}, &why);
        try testing.expectEqualStrings(v, (try install.version(a, io)).?);
        const bin = (try install.bin(a, io)).?;
        try testing.expectEqualStrings(install.dir, (try Install.of(a, io, bin)).?.dir);
        for (Install.copied) |path| {
            try testing.expectEqualStrings(v, try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ install.dir, path }), a, .unlimited));
        }
        try std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ bin, "wraith-daemon.exe" }), .{});
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ bin, "wraith.pdb" }), .{}));
    }
    // Left by one that stopped half way
    try tmp.dir.createDirPath(io, "install/versions/.1.12.0.partial");
    // Someone else's
    try tmp.dir.createDirPath(io, "install/versions/mine");
    try install.clean(a, io);
    var left: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "install", "install/bin", "install/versions" }) |folder| {
        var dir = try tmp.dir.openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| try left.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, left.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    try testing.expectEqualStrings("1.11.0-alpha.1 Wraith.exe bin current.txt mine versions wraith.exe", try std.mem.join(a, " ", left.items));
    try testing.expectEqual(null, try Install.of(a, io, try std.fs.path.join(a, &.{ top, "dist", "bin" })));
}

test "a release that isn't Wraith's, or a download that isn't the release's, is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const site: Site = .init(a, io, top);
    const source = try site.source();
    const install: Install = .{ .dir = try std.fs.path.join(a, &.{ top, "install" }) };
    var why: Why = .{ .a = a };
    for ([_]releases.Which{ .current, .newest }) |w| try testing.expectError(error.Failed, releases.find(a, io, source, w, &why));
    try site.publish("2.0.0");
    // Only staged so far
    try testing.expectError(error.Failed, releases.find(a, io, source, .current, &why));
    try site.makeCurrent("2.0.0");
    try testing.expectEqualStrings("2.0.0", try releases.find(a, io, source, .current, &why));
    const other = keys.generate(io);
    try testing.expectError(error.Failed, releases.release(a, io, .{ .url = source.url, .key = &other.public }, "2.0.0", &why));
    try testing.expectError(error.Failed, releases.release(a, io, source, "9.9.9", &why));

    const r = try releases.release(a, io, source, "2.0.0", &why);
    try testing.expectEqual(1, r.builtins.len);
    try testing.expectEqualStrings("wraith.shell", r.builtins[0]);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ source.url, "2.0.0", "plugins", "wraith.shell.json" }), a, .unlimited);
    try testing.expectEqualStrings("{\"id\": \"wraith.shell\", \"version\": \"0.0.0\"}", manifest);
    for ([_]releases.File{
        .{ .name = r.framework.name, .sha256 = "00", .size = r.framework.size },
        .{ .name = r.framework.name, .sha256 = r.framework.sha256, .size = r.framework.size - 1 },
        .{ .name = "gone.zip", .sha256 = r.framework.sha256, .size = r.framework.size },
    }) |wrong| {
        try testing.expectError(error.Failed, install.add(a, io, source, .{ .version = "2.0.0", .framework = wrong, .symbols = r.symbols, .docs = r.docs, .sdk = r.sdk, .builtins = r.builtins, .apiLevel = r.apiLevel }, .{}, &why));
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "install/versions/2.0.0", .{}));
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "install/versions/.2.0.0.zip", .{}));
    }
}
