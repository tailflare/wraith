//! Reads and writes files by full path through `Wraith.Files`, including whole folders and zips. Needs a thread that can block and an arena.

const std = @import("std");
const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;
const Allocator = std.mem.Allocator;

pub const File = struct {
    /// Relative, with `/`.
    path: []const u8,
    data: []const u8,
};

const io = std.Io.Threaded.global_single_threaded.io();

/// Nothing's from anywhere, as each path's whole.
const from: W.FilesFrom = .data;

pub fn read(a: Allocator, f: W.Files, path: []const u8) ![]const u8 {
    const blob = try (try rt.await(io, f.read(from, .from(path)))).get();
    defer blob.owner.drop();
    return a.dupe(u8, blob.bytes.slice());
}

pub fn write(f: W.Files, path: []const u8, data: []const u8) !void {
    return (try rt.await(io, f.write(from, .from(path), .from(data)))).check();
}

/// Does nothing if it doesn't exist.
pub fn remove(f: W.Files, path: []const u8) !void {
    (try rt.await(io, f.remove(from, .from(path)))).check() catch |err| if (err != error.NotFound) return err;
}

/// `files` as Wraith takes them.
pub fn given(a: Allocator, files: []const File) ![]const W.FileData {
    const out = try a.alloc(W.FileData, files.len);
    for (files, out) |f, *to| to.* = .{ .path = .from(f.path), .data = .from(f.data) };
    return out;
}

pub fn readZip(a: Allocator, f: W.Files, path: []const u8) ![]File {
    const there = (try (try rt.await(io, f.readZip(from, .from(path)))).get()).slice();
    const out = try a.alloc(File, there.len);
    for (there, out) |x, *to| to.* = .{ .path = try a.dupe(u8, x.path.slice()), .data = try a.dupe(u8, x.data.slice()) };
    return out;
}

pub fn writeZip(a: Allocator, f: W.Files, path: []const u8, files: []const File) !void {
    return (try rt.await(io, f.writeZip(from, .from(path), .from(try given(a, files))))).check();
}

pub fn writePackage(a: Allocator, p: W.Plugins, path: []const u8, files: []const File) !void {
    return (try rt.await(io, p.writePackage(.from(path), .from(try given(a, files))))).check();
}

/// Valid until this task's next call.
pub fn version(f: W.Files, path: []const u8) !W.FileVersion {
    return (try rt.await(io, f.version(from, .from(path)))).get();
}

/// In Explorer.
pub fn show(f: W.Files, path: []const u8) !void {
    return (try rt.await(io, f.show(from, .from(path)))).check();
}

/// The files in `folder` and its subfolders, except names starting with a dot. None if it doesn't exist.
pub fn readFolder(a: Allocator, f: W.Files, folder: []const u8) ![]File {
    var out: std.ArrayList(File) = .empty;
    readInto(a, f, folder, "", &out) catch |err| if (err != error.NotFound or out.items.len > 0) return err;
    return out.items;
}

fn readInto(a: Allocator, f: W.Files, folder: []const u8, in: []const u8, out: *std.ArrayList(File)) !void {
    const listed = (try (try rt.await(io, f.list(from, .from(try std.fs.path.join(a, &.{ folder, in }))))).get()).slice();
    // The list only lasts until the next call
    const Entry = struct { path: []const u8, is_folder: bool };
    const entries = try a.alloc(Entry, listed.len);
    for (listed, entries) |*l, *e| e.* = .{ .path = try std.mem.concat(a, u8, &.{ in, if (in.len > 0) "/" else "", l.name.slice() }), .is_folder = l.isFolder };
    for (entries) |e| {
        if (std.mem.startsWith(u8, std.fs.path.basename(e.path), ".")) continue;
        if (e.is_folder) try readInto(a, f, folder, e.path, out) else try out.append(a, .{ .path = e.path, .data = try read(a, f, try std.fs.path.join(a, &.{ folder, e.path })) });
    }
}

/// Makes `folder` contain only `files`, except names starting with a dot.
pub fn writeFolder(a: Allocator, f: W.Files, folder: []const u8, files: []const File) !void {
    const there = try readFolder(a, f, folder);
    for (files) |x| try write(f, try std.fs.path.join(a, &.{ folder, x.path }), x.data);
    for (there) |t| {
        for (files) |x| {
            if (std.ascii.eqlIgnoreCase(x.path, t.path)) break;
        } else try remove(f, try std.fs.path.join(a, &.{ folder, t.path }));
    }
}
