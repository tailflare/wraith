//! The API level a plugin's built for, from the `.skb`s beside it.

const std = @import("std");
const lang = @import("skry_lang");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;

/// The folder in a plugin's with the `.skb` of each library it was built with, as `skry skb` writes it.
pub const deps = "deps";

/// The API level the plugin in `folder` was built for, or null if it doesn't say.
pub fn levelIn(temp: std.mem.Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?u32 {
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ folder, deps });
    const text = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ path, "Wraith.skb" }), a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    // Most are built with this very API
    if (std.mem.eql(u8, text, Api.wraith_skb)) return W.api_level;
    var problem: []const u8 = "";
    const unit = lang.skb.readFolder(a, a, io, cwd, path, "Wraith", &problem) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return std.math.cast(u32, levelOf(&unit));
}

/// The `api_level` the API in `u` has, 0 if it has none.
pub fn levelOf(u: *const lang.Unit) i128 {
    const id = u.find("Wraith.api_level") orelse return 0;
    return switch (u.decl(id).kind) {
        .constant => |c| switch (c.value) {
            .int => |v| v,
            else => 0,
        },
        else => 0,
    };
}

/// Makes the plugin in `folder` one built for `level`, for a test. `a` is an arena.
pub fn buildFor(a: std.mem.Allocator, io: std.Io, folder: []const u8, level: u32) !void {
    const used = try Api.librariesOf(a, try Api.read(a, a));
    const start = "const api_level: u32 = ";
    var inputs: std.ArrayList(lang.CheckInput) = .empty;
    for (used[used.len - 1].unit.files) |f| if (f.library == null) try inputs.append(a, .{
        .path = f.path,
        .source = try std.mem.replaceOwned(u8, a, f.source, std.fmt.comptimePrint("{s}{d};", .{ start, W.api_level }), try std.fmt.allocPrint(a, "{s}{d};", .{ start, level })),
    });
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const unit = try lang.check(a, inputs.items, .{ .name = "Wraith", .libraries = used[0 .. used.len - 1] }, &diagnostics);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(a, &.{ folder, deps }), .{});
    defer dir.close(io);
    for (Api.skbs) |l| try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.skb", .{l.name}), .data = l.text });
    var text: std.Io.Writer.Allocating = .init(a);
    try lang.skb.write(a, unit, &text.writer);
    try dir.writeFile(io, .{ .sub_path = "Wraith.skb", .data = text.written() });
}

const tests = struct {
    const testing = std.testing;

    test "a plugin's level is that of the API it was built with" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        try testing.expectEqual(null, try levelIn(testing.allocator, testing.io, folder));
        try buildFor(a, testing.io, folder, W.api_level - 1);
        try testing.expectEqual(W.api_level - 1, (try levelIn(testing.allocator, testing.io, folder)).?);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = deps ++ "/Wraith.skb", .data = Api.wraith_skb });
        try testing.expectEqual(W.api_level, (try levelIn(testing.allocator, testing.io, folder)).?);
    }
};

test {
    _ = tests;
}
