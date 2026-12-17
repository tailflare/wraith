//! Draws triangles and textures with each graphics API, one file per API. `Guest` draws on a game's frames.
//! Our own windows always use D3D11's `Screen`. All drawing goes through here.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

pub const d3d8 = @import("d3d8.zig");
pub const d3d9 = @import("d3d9.zig");
pub const d3d10 = @import("d3d10.zig");
pub const d3d11 = @import("d3d11.zig");
pub const d3d12 = @import("d3d12.zig");
pub const opengl = @import("opengl.zig");
pub const vulkan = @import("vulkan.zig");
pub const Image = @import("Image.zig");
pub const Live = @import("Live.zig");
pub const Desktop = @import("Desktop.zig");

const x86 = builtin.cpu.arch == .x86;

/// What pixels are, as all of Windows numbers them.
pub const Format = os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;

pub const Error = error{
    Failed,

    /// The GPU is gone or its driver restarted. Remake everything on a new device.
    DeviceLost,
    OutOfMemory,
};

/// What a target's pixels are.
pub const Output = Shaders.Output;

/// A texture made by a `Drawer`, or 0 for none.
pub const Texture = u64;

pub const Vertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,

    /// Red lowest, alpha highest, as sRGB.
    color: u32,
};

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

    /// Erases what's under it instead of drawing, so a window shows what's behind it. D3D11 only, which is what our windows use.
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

    /// `clip` in the target's pixels: left, top, right and bottom, or null if nothing's left of it.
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

/// Takes over the semaphores a Vulkan present waits on. It waits on `signal` instead, and we wait on the returned ones. Null outside a present or if nothing waits on `signal`. 0 only asks.
pub const Chain = struct { ctx: *anyopaque, pass: *const fn (ctx: *anyopaque, signal: u64) ?[]const u64 };

/// Draws on someone else's swap chain, like a game's, right before each present, then restores their state. On their render thread.
pub const Guest = union(enum) {
    /// Windows only has it for x86
    d3d8: if (x86) d3d8.Guest else noreturn,

    d3d9: d3d9.Guest,
    d3d10: d3d10.Guest,
    d3d11: d3d11.Guest,
    d3d12: d3d12.Guest,
    opengl: opengl.Guest,
    vulkan: vulkan.Guest,

    /// `on` is a union of each API's handles, named as `Guest`'s are.
    pub fn init(a: std.mem.Allocator, on: anytype, chain: Chain) Error!Guest {
        return switch (on) {
            .d3d8 => |handles| if (x86) .{ .d3d8 = try .init(a, handles) } else error.Failed,
            .vulkan => |handles| .{ .vulkan = try .init(a, handles, chain) },
            inline else => |handles, api| @unionInit(Guest, @tagName(api), try .init(a, handles)),
        };
    }

    /// After its textures are destroyed.
    pub fn deinit(g: *Guest) void {
        switch (g.*) {
            inline else => |*device| device.deinit(),
        }
        g.* = undefined;
    }

    /// Of its buffers, before they're resized.
    pub fn letGo(g: *Guest) void {
        switch (g.*) {
            inline else => |*device| device.letGo(),
        }
    }

    /// Starts at full size, then halves it until it's close to the drawn size.
    pub fn create(g: *Guest, levels: []const Pixels) Error!Texture {
        return switch (g.*) {
            inline else => |*device| device.create(levels),
        };
    }

    /// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
    pub fn update(g: *Guest, texture: Texture, at: Region, pixels: [*]const u8, pitch: u32) Error!void {
        return switch (g.*) {
            inline else => |*device| device.update(texture, at, pixels, pitch),
        };
    }

    pub fn destroy(g: *Guest, texture: Texture) void {
        if (texture != 0) switch (g.*) {
            inline else => |*device| device.destroy(texture),
        };
    }

    /// Draws over the frame about to be shown. `on` is this frame's state.
    pub fn draw(g: *Guest, on: anytype, f: Frame) Error!void {
        if (f.isEmpty()) return;
        switch (on) {
            .d3d8 => |handles| if (x86 and g.* == .d3d8) try g.d3d8.draw(handles, f),
            inline else => |handles, api| if (g.* == @field(std.meta.Tag(Guest), @tagName(api))) try @field(g, @tagName(api)).draw(handles, f),
        }
    }
};

/// Someone else's frame, for reading back.
pub const Captured = struct {
    width: u32,
    height: u32,

    /// 8 bits each or 10 for colours, or halves or whole floats.
    format: Format,

    /// From the top left with no gaps. Opaque, as a frame is whatever's left in its alpha.
    pixels: []u8,

    /// Rows `pitch` bytes apart, which go up from the last if `up`.
    pub fn copy(a: std.mem.Allocator, from: [*]const u8, pitch: usize, width: u32, height: u32, format: Format, up: bool) CaptureError!Captured {
        const row = @as(usize, width) * (bytesOf(format) orelse return error.Unsupported);
        const out = try a.alloc(u8, row * height);
        for (0..height) |y| @memcpy(out[y * row ..][0..row], from[(if (up) height - 1 - y else y) * pitch ..][0..row]);
        const c: Captured = .{ .width = width, .height = height, .format = format, .pixels = out };
        c.makeOpaque();
        return c;
    }

    /// What a pixel takes, or null for what a frame's never read back as.
    pub fn bytesOf(format: Format) ?u32 {
        return switch (format) {
            .DXGI_FORMAT_R8G8B8A8_UNORM, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, .DXGI_FORMAT_B8G8R8A8_UNORM, .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB, .DXGI_FORMAT_R10G10B10A2_UNORM => 4,
            .DXGI_FORMAT_R16G16B16A16_FLOAT => 8,
            .DXGI_FORMAT_R32G32B32A32_FLOAT => 16,
            else => null,
        };
    }

    fn makeOpaque(c: Captured) void {
        switch (c.format) {
            .DXGI_FORMAT_R16G16B16A16_FLOAT => for (std.mem.bytesAsSlice([4]f16, c.pixels)) |*p| {
                p[3] = 1;
            },
            .DXGI_FORMAT_R32G32B32A32_FLOAT => for (std.mem.bytesAsSlice([4]f32, c.pixels)) |*p| {
                p[3] = 1;
            },
            .DXGI_FORMAT_R10G10B10A2_UNORM => for (std.mem.bytesAsSlice([4]u8, c.pixels)) |*p| {
                p[3] |= 0xC0;
            },
            else => for (std.mem.bytesAsSlice([4]u8, c.pixels)) |*p| {
                p[3] = 0xFF;
            },
        }
    }

    /// Red and blue swapped, of 10 bits each.
    pub fn swapTens(c: Captured) void {
        for (std.mem.bytesAsSlice(u32, c.pixels)) |*p| p.* = (p.* & 0xC00FFC00) | ((p.* & 0x3FF) << 20) | ((p.* >> 20) & 0x3FF);
    }
};

pub const CaptureError = Error || error{
    /// Its format's none a frame's read back as, or it doesn't let itself be read.
    Unsupported,
};

/// Reads back the frame about to be shown, `size` pixels, allocated with `a`. `on` and `chain` are as in `Guest`. Runs on the render thread and waits for the GPU.
pub fn capture(a: std.mem.Allocator, on: anytype, size: [2]u32, chain: Chain) CaptureError!Captured {
    return switch (on) {
        .d3d8 => |handles| if (x86) d3d8.capture(a, handles) else error.Failed,
        .d3d9 => |handles| d3d9.capture(a, handles),
        .d3d10 => |handles| d3d10.capture(a, handles),
        .d3d11 => |handles| d3d11.capture(a, handles),
        .d3d12 => |handles| d3d12.capture(a, handles),
        .opengl => |handles| opengl.capture(a, handles, size),
        .vulkan => |handles| vulkan.capture(a, handles, size, chain),
    };
}

test "a clip in pixels, and where a command is in every list together" {
    var f: Frame = .{ .lists = &.{}, .origin = .{ 10, 0 }, .scale = 2, .width = 100, .height = 50 };
    try std.testing.expectEqual([4]i32{ 10, 4, 60, 50 }, f.cut(.{ 15, 2, 40, 900 }).?);
    try std.testing.expectEqual(null, f.cut(.{ 70, 0, 80, 10 }));

    const corner: Vertex = .{ .x = 0, .y = 0, .u = 0, .v = 0, .color = 0 };
    const all: [4]f32 = .{ 0, 0, 900, 900 };
    f.lists = &.{
        .{ .vertices = &@as([3]Vertex, @splat(corner)), .indices = &.{ 0, 1, 2 }, .commands = &.{.{ .clip = all, .texture = 0, .first = 0, .count = 3, .vertex = 0 }} },
        .{ .vertices = &@as([5]Vertex, @splat(corner)), .indices = &.{ 0, 1, 2, 0, 1, 2 }, .commands = &.{.{ .clip = all, .texture = 7, .first = 3, .count = 3, .vertex = 1 }} },
    };
    var draws = f.draws();
    try std.testing.expectEqual(Draws.Draw{ .cut = .{ 0, 0, 100, 50 }, .texture = 7, .first = 6, .count = 3, .vertex = 4, .vertices = 4, .erase = false, .sharp = false }, draws.next().?);
    try std.testing.expectEqual(null, draws.next());
}

test {
    _ = @import("tests.zig");
    _ = d3d11;
    _ = Image;
    _ = Live;
    _ = Desktop;
}
