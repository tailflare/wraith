//! What opening each format's sounds has in common.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const reading = @import("reading.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Opener = @This();

a: std.mem.Allocator,
api: W.Api,

pub const Error = W.AssetError.Error;

pub fn handle(o: Opener, ending: []const u8, with: W.AssetHandler) Skry.Owned {
    return o.api.assets().handle(&[_]W.AssetType{.{ .name = .from(ending), .label = .from("Sounds"), .icon = .from("volume-2") }}, with);
}

/// All of `data`. Drop its owner.
pub fn readAll(o: Opener, data: W.ByteReader) Error!Skry.Blob {
    return o.api.bytes().readAll(data) catch |err| o.failed(err);
}

pub fn open(o: Opener, blob: Skry.Blob, format: W.SoundFormat, options: W.SoundOptions) Error!W.Sound {
    return o.api.audio().open(blob, format, options) catch |err| o.fail(if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{rt.explanation(o.api.runtime(), err)});
}

pub fn add(into: W.AssetItems, id: u64, name: []const u8, size: ?u64) void {
    into.add(&[_]W.AssetItem{.{ .id = id, .name = .from(name), .size = .none, .layers = .empty, .hasPicture = false, .hasSound = true, .fileSize = if (size) |n| .from(n) else .none }});
}

/// Its path, or empty.
pub fn pathOf(asset: *const W.Asset) []const u8 {
    for (asset.ids.slice()) |id| if (id.kind == .path) return id.text.slice();
    return "";
}

/// The file called `name` in the same folder, or else in the most alike, as each language has its own. Null if there's none. Drop it.
pub fn beside(o: Opener, asset: *const W.Asset, name: []const u8) Error!?W.ByteReader {
    const path = pathOf(asset);
    const folder = path[0..if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0];
    const other = std.mem.concat(o.a, u8, &.{ folder, name }) catch return o.explained(error.OutOfMemory);
    defer o.a.free(other);
    const number = o.api.assets().withId(.{ .kind = .path, .scope = .empty, .text = .from(other), .value = 0 }) orelse
        try o.elsewhere(path, name) orelse return null;
    return o.api.assets().open(number) catch |err| if (err == error.NotFound) null else o.failed(err);
}

fn elsewhere(o: Opener, near: []const u8, name: []const u8) Error!?u32 {
    const found = rt.await(builtin.io, o.api.assets().find(.{ .folder = .empty, .text = .from(name), .without = .empty })) catch return o.fail(error.Failed, "the search for {s} was cancelled", .{name});
    var best: ?u32 = null;
    var most: usize = 0;
    // Only there till the next call
    const numbers = o.a.dupe(u32, found) catch return o.explained(error.OutOfMemory);
    defer o.a.free(numbers);
    for (o.api.assets().get(numbers)) |*x| {
        const path = pathOf(x);
        if (!x.isReadable or !std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(path), name)) continue;
        const shared = foldersShared(path, near);
        if (best != null and shared <= most) continue;
        best = x.number;
        most = shared;
    }
    return best;
}

/// How many of `x`'s folders `y` has too.
pub fn foldersShared(x: []const u8, y: []const u8) usize {
    var count: usize = 0;
    var in_x = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(x) orelse "", '/');
    while (in_x.next()) |folder| {
        var in_y = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(y) orelse "", '/');
        while (in_y.next()) |other| if (std.ascii.eqlIgnoreCase(folder, other)) {
            count += 1;
            break;
        };
    }
    return count;
}

/// Gives `err` back after saying why.
pub fn fail(o: Opener, err: Error, comptime fmt: []const u8, args: anytype) Error {
    return rt.explain(o.api.runtime(), err, fmt, args);
}

/// Passes on why a call failed with `err`.
pub fn failed(o: Opener, err: anytype) Error {
    return o.fail(error.Failed, "{s}", .{rt.explanation(o.api.runtime(), err)});
}

pub fn explained(o: Opener, err: reading.Error) Error {
    return switch (err) {
        error.OutOfMemory => o.fail(error.Failed, "out of memory", .{}),
        error.Unreadable => o.fail(error.Unsupported, "it's damaged, or not a kind of file that's known", .{}),
        error.Failed => o.fail(error.Failed, "it can't be read", .{}),
    };
}
