//! Tests each API's guest over our own game.

const std = @import("std");
const builtin = @import("builtin");
const Game = @import("lib_devices").Game;
const window = @import("lib_window");
const os = @import("lib_os");
const root = @import("root.zig");

const com = os.com;
const texzel = @import("texzel");
const Graphics = os.sys.Win32.Graphics;

const testing = std.testing;
const a = testing.allocator;
const blue = [4]f32{ 0, 0, 1, 1 };

/// A 4 by 4 square in half pixels, so 8 by 8, red at half alpha with its right half clipped. The list before it is empty, so it's offset.
const Square = struct {
    const color = 0x800000FF;
    const vertices = [_]root.Vertex{ .{ .x = 10, .y = 0, .u = 0, .v = 0, .color = color }, .{ .x = 14, .y = 0, .u = 1, .v = 0, .color = color }, .{ .x = 14, .y = 4, .u = 1, .v = 1, .color = color }, .{ .x = 10, .y = 4, .u = 0, .v = 1, .color = color } };

    commands: [1]root.Command,
    lists: [2]root.List,

    fn set(s: *Square, texture: root.Texture, sharp: bool) void {
        s.commands = .{.{ .clip = .{ 0, 0, 12, 100 }, .texture = texture, .first = 0, .count = 6, .vertex = 0, .sharp = sharp }};
        s.lists = .{
            .{ .vertices = vertices[0..3], .indices = &.{ 0, 1, 2 }, .commands = &.{} },
            .{ .vertices = &vertices, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &s.commands },
        };
    }

    fn frame(s: *const Square, size: [2]u32) root.Frame {
        return .{ .lists = &s.lists, .origin = .{ 10, 0 }, .scale = 2, .width = size[0], .height = size[1] };
    }

    /// Of RGBA: half red over blue, then the blue it was.
    fn expect(pixels: []const u8, size: [2]u32) !void {
        for ([_][2]usize{ .{ 0, 0 }, .{ 3, 7 } }) |p| try near(.{ 128, 0, 127 }, pixels, size, p);
        for ([_][2]usize{ .{ 4, 0 }, .{ 7, 7 }, .{ 0, 8 } }) |p| try near(.{ 0, 0, 255 }, pixels, size, p);
    }

    fn near(want: [3]u8, pixels: []const u8, size: [2]u32, p: [2]usize) !void {
        const got = pixels[(p[1] * size[0] + p[0]) * 4 ..][0..3].*;
        for (want, got) |w, g| if (@abs(@as(i32, w) - g) > 1) {
            std.debug.print("{d},{d} is {any}, not {any}\n", .{ p[0], p[1], got, want });
            return error.TestUnexpectedPixel;
        };
    }
};

/// Five frames, its back buffers resized after the first.
fn drawnOn(api: Game.Api) !void {
    var game = Game.create(api) catch |err| switch (err) {
        error.NoVulkan, error.NoVulkanDevice, error.UnsupportedColorSpace => return error.SkipZigTest,
        else => return err,
    };
    defer game.destroy();
    if (api == .opengl and !game.on.opengl.hasDriver()) return error.SkipZigTest;
    var guest: root.Guest = try .init(a, game.handles(), .{ .ctx = &game, .pass = Game.pass });
    defer guest.deinit();

    // One with smaller levels, one that's changed later
    const black: [4]u32 = @splat(0xFF000000);
    const white: [4]u32 = @splat(0xFFFFFFFF);
    const smaller = try guest.create(&.{ .{ .width = 2, .height = 2, .data = std.mem.asBytes(&white) }, .{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) } });
    defer guest.destroy(smaller);
    const changed = try guest.create(&.{.{ .width = 2, .height = 2, .data = std.mem.asBytes(&black) }});
    defer guest.destroy(changed);
    try guest.update(changed, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, std.mem.asBytes(&white), 8);

    // White, then black, each drawn two pixels wide
    const stripes: [16]u32 = @bitCast([4][4]u32{ .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 } });
    const striped = try guest.create(&.{.{ .width = 4, .height = 4, .data = std.mem.asBytes(&stripes) }});
    defer guest.destroy(striped);

    try theirs(&game, .put);
    for (0..5) |i| {
        // Which fails if its buffers are still held
        if (i == 1) {
            guest.letGo();
            try testing.expect(window.setSize(game.handle(), .{ .width = 192, .height = 160 }));
            try game.fit();
        }
        const size = window.clientSize(game.handle());
        var square: Square = undefined;
        square.set(if (i > 2) striped else if (i == 2) smaller else changed, i == 3);
        try game.paint(blue);
        try guest.draw(game.handles(), square.frame(.{ size.width, size.height }));
        try theirs(&game, .check);
        const pixels = try game.read(a);
        defer a.free(pixels);
        try testing.expectEqual(size.width * size.height * 4, pixels.len);
        // Sharp, then smooth again
        if (i > 2) {
            for (if (i == 3) [4]u8{ 128, 128, 0, 0 } else [4]u8{ 128, 96, 32, 0 }, 0..) |red, x| {
                try Square.near(.{ red, 0, 127 }, pixels, .{ size.width, size.height }, .{ x, 3 });
            }
        } else try Square.expect(pixels, .{ size.width, size.height });
        try captured(&game, pixels, .{ size.width, size.height });
        try game.present();
    }
}

/// A capture matches the frame, but opaque, and the frame is still shown.
fn captured(game: *Game, pixels: []const u8, size: [2]u32) !void {
    const c = try root.capture(a, game.handles(), size, .{ .ctx = game, .pass = Game.pass });
    defer a.free(c.pixels);
    try testing.expectEqual(size, [2]u32{ c.width, c.height });
    try testing.expectEqual(pixels.len, c.pixels.len);
    const bgra = switch (c.format) {
        .b8g8r8a8_unorm, .b8g8r8a8_srgb => true,
        else => false,
    };
    for (std.mem.bytesAsSlice([4]u8, pixels), std.mem.bytesAsSlice([4]u8, c.pixels)) |want, got| {
        try testing.expectEqual([4]u8{ want[0], want[1], want[2], 255 }, if (bgra) .{ got[2], got[1], got[0], got[3] } else got);
    }
}

/// One made in each pool and format reads back as it was filled, every level.
fn readBack(comptime D: type, game: *Game, device: anytype) !void {
    const fourcc = struct {
        fn of(comptime s: *const [4]u8) D.D3DFORMAT {
            return @fromBackingInt(@bitCast(std.mem.readInt(u32, s, .little)));
        }
    }.of;
    const Case = struct { made: D.D3DFORMAT, read: root.Format, bytes: u8, block: u8 = 1, opaque_from: ?u8 = null };
    for ([_]Case{
        .{ .made = .D3DFMT_A8R8G8B8, .read = .b8g8r8a8_unorm, .bytes = 4 },
        .{ .made = .D3DFMT_X8R8G8B8, .read = .b8g8r8a8_unorm, .bytes = 4, .opaque_from = 3 },
        .{ .made = .D3DFMT_R5G6B5, .read = .r5g6b5_unorm, .bytes = 2 },
        .{ .made = .D3DFMT_A4R4G4B4, .read = .a4r4g4b4_unorm, .bytes = 2 },
        // D3D9's only
        .{ .made = @fromBackingInt(35), .read = .a2r10g10b10_unorm, .bytes = 4 },
        .{ .made = .D3DFMT_L8, .read = .r8_unorm, .bytes = 1 },
        .{ .made = fourcc("DXT1"), .read = .bc1_rgba_unorm, .bytes = 8, .block = 4 },
        .{ .made = fourcc("DXT5"), .read = .bc3_unorm, .bytes = 16, .block = 4 },
    }) |c| for ([_]D.D3DPOOL{ .D3DPOOL_MANAGED, .D3DPOOL_DEFAULT }) |pool| {
        if (c.read == .a2r10g10b10_unorm and !@hasDecl(D, "IDirect3DTexture9")) continue;
        errdefer std.debug.print("{t}, {t}\n", .{ c.read, pool });
        const filled = try make(D, device, c.made, if (pool == .D3DPOOL_DEFAULT) .D3DPOOL_SYSTEMMEM else pool);
        defer _ = filled.Release();
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(a);
        for (0..filled.GetLevelCount()) |l| {
            var locked: D.D3DLOCKED_RECT = .{};
            try testing.expect(com.ok(filled.LockRect(@intCast(l), &locked, null, 0)));
            defer _ = filled.UnlockRect(@intCast(l));
            const wide = (@max(@as(usize, 16) >> @intCast(l), 1) + c.block - 1) / c.block * c.bytes;
            const high = (@max(@as(usize, 8) >> @intCast(l), 1) + c.block - 1) / c.block;
            const to: [*]u8 = @ptrCast(locked.pBits.?);
            for (0..high) |y| for (to[y * @as(usize, @intCast(locked.Pitch)) ..][0..wide], 0..) |*b, x| {
                b.* = @truncate(x * 7 + y * 31 + l * 101);
                try want.append(a, if (c.opaque_from) |from| if (x % c.bytes == from) 255 else b.* else b.*);
            };
        }
        var texture = filled;
        if (pool == .D3DPOOL_DEFAULT) {
            texture = try make(D, device, c.made, pool);
            try testing.expect(com.ok(device.UpdateTexture(@ptrCast(filled), @ptrCast(texture))));
        }
        defer if (texture != filled) {
            _ = texture.Release();
        };
        try expectRead(game, @intFromPtr(texture), c.read, want.items);
    };
}

/// 16 by 8, with every level.
fn make(comptime D: type, device: anytype, format: D.D3DFORMAT, pool: D.D3DPOOL) !(if (@hasDecl(D, "IDirect3DTexture9")) *D.IDirect3DTexture9 else *D.IDirect3DTexture8) {
    var t: if (@hasDecl(D, "IDirect3DTexture9")) *D.IDirect3DTexture9 else *D.IDirect3DTexture8 = undefined;
    const hr = if (@hasDecl(D, "IDirect3DTexture9")) device.CreateTexture(16, 8, 0, 0, format, pool, &t, null) else device.CreateTexture(16, 8, 0, 0, format, pool, &t);
    try testing.expect(com.ok(hr));
    return t;
}

fn expectRead(game: *Game, handle: usize, format: root.Format, want: []const u8) !void {
    var why: root.Unsupported = .api;
    const got = root.read(a, game.handles(), .{ .handle = handle }, .{ .ctx = game, .pass = Game.pass }, &why) catch |err| {
        std.debug.print("{t}: {f}\n", .{ err, why });
        return err;
    };
    defer a.free(got.pixels);
    try testing.expectEqual([3]u32{ 16, 8, 5 }, [3]u32{ got.width, got.height, got.levels });
    if (game.on != .d3d9 or got.format == format) {
        try testing.expectEqual(format, got.format);
        return testing.expectEqualSlices(u8, want, got.pixels);
    }
    // One D3D9 only has on the GPU, and can't draw into
    try testing.expectEqual(root.Format.b8g8r8a8_unorm, got.format);
    var from: usize = 0;
    var at: usize = 0;
    for (0..got.levels) |l| {
        const size: texzel.core.Dimensions = .{ .width = @max(@as(u32, 16) >> @intCast(l), 1), .height = @max(@as(u32, 8) >> @intCast(l), 1) };
        const block = format.block().?;
        const length = std.math.divCeil(usize, size.width, block.width) catch unreachable;
        const bytes = length * (std.math.divCeil(usize, size.height, block.height) catch unreachable) * block.bytes;
        const image = try texzel.decodeSurface(a, texzel.pixel_formats.BGRA8U, format, size, want[from..][0..bytes], .{});
        defer image.deinit();
        for (std.mem.sliceAsBytes(image.data), got.pixels[at..][0 .. image.data.len * 4], 0..) |w, g, i| {
            // D3D9 has luminance in all three
            if (format == .r8_unorm and i % 4 != 2) continue;
            if (@abs(@as(i32, w) - g) > 8) {
                std.debug.print("level {d}, byte {d} is {d}, not {d}\n", .{ l, i, g, w });
                return error.TestUnexpectedPixel;
            }
        }
        from += bytes;
        at += image.data.len * 4;
    }
}

/// D3D10's and D3D11's textures, made filled, of one format a pixel at a time and one in blocks.
fn readBackMade(comptime D: type, comptime name: []const u8, game: *Game, device: anytype) !void {
    for ([_]struct { @FieldType(@field(D, name ++ "_TEXTURE2D_DESC"), "Format"), root.Format, usize, usize }{
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM, .r8g8b8a8_unorm, 4, 1 },
        .{ .DXGI_FORMAT_BC3_UNORM, .bc3_unorm, 16, 4 },
    }) |c| {
        errdefer std.debug.print("{t}\n", .{c[1]});
        var bytes: [1024]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7);
        var data: [5]@field(D, name ++ "_SUBRESOURCE_DATA") = undefined;
        var at: usize = 0;
        for (&data, 0..) |*d, l| {
            const row = (@max(@as(usize, 16) >> @intCast(l), 1) + c[3] - 1) / c[3] * c[2];
            const high = (@max(@as(usize, 8) >> @intCast(l), 1) + c[3] - 1) / c[3];
            d.* = .{ .pSysMem = @ptrCast(&bytes[at]), .SysMemPitch = @intCast(row) };
            at += row * high;
        }
        var desc: @field(D, name ++ "_TEXTURE2D_DESC") = .{ .Width = 16, .Height = 8, .MipLevels = 5, .ArraySize = 1, .Format = c[0], .SampleDesc = .{ .Count = 1 } };
        desc.BindFlags = if (@typeInfo(@TypeOf(desc.BindFlags)) == .int) 8 else @bitCast(@as(u32, 8));
        var t: *@field(D, "I" ++ name ++ "Texture2D") = undefined;
        try testing.expect(com.ok(device.CreateTexture2D(&desc, @ptrCast(&data), &t)));
        defer _ = t.Release();
        try expectRead(game, @intFromPtr(t), c[1], bytes[0..at]);
    }
}

fn readOn(api: Game.Api) !void {
    var game: Game = try .create(api);
    defer game.destroy();
    switch (game.on) {
        .d3d8 => |g| if (builtin.cpu.arch == .x86) try readBack(Graphics.Direct3D8, &game, g.device),
        .d3d9 => |g| try readBack(Graphics.Direct3D9, &game, g.device),
        .d3d10 => |g| try readBackMade(Graphics.Direct3D10, "D3D10", &game, g.device),
        .d3d11 => |g| try readBackMade(Graphics.Direct3D11, "D3D11", &game, g.device),
        else => unreachable,
    }
}

test "a D3D8 game's textures read back" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    try readOn(.d3d8);
}

test "a D3D9 game's textures read back" {
    try readOn(.d3d9);
}

test "a D3D10 game's textures read back" {
    try readOn(.d3d10);
}

test "a D3D11 game's textures read back" {
    try readOn(.d3d11);
}

/// Sets or checks some of `game`'s state, which has to survive our drawing.
fn theirs(game: *Game, what: enum { put, check }) !void {
    switch (game.on) {
        // A reset puts back its defaults
        .d3d9 => |g| {
            if (what == .put) return;
            var now: u32 = 0;
            _ = g.device.GetRenderState(.D3DRS_CULLMODE, &now);
            try testing.expectEqual(@backingInt(Graphics.Direct3D9.D3DCULL.D3DCULL_CCW), @as(i32, @intCast(now)));
        },
        .d3d11 => |g| {
            var view: Graphics.Direct3D11.D3D11_VIEWPORT = .{ .Width = 7, .Height = 9, .MaxDepth = 1 };
            if (what == .put) return g.context.RSSetViewports(1, &view);
            var count: u32 = 1;
            var now: Graphics.Direct3D11.D3D11_VIEWPORT = .{};
            g.context.RSGetViewports(&count, &now);
            try testing.expectEqual(view, now);
        },
        else => {},
    }
}

test "drawn over a D3D8 game" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    try drawnOn(.d3d8);
}

test "drawn over a D3D9 game" {
    try drawnOn(.d3d9);
}

test "drawn over a D3D10 game" {
    try drawnOn(.d3d10);
}

test "drawn over a D3D11 game" {
    try drawnOn(.d3d11);
}

test "drawn over a D3D12 game" {
    try drawnOn(.d3d12);
}

test "drawn over an OpenGL game" {
    try drawnOn(.opengl);
}

test "drawn over a Vulkan game" {
    try drawnOn(.vulkan);
}
