//! Tests plugins in Wraith's own .NET, for a game without it. A separate root, as a process can only have one.

const std = @import("std");
const testing = std.testing;
const clr = @import("lib_clr");
const fakes = @import("test_plugins");
const About = @import("About.zig");
const managed = @import("tests_managed.zig");
const Harness = @import("tests_plugins.zig").Harness;

// First, as the next one loads .NET for good
test "with no .NET in the game, one waits for it till it's turned off, and one fails" {
    try testing.expect(!clr.isRunning());
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    inline for (.{ "wait", "fail" }) |if_none| try plugins.read(testing.io, try h.folder(if_none, "example." ++ if_none, "title: \"Example\", dotnet: { x64: \"Fake.dll\", x86: \"Fake.dll\", ifNone: " ++ if_none ++ " }", null), .{});
    try plugins.read(testing.io, try h.shipped("managed", fakes.managed), .{ .source = .builtin });
    try plugins.start();
    try h.heard("Fake.dll is waiting for the game's .NET");
    try h.heard("it needs a game with .NET");
    try testing.expectEqual(.starting, plugins.named("example.wait").?.state);
    try testing.expect(plugins.set("example.wait", false));
    plugins.idle();
    try testing.expectEqual(.off, plugins.named("example.wait").?.state);
    try testing.expectEqual(null, plugins.named("example.wait").?.problem);
    try testing.expectEqual(.skipped, plugins.named("example.fail").?.state);
    try testing.expect(!clr.isRunning());
}

test "a .NET plugin runs in Wraith's .NET, which starts for it, and unloads" {
    if (fakes.dotnet.len == 0) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const about = try withDotnet(arena.allocator());
    try managed.expectDotnet(&about, "start");
}

/// What has Wraith's DLL beside the .NET the build got, in `a`.
fn withDotnet(a: std.mem.Allocator) !About {
    // `dotnet\<arch>\dotnet.exe` is beside Wraith's DLL
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, fakes.dotnet, a);
    const bin = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(exe).?).?).?;
    var about: About = try .init(a);
    about.said.runtime = .from(try std.fs.path.join(a, &.{ bin, "wraith.dll" }));
    about.said.bin = .from(bin);
    return about;
}
