//! For tests of what a frame's passes leave, and which draws wrote its pixels.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("root.zig");

/// The first pixel of what `handle` had as `f`'s `pass` ended. Each copy can be had once.
pub fn left(device: anytype, copies: anytype, f: *const root.Frame, pass: usize, handle: u64) !u32 {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const number = f.copyAfter(@intCast(pass), handle) orelse return error.NotCopied;
    const copy = (copies.all.fetchRemove(number) orelse return error.NotCopied).value;
    const x = copy.it catch |err| {
        std.debug.print("pass {} wasn't copied: {}, {f}\n", .{ pass, err, copy.why });
        return err;
    };
    defer x.release();
    const got = try read(device, x);
    defer std.testing.allocator.free(got.pixels);
    return std.mem.readInt(u32, got.pixels[0..4], .little);
}

/// What's in `x`, once it's been sent.
pub fn read(device: anytype, x: *gpu.Shared) !gpu.Read {
    if (!x.isReady()) {
        const at = if (@TypeOf(device) == *gpu.vulkan.Device) try device.send(&.{}) else try device.send();
        device.shares.sent(x, at);
        const until = os.time.nanos() + 60 * std.time.ns_per_s;
        while (!x.isReady() and os.time.nanos() < until) : (os.thread.sleepMs(1)) try device.step();
    }
    var reader: gpu.d3d11.Viewer.Reader = .{};
    defer reader.deinit();
    return reader.read(std.testing.allocator, std.testing.allocator, x);
}

/// Pixels of a target 70 by 6, the last two past it.
pub const spots = [_][2]u32{ .{ 0, 0 }, .{ 39, 1 }, .{ 39, 2 }, .{ 40, 5 }, .{ 69, 5 }, .{ 70, 0 }, .{ 0, 6 } };

/// Which are written by draws of: the top two rows, the left 40 columns behind that, all in front, and all as near.
pub const wrote = [_][]const bool{
    &.{ true, true, false, false, false, false, false },
    &.{ false, false, true, false, false, false, false },
    &.{ true, true, true, true, true, false, false },
    &.{ false, false, false, false, false, false, false },
};

/// Whether each of `f`'s draws wrote each of `at`, in targets of `size`. One with none in `wanted` can't be told.
pub fn expectSpots(device: anytype, lists: *gpu.Lists, f: *const root.Frame, size: [2]u32, at: []const [2]u32, wanted: []const []const bool, entries: ?u32) !void {
    const testing = std.testing;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    if (lists.it) |x| {
        const got = try read(device, x);
        defer testing.allocator.free(got.pixels);
        try lists.give(got.pixels);
    }
    if (entries) |n| try testing.expectEqual(n, lists.words[0]);
    for (at, 0..) |p, n| {
        var its: std.DynamicBitSetUnmanaged = try .initEmpty(testing.allocator, lists.draws);
        defer its.deinit(testing.allocator);
        lists.at(.{ .width = size[0], .height = size[1], .x = p[0], .y = p[1] }, &its);
        var draw: usize = 0;
        for (f.commands.items) |*c| if (c.it.kind == .draw) {
            defer draw += 1;
            errdefer std.debug.print("draw {d} at {any}\n", .{ draw, p });
            if (wanted[draw].len == 0) {
                try testing.expectEqual(root.Frame.none, c.spots.draw);
                continue;
            }
            try testing.expectEqual(size, c.spots.size);
            try testing.expectEqual(wanted[draw][n], its.isSet(c.spots.draw));
        };
        try testing.expectEqual(wanted.len, draw);
    }
}
