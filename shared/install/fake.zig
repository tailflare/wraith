//! For tests: releases in a folder, made as the real ones are.

const std = @import("std");
const keys = @import("keys.zig");
const packing = @import("pack.zig");
const releases = @import("releases.zig");
const Why = @import("Why.zig");

const Site = @This();

a: std.mem.Allocator,
io: std.Io,

/// With `site` and `dist` in it.
top: []const u8,

key: keys.Pair,

/// `a` is an arena.
pub fn init(a: std.mem.Allocator, io: std.Io, top: []const u8) Site {
    return .{ .a = a, .io = io, .top = top, .key = keys.generate(io) };
}

pub fn source(s: *const Site) error{OutOfMemory}!releases.Source {
    return .{ .url = try std.fs.path.join(s.a, &.{ s.top, "site" }), .key = &s.key.public };
}

/// Releases `version`, each of its files only saying that.
pub fn publish(s: *const Site, version: []const u8) !void {
    const dist = try std.fs.path.join(s.a, &.{ s.top, "dist" });
    const cwd = std.Io.Dir.cwd();
    var paths: std.ArrayList([]const u8) = .empty;
    for (packing.needed) |path| try paths.append(s.a, try std.fs.path.join(s.a, &.{ "framework", path }));
    try paths.appendSlice(s.a, &.{ "symbols/bin/wraith.pdb", "docs/index.md", "sdk/skb/Wraith.skb" });
    for (paths.items) |path| {
        const to = try std.fs.path.join(s.a, &.{ dist, path });
        try cwd.createDirPath(s.io, std.fs.path.dirname(to).?);
        try cwd.writeFile(s.io, .{ .sub_path = to, .data = version });
    }
    // A built-in plugin, and what isn't one
    for ([_][2][]const u8{ .{ "framework/bin/plugins/shell/plugin.json", "{\"id\": \"wraith.shell\", \"version\": \"0.0.0\"}" }, .{ "framework/bin/plugins/shell/sub/plugin.json", "{\"id\": \"not.one\"}" } }) |file| {
        const to = try std.fs.path.join(s.a, &.{ dist, file[0] });
        try cwd.createDirPath(s.io, std.fs.path.dirname(to).?);
        try cwd.writeFile(s.io, .{ .sub_path = to, .data = file[1] });
    }
    var why: Why = .{ .a = s.a };
    try packing.pack(s.a, s.io, dist, (try s.source()).url, version, &s.key.secret, &why);
}

/// Everyone gets `version`, as the site makes it.
pub fn makeCurrent(s: *const Site, version: []const u8) !void {
    const path = try std.fs.path.join(s.a, &.{ (try s.source()).url, releases.current_name });
    const said = try std.json.Stringify.valueAlloc(s.a, releases.Pointer{ .version = version }, .{});
    try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = said });
}
