//! Tests each API's guest over our own game.

const std = @import("std");
const builtin = @import("builtin");
const Game = @import("lib_devices").Game;
const window = @import("lib_window");
const root = @import("root.zig");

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
        .DXGI_FORMAT_B8G8R8A8_UNORM, .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB => true,
        else => false,
    };
    for (std.mem.bytesAsSlice([4]u8, pixels), std.mem.bytesAsSlice([4]u8, c.pixels)) |want, got| {
        try testing.expectEqual([4]u8{ want[0], want[1], want[2], 255 }, if (bgra) .{ got[2], got[1], got[0], got[3] } else got);
    }
}

/// Some state of `game`'s own, there still after something's drawn over it.
fn theirs(game: *Game, what: enum { put, check }) !void {
    const Graphics = @import("lib_os").sys.Win32.Graphics;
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
