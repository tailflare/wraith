//! What opening each format's sounds has in common.

const std = @import("std");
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

pub fn open(o: Opener, blob: Skry.Blob, format: W.SoundFormat) Error!W.Sound {
    return o.api.audio().open(blob, format, .{}) catch |err| o.fail(if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{rt.explanation(o.api.runtime(), err)});
}

pub fn add(into: W.AssetItems, id: u64, name: []const u8, size: ?u64) void {
    into.add(&[_]W.AssetItem{.{ .id = id, .name = .from(name), .size = .none, .layers = .empty, .hasPicture = false, .hasSound = true, .fileSize = if (size) |n| .from(n) else .none }});
}

/// Its path, or empty.
pub fn pathOf(asset: *const W.Asset) []const u8 {
    for (asset.ids.slice()) |id| if (id.kind == .path) return id.text.slice();
    return "";
}

/// The file called `name` in the same folder, or null. Drop it.
pub fn beside(o: Opener, asset: *const W.Asset, name: []const u8) Error!?W.ByteReader {
    const path = pathOf(asset);
    const folder = path[0..if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0];
    const other = std.mem.concat(o.a, u8, &.{ folder, name }) catch return o.explained(error.OutOfMemory);
    defer o.a.free(other);
    const number = o.api.assets().withId(.{ .kind = .path, .scope = .empty, .text = .from(other), .value = 0 }) orelse return null;
    return o.api.assets().open(number) catch |err| if (err == error.NotFound) null else o.failed(err);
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
