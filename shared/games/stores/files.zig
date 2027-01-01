//! A missing file is null or empty, not an error.

const std = @import("std");

pub const max_file = 4 << 20;

/// How far up from an exe to look for a store's files.
pub const max_depth = 6;

pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Files in `dir` named `prefix…suffix`, sorted, as full paths.
pub fn list(arena: std.mem.Allocator, io: std.Io, dir: []const u8, prefix: []const u8, suffix: []const u8) error{OutOfMemory}![]const []const u8 {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or e.name.len < prefix.len + suffix.len) continue;
        if (!std.ascii.startsWithIgnoreCase(e.name, prefix) or !std.ascii.endsWithIgnoreCase(e.name, suffix)) continue;
        try found.append(arena, try std.fs.path.join(arena, &.{ dir, e.name }));
    }
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn subdirs(arena: std.mem.Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}![]const []const u8 {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .directory) try found.append(arena, try arena.dupe(u8, e.name));
    }
    return found.items;
}

pub fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Stores write folders with and without the trailing slash.
pub fn trimDir(dir: []const u8) []const u8 {
    return std.mem.trimEnd(u8, dir, "\\/");
}
