//! What's drawn over a game's frames and in our own windows, the same for every API.

const std = @import("std");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

/// What a target's pixels are.
pub const Output = Shaders.Output;

/// A texture made by what draws it, or 0 for none.
pub const Texture = u64;

pub const Vertex = Shaders.Vertex;

pub const Index = u32;

/// `count` of its list's indices, drawn with `texture`, cut to `clip`.
pub const Command = struct {
    /// Left, top, right and bottom, as the vertices are.
    clip: [4]f32,

    texture: Texture,
    first: u32,
    count: u32,

    /// Added to each index.
    vertex: u32,

    /// Erases what's under it, so a window shows what's behind it. D3D11 only, which our windows use.
    erase: bool = false,

    /// Draws hard pixels instead of blending them. Always uses the biggest level.
    sharp: bool = false,
};

pub const List = struct { vertices: []const Vertex, indices: []const Index, commands: []const Command };

/// What to draw, and where.
pub const Frame = struct {
    lists: []const List,

    /// What the vertices are at the target's top left.
    origin: [2]f32 = .{ 0, 0 },

    /// Pixels for each one of theirs.
    scale: f32 = 1,

    /// The target's, in pixels.
    width: u32,
    height: u32,

    /// How to encode it, and the display's SDR white in nits for HDR.
    output: Output = .srgb,
    white: f32 = 80,

    pub const Count = struct { vertices: usize = 0, indices: usize = 0 };

    /// Nothing to draw, or nowhere to.
    pub fn isEmpty(f: *const Frame) bool {
        return f.width == 0 or f.height == 0 or f.count().indices == 0;
    }

    /// Its lists', together.
    pub fn count(f: *const Frame) Count {
        var n: Count = .{};
        for (f.lists) |l| {
            n.vertices += l.vertices.len;
            n.indices += l.indices.len;
        }
        return n;
    }

    /// Its lists' into two buffers with room for `count`.
    pub fn gather(f: *const Frame, vertices: [*]Vertex, indices: [*]Index) void {
        var v: usize = 0;
        for (f.lists) |l| {
            @memcpy(vertices[v..][0..l.vertices.len], l.vertices);
            v += l.vertices.len;
        }
        f.gatherIndices(indices);
    }

    pub fn gatherIndices(f: *const Frame, indices: [*]Index) void {
        var i: usize = 0;
        for (f.lists) |l| {
            @memcpy(indices[i..][0..l.indices.len], l.indices);
            i += l.indices.len;
        }
    }

    /// What its draws are from the buffers `gather` fills.
    pub fn draws(f: *const Frame) Draws {
        return .{ .frame = f };
    }

    /// For the shaders, on a target that `encodes` sRGB itself or doesn't.
    pub fn constants(f: *const Frame, encodes: bool) Shaders.Frame {
        const x = 2 * f.scale / @as(f32, @floatFromInt(f.width));
        const y = -2 * f.scale / @as(f32, @floatFromInt(f.height));
        return .{
            .scale = .{ x, y },
            .offset = .{ -1 - f.origin[0] * x, 1 - f.origin[1] * y },
            .output = if (f.output == .srgb and encodes) .linearRgb else f.output,
            .white = f.white,
            .sharp = 0,
        };
    }

    /// `clip` in the target's pixels: left, top, right and bottom. Null if nothing's left.
    fn cut(f: *const Frame, clip: [4]f32) ?[4]i32 {
        var out: [4]i32 = undefined;
        const most = [4]f32{ @floatFromInt(f.width), @floatFromInt(f.height), @floatFromInt(f.width), @floatFromInt(f.height) };
        for (&out, clip, 0..) |*o, v, i| o.* = @intFromFloat(std.math.clamp((v - f.origin[i % 2]) * f.scale, 0, most[i]));
        return if (out[2] > out[0] and out[3] > out[1]) out else null;
    }
};

/// A frame's commands that show, each where it is in every list's vertices and indices together.
pub const Draws = struct {
    frame: *const Frame,
    list: usize = 0,
    command: usize = 0,
    before: Frame.Count = .{},

    pub const Draw = struct {
        /// Left, top, right and bottom, in the target's pixels.
        cut: [4]i32,

        texture: Texture,
        first: u32,
        count: u32,
        vertex: u32,

        /// How many of its list's there are from `vertex`.
        vertices: u32,

        erase: bool,
        sharp: bool,
    };

    pub fn next(d: *Draws) ?Draw {
        while (d.list < d.frame.lists.len) {
            const l = &d.frame.lists[d.list];
            if (d.command == l.commands.len) {
                d.before.vertices += l.vertices.len;
                d.before.indices += l.indices.len;
                d.list += 1;
                d.command = 0;
                continue;
            }
            const cmd = &l.commands[d.command];
            d.command += 1;
            // Not made yet, like when its upload failed
            if (cmd.texture == 0 or cmd.count < 3) continue;
            return .{
                .cut = d.frame.cut(cmd.clip) orelse continue,
                .texture = cmd.texture,
                .first = @intCast(d.before.indices + cmd.first),
                .count = cmd.count,
                .vertex = @intCast(d.before.vertices + cmd.vertex),
                .vertices = @intCast(l.vertices.len - cmd.vertex),
                .erase = cmd.erase,
                .sharp = cmd.sharp,
            };
        }
        return null;
    }
};

/// How big to make a buffer for `want`, with space to grow.
pub fn roomFor(want: usize) usize {
    return want + want / 2 + 1024;
}

/// RGBA, 8 bits each, its rows with no gaps.
pub const Pixels = struct { width: u32, height: u32, data: [*]const u8 };

/// A part of a texture, in pixels.
pub const Region = struct { x: u32, y: u32, width: u32, height: u32 };

const tests = struct {
    test "a clip in pixels, and where a command is in every list together" {
        var f: Frame = .{ .lists = &.{}, .origin = .{ 10, 0 }, .scale = 2, .width = 100, .height = 50 };
        try std.testing.expectEqual([4]i32{ 10, 4, 60, 50 }, f.cut(.{ 15, 2, 40, 900 }).?);
        try std.testing.expectEqual(null, f.cut(.{ 70, 0, 80, 10 }));

        const corner: Vertex = .{};
        const all: [4]f32 = .{ 0, 0, 900, 900 };
        f.lists = &.{
            .{ .vertices = &@as([3]Vertex, @splat(corner)), .indices = &.{ 0, 1, 2 }, .commands = &.{.{ .clip = all, .texture = 0, .first = 0, .count = 3, .vertex = 0 }} },
            .{ .vertices = &@as([5]Vertex, @splat(corner)), .indices = &.{ 0, 1, 2, 0, 1, 2 }, .commands = &.{.{ .clip = all, .texture = 7, .first = 3, .count = 3, .vertex = 1 }} },
        };
        var draws = f.draws();
        try std.testing.expectEqual(Draws.Draw{ .cut = .{ 0, 0, 100, 50 }, .texture = 7, .first = 6, .count = 3, .vertex = 4, .vertices = 4, .erase = false, .sharp = false }, draws.next().?);
        try std.testing.expectEqual(null, draws.next());
    }
};

test {
    _ = tests;
}
