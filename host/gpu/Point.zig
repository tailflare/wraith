//! A spot in the game's picture, and which pixel of each draw's target has it.
const math = @import("lib_math");

const Point = @This();

/// From 0 to 1, from the top left.
x: f32,

y: f32,

/// The picture's width by its height. Only what's drawn in that shape has the spot.
aspect: f32,

/// In a picture of `size`'s shape.
pub fn of(x: f32, y: f32, size: math.Size) Point {
    return .{ .x = x, .y = y, .aspect = aspectOf(size) };
}

fn aspectOf(size: math.Size) f32 {
    return @as(f32, @floatFromInt(@max(size.width, 1))) / @as(f32, @floatFromInt(@max(size.height, 1)));
}

/// Within 2%, as smaller ones are rounded.
fn isNear(x: f32, y: f32) bool {
    return @abs(x / y - 1) <= 0.02;
}

pub fn isShaped(x: math.Size, y: math.Size) bool {
    return isNear(aspectOf(x), aspectOf(y));
}

/// Where it's drawn to, as its API gives it. Vulkan's height can be negative.
pub const Viewport = struct { x: f32, y: f32, width: f32, height: f32 };

pub const Place = union(enum) {
    /// Its picture is another shape.
    unknown,

    outside,

    /// The pixel that has it.
    at: [2]u32,
};

/// Where it is in what's drawn to `view` of a target of `size`. `is_up` if its rows start at the bottom.
pub fn place(p: *const Point, view: Viewport, size: [2]u32, is_up: bool) Place {
    const height = @abs(view.height);
    if (!(view.width >= 1) or !(height >= 1)) return .unknown;
    if (!isNear(view.width / height, p.aspect)) return .unknown;
    const x = view.x + p.x * view.width;
    const y = @min(view.y, view.y + view.height) + (if (is_up) 1 - p.y else p.y) * height;
    if (!(x >= 0) or !(y >= 0) or x >= @as(f32, @floatFromInt(size[0])) or y >= @as(f32, @floatFromInt(size[1]))) return .outside;
    return .{ .at = .{ @trunc(x), @trunc(y) } };
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    test "which pixel of what's drawn has a point" {
        const p: Point = .{ .x = 0.5, .y = 0.25, .aspect = 2 };
        const size = [2]u32{ 16, 8 };
        try testing.expectEqual([2]u32{ 8, 2 }, p.place(.{ .x = 0, .y = 0, .width = 16, .height = 8 }, size, false).at);
        // From the bottom, and Vulkan's the other way up
        try testing.expectEqual([2]u32{ 8, 6 }, p.place(.{ .x = 0, .y = 0, .width = 16, .height = 8 }, size, true).at);
        try testing.expectEqual([2]u32{ 8, 2 }, p.place(.{ .x = 0, .y = 8, .width = 16, .height = -8 }, size, false).at);
        try testing.expectEqual(.outside, p.place(.{ .x = 12, .y = 0, .width = 16, .height = 8 }, size, false));
        try testing.expectEqual(.unknown, p.place(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, size, false));
    }
};

test {
    _ = tests;
}
