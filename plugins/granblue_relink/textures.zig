//! The textures the game loads whole, each a `wtb`, whether it's named `.wtb` or `.texture`.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Assets = @import("Assets.zig");
const memory = @import("memory.zig");
const W = @import("wraith").Wraith;

/// For finished work, or on a thread that can block.
const io = std.Io.Threaded.global_single_threaded.io();

/// For `Assets.handle`. A `wtb` has tables of DDS textures. Every one seen so far has a single texture.
pub fn open(asset: W.Asset, _: u64, _: u32) Assets.ReadError!W.Image {
    const len = std.math.cast(usize, asset.size.get() orelse return rt.explain(Assets.runtime, error.Unsupported, "unknown size", .{})) orelse return Assets.noMemory();
    const bytes = memory.allocator.alloc(u8, len) catch return Assets.noMemory();
    defer memory.allocator.free(bytes);
    const there = bytes[0..@intCast(try Assets.readOne(asset.ids, 0, .from(bytes)))];
    const dds = textureIn(there) orelse return rt.explain(Assets.runtime, error.Failed, "not a valid wtb", .{});
    const decoded = rt.await(io, Assets.images.decode(.from(dds), .from(null))) catch return error.Failed;
    return decoded.get() catch |err| rt.explain(Assets.runtime, if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{rt.explanation(Assets.runtime, err)});
}

/// The first texture in a `wtb`, or null if it isn't one.
fn textureIn(wtb: []const u8) ?[]const u8 {
    if (wtb.len < 0x14 or !std.mem.startsWith(u8, wtb, "WTB\x00") or wordAt(wtb, 8).? == 0) return null;
    const from = wordAt(wtb, wordAt(wtb, 0x0C).?) orelse return null;
    const len = wordAt(wtb, wordAt(wtb, 0x10).?) orelse return null;
    if (from > wtb.len or len > wtb.len - from) return null;
    return wtb[from..][0..len];
}

fn wordAt(bytes: []const u8, at: usize) ?u32 {
    if (at > bytes.len or bytes.len - at < 4) return null;
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

test textureIn {
    var bytes: [0x68]u8 = @splat(0);
    @memcpy(bytes[0..4], "WTB\x00");
    for ([_][2]u32{ .{ 4, 3 }, .{ 8, 1 }, .{ 0x0C, 0x20 }, .{ 0x10, 0x40 }, .{ 0x20, 0x60 }, .{ 0x40, 4 } }) |word| std.mem.writeInt(u32, bytes[word[0]..][0..4], word[1], .little);
    @memcpy(bytes[0x60..0x64], "DDS ");
    try std.testing.expectEqualStrings("DDS ", textureIn(&bytes).?);
    // Truncated, with no texture in it
    try std.testing.expectEqual(null, textureIn(bytes[0..0x62]));
    try std.testing.expectEqual(null, textureIn(bytes[0..0x30]));
    bytes[8] = 0;
    try std.testing.expectEqual(null, textureIn(&bytes));
}
