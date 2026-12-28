//! Tests `Painter` over our own game.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const window = @import("lib_window");
const root = @import("root.zig");

const drawing = root.drawing;
const testing = std.testing;
const a = testing.allocator;
const blue = [4]f32{ 0, 0, 1, 1 };

/// A 4 by 4 square in half pixels, so 8 by 8, red at half alpha with its right half clipped. The list before it is empty, so it's offset.
const Square = struct {
    const color: u32 = 0x800000FF;
    const vertices = [_]drawing.Vertex{ .{ .pos = .{ 10, 0 }, .uv = .{ 0, 0 }, .color = @bitCast(color) }, .{ .pos = .{ 14, 0 }, .uv = .{ 1, 0 }, .color = @bitCast(color) }, .{ .pos = .{ 14, 4 }, .uv = .{ 1, 1 }, .color = @bitCast(color) }, .{ .pos = .{ 10, 4 }, .uv = .{ 0, 1 }, .color = @bitCast(color) } };

    commands: [1]drawing.Command,
    lists: [2]drawing.List,

    fn set(s: *Square, texture: drawing.Texture, sharp: bool) void {
        s.commands = .{.{ .clip = .{ 0, 0, 12, 100 }, .texture = texture, .first = 0, .count = 6, .vertex = 0, .sharp = sharp }};
        s.lists = .{
            .{ .vertices = vertices[0..3], .indices = &.{ 0, 1, 2 }, .commands = &.{} },
            .{ .vertices = &vertices, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &s.commands },
        };
    }

    fn frame(s: *const Square, size: [2]u32) drawing.Frame {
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
    var game: Game = try .createOrSkip(api);
    defer game.destroy();
    if (api == .opengl and !game.on.opengl.hasDriver()) return error.SkipZigTest;
    try drawnOver(&game);
}

fn drawnOver(game: *Game) !void {
    var painter = try root.Painter.init(a, game.handles());
    defer painter.deinit();

    // One with smaller levels, one that's changed later
    const black: [4]u32 = @splat(0xFF000000);
    const white: [4]u32 = @splat(0xFFFFFFFF);
    const smaller = try painter.create(&.{ .{ .width = 2, .height = 2, .data = std.mem.asBytes(&white) }, .{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) } });
    defer painter.destroy(smaller);
    const changed = try painter.create(&.{.{ .width = 2, .height = 2, .data = std.mem.asBytes(&black) }});
    defer painter.destroy(changed);
    try painter.update(changed, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, std.mem.asBytes(&white), 8);

    // White, then black, each drawn two pixels wide
    const stripes: [16]u32 = @bitCast([4][4]u32{ .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 }, .{ 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000 } });
    const striped = try painter.create(&.{.{ .width = 4, .height = 4, .data = std.mem.asBytes(&stripes) }});
    defer painter.destroy(striped);

    for (0..5) |i| {
        // Which fails if its buffers are still held
        if (i == 1) {
            painter.letGo();
            try testing.expect(window.setSize(game.handle(), .{ .width = 192, .height = 160 }));
            try game.fit();
        }
        const size = window.clientSize(game.handle());
        var square: Square = undefined;
        square.set(if (i > 2) striped else if (i == 2) smaller else changed, i == 3);
        try game.paint(blue);
        try painter.draw(game.handles(), game.shown(root.Shown).waits, square.frame(.{ size.width, size.height }));
        const pixels = try game.read(a);
        defer a.free(pixels);
        try testing.expectEqual(size.width * size.height * 4, pixels.len);
        // Sharp, then smooth again
        if (i > 2) {
            for (if (i == 3) [4]u8{ 128, 128, 0, 0 } else [4]u8{ 128, 96, 32, 0 }, 0..) |red, x| {
                try Square.near(.{ red, 0, 127 }, pixels, .{ size.width, size.height }, .{ x, 3 });
            }
        } else try Square.expect(pixels, .{ size.width, size.height });
        try game.present();
    }
}

test "drawn over a D3D8 game" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    try drawnOn(.d3d8);
}

test "drawn over a D3D9 game" {
    try drawnOn(.d3d9);
}

test "drawn over a D3D9 game on an Ex device" {
    var game: Game = .{ .on = .{ .d3d9 = try .create(.{ .ex = true }) } };
    defer game.destroy();
    try game.fit();
    try drawnOver(&game);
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

test "a D3D11 game's textures read back, from a level on, with a depth one as its depth" {
    const com = os.com;
    const D = os.sys.Win32.Graphics.Direct3D11;
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    const on = game.on.d3d11;
    const device = try root.Device.create(a, game.handles());
    defer device.release();
    var why: root.Unsupported = .empty;
    const Read = struct {
        fn whole(from: root.Device, texture: *D.ID3D11Texture2D, which: root.Reading.Which, said: *root.Unsupported) !root.Read {
            return root.Reading.now(a, from, .{ .handle = @intFromPtr(texture), .states = .{ .all = .{ .access = 0 } } }, which, said);
        }
    };

    // Two levels of blocks, 4 by 2 of them then 2 by 1
    var bytes: [160]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    const data = [2]D.D3D11_SUBRESOURCE_DATA{ .{ .pSysMem = &bytes, .SysMemPitch = 64 }, .{ .pSysMem = &bytes[128], .SysMemPitch = 32 } };
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 16, .Height = 8, .MipLevels = 2, .ArraySize = 1, .Format = .DXGI_FORMAT_BC3_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var blocks: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, @constCast(&data[0]), &blocks)));
    defer com.release(blocks);
    const all = try Read.whole(device, blocks, .{}, &why);
    defer a.free(all.pixels);
    try testing.expectEqual(.bc3_unorm, all.format);
    try testing.expectEqualSlices(u8, &bytes, all.pixels);
    const small = try Read.whole(device, blocks, .{ .largest = 8 }, &why);
    defer a.free(small.pixels);
    try testing.expectEqual([3]u32{ 8, 4, 1 }, [3]u32{ small.width, small.height, small.levels });
    try testing.expectEqualSlices(u8, bytes[128..], small.pixels);

    // A cube's sides, 4 by 4 then 2 by 2 each
    var sides: [6 * 80]u8 = undefined;
    for (&sides, 0..) |*b, i| b.* = @truncate(i * 3);
    var parts: [12]D.D3D11_SUBRESOURCE_DATA = undefined;
    for (0..6) |i| parts[i * 2 ..][0..2].* = .{ .{ .pSysMem = &sides[i * 80], .SysMemPitch = 16 }, .{ .pSysMem = &sides[i * 80 + 64], .SysMemPitch = 8 } };
    desc = .{ .Width = 4, .Height = 4, .MipLevels = 2, .ArraySize = 6, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_TEXTURECUBE = true } };
    var around: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, &parts[0], &around)));
    defer com.release(around);
    const cube = try Read.whole(device, around, .{ .is_cube = true }, &why);
    defer a.free(cube.pixels);
    try testing.expect(cube.is_cube);
    try testing.expectEqual([3]u32{ 4, 4, 2 }, [3]u32{ cube.width, cube.height, cube.levels });
    try testing.expectEqualSlices(u8, &sides, cube.pixels);
    try testing.expectError(error.Unsupported, Read.whole(device, blocks, .{ .is_cube = true }, &why));
    try testing.expectEqual(.not_square, std.meta.activeTag(why));

    for ([_]@FieldType(D.D3D11_TEXTURE2D_DESC, "Format"){ .DXGI_FORMAT_D24_UNORM_S8_UINT, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, .DXGI_FORMAT_D32_FLOAT }) |format| {
        errdefer std.debug.print("{t}\n", .{format});
        desc = .{ .Width = 8, .Height = 4, .MipLevels = 1, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_DEPTH_STENCIL = true } };
        var depth: *D.ID3D11Texture2D = undefined;
        try testing.expect(com.ok(on.device.CreateTexture2D(&desc, null, &depth)));
        defer com.release(depth);
        var view: *D.ID3D11DepthStencilView = undefined;
        try testing.expect(com.ok(on.device.CreateDepthStencilView(@ptrCast(depth), null, &view)));
        defer com.release(view);
        on.context.ClearDepthStencilView(view, @bitCast(@as(u32, 3)), 0.25, 0xFF);
        const got = try Read.whole(device, depth, .{}, &why);
        defer a.free(got.pixels);
        try testing.expectEqual(.r32_sfloat, got.format);
        try testing.expectEqual(8 * 4 * 4, got.pixels.len);
        for (std.mem.bytesAsSlice(f32, got.pixels)) |v| try testing.expectApproxEqAbs(0.25, v, 0.0001);
    }

    desc = .{ .Width = 8, .Height = 4, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 4 }, .BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true } };
    var many: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, null, &many)));
    defer com.release(many);
    var into: *D.ID3D11RenderTargetView = undefined;
    try testing.expect(com.ok(on.device.CreateRenderTargetView(@ptrCast(many), null, &into)));
    defer com.release(into);
    var red: [4]f32 = .{ 1, 0, 0, 1 };
    on.context.ClearRenderTargetView(into, &red[0]);
    const one = try Read.whole(device, many, .{}, &why);
    defer a.free(one.pixels);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, one.pixels[one.pixels.len - 4 ..]);
}

test "a D3D10 game's textures read back, with its state as it was" {
    const com = os.com;
    const D = os.sys.Win32.Graphics.Direct3D10;
    var game: Game = try .create(.d3d10);
    defer game.destroy();
    const on = game.on.d3d10;
    const device = try root.Device.create(a, game.handles());
    defer device.release();
    const pixels = [4]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000, 0xFFFFFFFF };
    var data: D.D3D10_SUBRESOURCE_DATA = .{ .pSysMem = @constCast(&pixels), .SysMemPitch = 8 };
    var desc: D.D3D10_TEXTURE2D_DESC = .{ .Width = 2, .Height = 2, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = 0x8 };
    var texture: *D.ID3D10Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, &data, &texture)));
    defer com.release(texture);
    var view: ?*D.ID3D10ShaderResourceView = null;
    try testing.expect(com.ok(on.device.CreateShaderResourceView(@ptrCast(texture), null, @ptrCast(&view))));
    defer com.release(view.?);
    on.device.PSSetShaderResources(3, 1, &view.?);
    var why: root.Unsupported = .empty;
    const got = try root.Reading.now(a, device, .{ .handle = @intFromPtr(texture), .states = .{ .all = .{ .access = 0 } } }, .{}, &why);
    defer a.free(got.pixels);
    try testing.expectEqual(.r8g8b8a8_unorm, got.format);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&pixels), got.pixels);
    var bound: ?*D.ID3D10ShaderResourceView = null;
    on.device.PSGetShaderResources(3, 1, @ptrCast(&bound));
    defer if (bound) |b| com.release(b);
    try testing.expectEqual(view, bound);
}
