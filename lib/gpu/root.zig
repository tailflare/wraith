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

/// A texture of someone else's, like a game's, as its engine has it.
pub const Texture2D = struct {
    /// An `ID3D11Texture2D`, `ID3D12Resource` or `IDirect3DTexture9`, a GL texture name, or a `VkImage`.
    handle: u64,

    /// D3D12's resource state or Vulkan's image layout between frames. 0 for shader read.
    state: u32 = 0,

    /// Vulkan's can't be asked, so its `VkFormat`, size and levels.
    format: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    levels: u32 = 1,
};

/// A texture read back, every level, in its own format.
pub const Read = struct {
    width: u32,
    height: u32,
    levels: u32,
    format: Format,

    /// The biggest level first, each from its top left with no gaps.
    pixels: []u8,
};

/// How a format keeps its texels: `side` by `side` of them in `bytes`.
pub const Block = struct { side: u32, bytes: u32 };

/// Null for one that isn't read back.
pub fn blockOf(format: Format) ?Block {
    return switch (format) {
        .DXGI_FORMAT_R8G8B8A8_UNORM, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, .DXGI_FORMAT_B8G8R8A8_UNORM, .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB, .DXGI_FORMAT_R10G10B10A2_UNORM => .{ .side = 1, .bytes = 4 },
        .DXGI_FORMAT_R16G16B16A16_FLOAT => .{ .side = 1, .bytes = 8 },
        .DXGI_FORMAT_R32G32B32A32_FLOAT => .{ .side = 1, .bytes = 16 },
        .DXGI_FORMAT_BC1_UNORM, .DXGI_FORMAT_BC1_UNORM_SRGB, .DXGI_FORMAT_BC4_UNORM => .{ .side = 4, .bytes = 8 },
        .DXGI_FORMAT_BC2_UNORM, .DXGI_FORMAT_BC3_UNORM, .DXGI_FORMAT_BC3_UNORM_SRGB, .DXGI_FORMAT_BC5_UNORM, .DXGI_FORMAT_BC6H_UF16, .DXGI_FORMAT_BC7_UNORM, .DXGI_FORMAT_BC7_UNORM_SRGB => .{ .side = 4, .bytes = 16 },
        else => null,
    };
}

/// A typeless format as its plain one, as engines like Unity make them so a view can be sRGB or not.
pub fn typed(format: Format) Format {
    return switch (format) {
        .DXGI_FORMAT_R32G32B32A32_TYPELESS => .DXGI_FORMAT_R32G32B32A32_FLOAT,
        .DXGI_FORMAT_R16G16B16A16_TYPELESS => .DXGI_FORMAT_R16G16B16A16_FLOAT,
        .DXGI_FORMAT_R10G10B10A2_TYPELESS => .DXGI_FORMAT_R10G10B10A2_UNORM,
        .DXGI_FORMAT_R8G8B8A8_TYPELESS => .DXGI_FORMAT_R8G8B8A8_UNORM,
        .DXGI_FORMAT_B8G8R8A8_TYPELESS => .DXGI_FORMAT_B8G8R8A8_UNORM,
        .DXGI_FORMAT_BC1_TYPELESS => .DXGI_FORMAT_BC1_UNORM,
        .DXGI_FORMAT_BC2_TYPELESS => .DXGI_FORMAT_BC2_UNORM,
        .DXGI_FORMAT_BC3_TYPELESS => .DXGI_FORMAT_BC3_UNORM,
        .DXGI_FORMAT_BC4_TYPELESS => .DXGI_FORMAT_BC4_UNORM,
        .DXGI_FORMAT_BC5_TYPELESS => .DXGI_FORMAT_BC5_UNORM,
        .DXGI_FORMAT_BC6H_TYPELESS => .DXGI_FORMAT_BC6H_UF16,
        .DXGI_FORMAT_BC7_TYPELESS => .DXGI_FORMAT_BC7_UNORM,
        else => format,
    };
}

/// A `Read` filled a level at a time.
pub const Levels = struct {
    read: Read,
    block: Block,

    /// Where the next level goes.
    at: usize = 0,

    pub fn init(a: std.mem.Allocator, format: Format, width: u32, height: u32, levels: u32) CaptureError!Levels {
        const block = blockOf(format) orelse return error.Unsupported;
        if (width == 0 or height == 0 or levels == 0 or levels > 32) return error.Unsupported;
        var all: usize = 0;
        for (0..levels) |l| all += size(block, width, height, @intCast(l)).bytes();
        return .{ .read = .{ .width = width, .height = height, .levels = levels, .format = format, .pixels = try a.alloc(u8, all) }, .block = block };
    }

    /// Level `l`'s rows of blocks, and how long each is.
    pub const Shape = struct {
        row: usize,
        rows: u32,

        fn bytes(s: Shape) usize {
            return s.row * s.rows;
        }
    };

    fn size(block: Block, width: u32, height: u32, l: u5) Shape {
        const w = @max(width >> l, 1);
        const h = @max(height >> l, 1);
        return .{ .row = @as(usize, (w + block.side - 1) / block.side) * block.bytes, .rows = (h + block.side - 1) / block.side };
    }

    pub fn shape(x: *const Levels, l: u32) Shape {
        return size(x.block, x.read.width, x.read.height, @intCast(l));
    }

    /// The next level, its rows of blocks `pitch` bytes apart.
    pub fn add(x: *Levels, from: [*]const u8, pitch: usize, l: u32) void {
        const s = x.shape(l);
        for (0..s.rows) |y| @memcpy(x.read.pixels[x.at + y * s.row ..][0..s.row], from[y * pitch ..][0..s.row]);
        x.at += s.bytes();
    }

    /// Where the next level goes, for what writes it packed.
    pub fn place(x: *Levels, l: u32) []u8 {
        const room = x.read.pixels[x.at..][0..x.shape(l).bytes()];
        x.at += room.len;
        return room;
    }

    pub fn deinit(x: *Levels, a: std.mem.Allocator) void {
        a.free(x.read.pixels);
    }
};

/// Reads back every level of `texture`, allocated with `a`. `on` and `chain` are as in `Guest`. Runs on the render thread and waits for the GPU.
pub fn read(a: std.mem.Allocator, on: anytype, texture: Texture2D, chain: Chain) CaptureError!Read {
    return switch (on) {
        .d3d8, .d3d10 => error.Unsupported,
        .d3d9 => |handles| d3d9.readTexture(a, handles, texture),
        .d3d11 => |handles| d3d11.readTexture(a, handles, texture),
        .d3d12 => |handles| d3d12.readTexture(a, handles, texture),
        .opengl => opengl.readTexture(a, texture),
        .vulkan => |handles| vulkan.readTexture(a, handles, texture, chain),
    };
}

test "levels are packed as their blocks are" {
    const a = std.testing.allocator;
    var x: Levels = try .init(a, .DXGI_FORMAT_BC1_UNORM, 10, 4, 3);
    defer x.deinit(a);
    // 3 by 1 blocks, then 2 by 1, then 1 by 1, of 8 bytes
    try std.testing.expectEqual(48, x.read.pixels.len);
    const rows: [2][32]u8 = .{ @splat(1), @splat(2) };
    x.add(@ptrCast(&rows), 32, 0);
    try std.testing.expectEqualSlices(u8, &@as([24]u8, @splat(1)), x.read.pixels[0..24]);
    x.add(@ptrCast(&rows), 32, 1);
    x.add(@ptrCast(&rows), 32, 2);
    try std.testing.expectEqual(48, x.at);
    try std.testing.expectEqual(Format.DXGI_FORMAT_BC1_UNORM, typed(.DXGI_FORMAT_BC1_TYPELESS));
    try std.testing.expectError(error.Unsupported, Levels.init(a, .DXGI_FORMAT_R8_UNORM, 4, 4, 1));
}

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
