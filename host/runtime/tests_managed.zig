//! Tests the managed plugin and scripts on fake Mono, fake IL2CPP and a real .NET.

const std = @import("std");
const os = @import("lib_os");
const testing = std.testing;
const io = testing.io;
const clr = @import("lib_clr");
const fakes = @import("test_plugins");
const About = @import("About.zig");
const drawing = @import("graphics/tests.zig");
const Harness = @import("tests_plugins.zig").Harness;

test "a script finds, calls, changes and hooks what's in the game's C#" {
    inline for (.{ "mono", "il2cpp" }) |runtime| inline for (.{ "lua", "js" }) |language| {
        errdefer std.debug.print("in {s}, on {s}\n", .{ language, runtime });
        const game = try os.Library.open(testing.allocator, @field(fakes, runtime));
        defer game.close();
        try expectScript(language, runtime);
        // Every thread it registered, and every object the script held, was released
        try testing.expectEqual(0, game.find(*align(1) const i32, "fake_threads").?.*);
        try testing.expectEqual(0, game.find(*align(1) const i32, "fake_held").?.*);
    };
    // Last, as it stays in the process
    if (!try startNet()) return error.SkipZigTest;
    inline for (.{ "lua", "js" }) |language| {
        errdefer std.debug.print("in {s}, on .NET\n", .{language});
        try expectScript(language, "coreclr");
    }
    // Plugins join it too
    try expectDotnet(null, "wait");
}

/// Loads and unloads a .NET plugin twice, in the running .NET or the one beside `about`'s runtime. Skipped without dotnet.
pub fn expectDotnet(about: ?*About, if_none: []const u8) !void {
    const dll = @import("test_dotnet_plugin").dll;
    if (dll.len == 0) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    h.plugins.host.about = about;
    const a = h.arena.allocator();
    const plugins = &h.plugins;

    const at = try h.folder("fake", "example.dotnet", try std.fmt.allocPrint(a,
        \\title: "Example", dotnet: {{ x64: "Fake.dll", x86: "Fake.dll", ifNone: {s} }}
    , .{if_none}), "tests/plugins/skry");
    try h.tmp.dir.writeFile(io, .{ .sub_path = "fake/Fake.dll", .data = dll });
    // An invalid DLL, which is logged
    const broken = try h.folder("broken", "example.broken", "title: \"Example\", dotnet: { x64: \"Broken.dll\", x86: \"Broken.dll\" }", null);
    try h.tmp.dir.writeFile(io, .{ .sub_path = "broken/Broken.dll", .data = "not one" });
    try plugins.read(io, at, .{});
    try plugins.read(io, broken, .{});
    try plugins.read(io, try h.shipped("managed", fakes.managed), .{ .source = .builtin });
    try plugins.start();

    const id = "example.dotnet";
    for (0..2) |time| {
        if (time == 1) {
            try testing.expect(plugins.set(id, true));
            plugins.idle();
        }
        plugins.idle();
        try testing.expectEqual(.running, plugins.named(id).?.state);
        drawing.drawFrames(&h.display.graphics);
        try drawing.drawTillHopped(&h.display.graphics, &h.log, id);
        try testing.expect(plugins.set(id, false));
        plugins.idle();
    }
    try testing.expectEqual(.skipped, plugins.named("example.broken").?.state);
    try testing.expect(std.mem.indexOf(u8, plugins.named("example.broken").?.problem.?, "Broken.dll: ") != null);
    plugins.stop();
    plugins.idle();

    const life = [_][]const u8{ "started", "can't find Example.nowhere: can't find nowhere.dll", "worked" } ++ drawing.drawn_lines ++ [_][]const u8{"stopped"};
    var heard: usize = 0;
    var entries = h.log.entries.iterator();
    while (entries.next()) |e| {
        // Its code's gone each time
        for ([_][]const u8{ "still in memory", "it leaked" }) |text| try testing.expect(std.mem.indexOf(u8, e.message, text) == null);
        if (!std.mem.eql(u8, e.scope, id)) continue;
        try testing.expectEqualStrings((life ++ life)[heard], e.message);
        heard += 1;
    }
    try testing.expectEqual(2 * life.len, heard);
}

/// Starts a .NET with the fake game in it. False if it isn't installed.
fn startNet() !bool {
    const dll = @import("test_clr_game").dll;
    if (dll.len == 0 or fakes.dotnet.len == 0) return false;
    const a = testing.allocator;
    const config = try std.Io.Dir.cwd().realPathFileAlloc(io, "plugins/managed/wraith-clr.runtimeconfig.json", a);
    defer a.free(config);
    var why: clr.Why = .init(testing.allocator);
    defer why.deinit();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, fakes.dotnet, a);
    defer a.free(exe);
    const net = clr.start(a, io, config, std.fs.path.dirname(exe).?, &why) catch |err| {
        std.debug.print(".NET didn't start: {t}, 0x{x}: {s}\n", .{ err, @as(u32, @bitCast(why.status)), why.message() });
        return err;
    };
    try net.load(dll);
    (try net.function(*const fn () callconv(.c) void, "Game.Exports, Assembly-CSharp", "Start"))();
    return true;
}

fn expectScript(comptime language: []const u8, comptime runtime: []const u8) !void {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    const cwd = std.Io.Dir.cwd();

    const file = "main." ++ language;
    const script = try h.folder("script", "example.script", try std.fmt.allocPrint(a,
        \\title: "Example", wrs: {{ "{s}" }}
    , .{file}), "tests/plugins/managed/skry");
    try cwd.copyFile("tests/plugins/managed/" ++ file, h.tmp.dir, "script/" ++ file, io, .{});
    try plugins.read(io, try h.shipped("managed", fakes.managed), .{ .source = .builtin });
    try plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
    try plugins.read(io, script, .{});
    // As it has them be, which would start the script again
    _ = h.fibers.disable();
    // Off till the script has tried without it
    try testing.expect(plugins.set("wraith.managed", false));
    try plugins.start();
    try h.heard("waiting for C#");
    try testing.expect(plugins.set("wraith.managed", true));
    try h.heard("worked on " ++ runtime);
    // Missing ones are only logged once, as there's nowhere to return an error
    try h.heard("CSharp.dance failed: NotFound: no Game.Player:Dance");
    plugins.stop();
    plugins.idle();

    var entries = h.log.entries.iterator();
    while (entries.next()) |e| try testing.expect(e.level != .err or std.mem.indexOf(u8, e.message, "can't find") != null);
}
