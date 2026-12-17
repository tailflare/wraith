//! One folder's entries, listed once, for every check to read. Unreadable is empty.

const std = @import("std");

const Folder = @This();

pub const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

/// More than this and it's not a game's.
pub const max_entries = 4096;

path: []const u8,
entries: []const Entry,

/// In `arena`, like everything it gives.
pub fn list(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!Folder {
    var out: std.ArrayList(Entry) = .empty;
    var opened = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return .{ .path = path, .entries = &.{} };
    defer opened.close(io);
    var it = opened.iterate();
    while (out.items.len < max_entries) {
        const e = (it.next(io) catch break) orelse break;
        try out.append(arena, .{ .name = try arena.dupe(u8, e.name), .kind = e.kind });
    }
    return .{ .path = path, .entries = out.items };
}

/// Its name as listed.
pub fn file(f: Folder, name: []const u8) ?[]const u8 {
    for (f.entries) |e| {
        if (e.kind != .directory and std.ascii.eqlIgnoreCase(e.name, name)) return e.name;
    }
    return null;
}

pub fn dir(f: Folder, name: []const u8) ?[]const u8 {
    for (f.entries) |e| {
        if (e.kind == .directory and std.ascii.eqlIgnoreCase(e.name, name)) return e.name;
    }
    return null;
}

/// A file named `prefix…suffix`.
pub fn affix(f: Folder, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    for (f.entries) |e| {
        if (e.kind != .directory and e.name.len >= prefix.len + suffix.len and
            std.ascii.startsWithIgnoreCase(e.name, prefix) and std.ascii.endsWithIgnoreCase(e.name, suffix)) return e.name;
    }
    return null;
}

/// `sub_path` is there below it. Its first folder must be listed, so most checks don't touch the disk.
pub fn has(f: Folder, arena: std.mem.Allocator, io: std.Io, sub_path: []const u8) error{OutOfMemory}!bool {
    const first = sub_path[0 .. std.mem.indexOfAny(u8, sub_path, "\\/") orelse sub_path.len];
    if (f.dir(first) == null) return false;
    const full = try std.fs.path.join(arena, &.{ f.path, sub_path });
    std.Io.Dir.cwd().access(io, full, .{}) catch return false;
    return true;
}

/// A sub folder's listing.
pub fn sub(f: Folder, arena: std.mem.Allocator, io: std.Io, name: []const u8) error{OutOfMemory}!Folder {
    return list(arena, io, try std.fs.path.join(arena, &.{ f.path, name }));
}

/// Windows' own programs have thousands of files, and are never games.
pub fn isWindows(path: []const u8) bool {
    return path.len > 2 and std.ascii.startsWithIgnoreCase(path[1..], ":\\windows\\");
}

/// Installers and redistributables, which hold nothing of the game's.
pub fn isRedist(name: []const u8) bool {
    for (@import("rules.zig").redist_folders) |r| {
        if (std.ascii.eqlIgnoreCase(name, r)) return true;
    }
    return false;
}
