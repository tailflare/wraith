//! Drawn to and read back, for tests and screenshots.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("drawing.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Error = root.Failure;
const check = @import("../dxgi.zig").check;
const On = drawing.On;
const Target = drawing.Target;
const Picture = @This();

on: On,
texture: *D.ID3D11Texture2D,
target: *Target,
width: u32,
height: u32,

pub fn init(on: On, width: u32, height: u32) Error!Picture {
    const texture = try on.texture(width, height, 1, .DXGI_FORMAT_B8G8R8A8_UNORM, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_RENDER_TARGET = true }, .{});
    errdefer com.release(texture);
    return .{ .on = on, .texture = texture, .target = try on.view(texture), .width = width, .height = height };
}

pub fn deinit(p: *Picture) void {
    com.release(p.target);
    com.release(p.texture);
    p.* = undefined;
}

/// Its pixels, BGRA from the top left with no gaps.
pub fn read(p: *const Picture, a: std.mem.Allocator) (Error || error{OutOfMemory})![]u8 {
    const out = try a.alloc(u8, @as(usize, p.width) * p.height * 4);
    errdefer a.free(out);
    const copy = try p.on.texture(p.width, p.height, 1, .DXGI_FORMAT_B8G8R8A8_UNORM, .D3D11_USAGE_STAGING, .{}, .{ .D3D11_CPU_ACCESS_READ = true });
    defer com.release(copy);
    p.on.context.CopyResource(@ptrCast(copy), @ptrCast(p.texture));
    var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
    try check(p.on.context.Map(@ptrCast(copy), 0, .D3D11_MAP_READ, 0, &m));
    defer p.on.context.Unmap(@ptrCast(copy), 0);
    const from: [*]const u8 = @ptrCast(m.pData.?);
    const row = @as(usize, p.width) * 4;
    for (0..p.height) |y| @memcpy(out[y * row ..][0..row], from[y * m.RowPitch ..][0..row]);
    return out;
}

const tests = struct {
    const shared = @import("../drawing.zig");

    const testing = std.testing;

    test "a texture drawn over part of a picture, cut to its clip, at a scale" {
        const device: On = try .create();
        defer device.release();
        var d: drawing.Drawer = try .init(device);
        defer d.deinit();
        var picture: Picture = try .init(device, 8, 8);
        defer picture.deinit();

        // Made black, then all but its first pixel white
        const pixels: [4]u32 = @splat(0xFF000000);
        const white: [4]u32 = @splat(0xFFFFFFFF);
        const tex = try d.create(&.{.{ .width = 2, .height = 2, .data = std.mem.asBytes(&pixels) }});
        defer d.destroy(tex);
        try d.update(tex, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, std.mem.asBytes(&white), 8);

        // A 4 by 4 square in half pixels, so 8 by 8, red at half alpha, its right half clipped off
        const red: u32 = 0x800000FF;
        const square = [_]shared.Vertex{ .{ .pos = .{ 10, 0 }, .uv = .{ 0, 0 }, .color = @bitCast(red) }, .{ .pos = .{ 14, 0 }, .uv = .{ 1, 0 }, .color = @bitCast(red) }, .{ .pos = .{ 14, 4 }, .uv = .{ 1, 1 }, .color = @bitCast(red) }, .{ .pos = .{ 10, 4 }, .uv = .{ 0, 1 }, .color = @bitCast(red) } };
        const list: shared.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 12, 100 }, .texture = tex, .first = 0, .count = 6, .vertex = 0 }} };
        d.clear(picture.target, .{ 0, 0, 1, 1 });
        // The first list is empty but still offsets the second
        const before: shared.List = .{ .vertices = square[0..3], .indices = &.{ 0, 1, 2 }, .commands = &.{} };
        try d.draw(picture.target, .{ .lists = &.{ before, list }, .origin = .{ 10, 0 }, .scale = 2, .width = 8, .height = 8 });

        const got = try picture.read(testing.allocator);
        defer testing.allocator.free(got);
        const at = struct {
            fn f(p: []const u8, x: usize, y: usize) [4]u8 {
                return p[(y * 8 + x) * 4 ..][0..4].*;
            }
        }.f;
        // BGRA: half red over blue, then the blue it's cleared to
        for ([_][2]usize{ .{ 0, 0 }, .{ 3, 7 } }) |p| try testing.expectEqual([4]u8{ 127, 0, 128, 255 }, at(got, p[0], p[1]));
        for ([_][2]usize{ .{ 4, 0 }, .{ 7, 7 } }) |p| try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, at(got, p[0], p[1]));
    }

    test "what's erased is clear, half of it where it's half covered" {
        const device: On = try .create();
        defer device.release();
        var d: drawing.Drawer = try .init(device);
        defer d.deinit();
        var picture: Picture = try .init(device, 4, 4);
        defer picture.deinit();
        const white: u32 = 0xFFFFFFFF;
        const tex = try d.create(&.{.{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) }});
        defer d.destroy(tex);
        for ([_]u32{ 0xFFFFFFFF, 0x80FFFFFF }, [_]u8{ 0, 127 }) |color, want| {
            const square = [_]shared.Vertex{ .{ .pos = .{ 0, 0 }, .uv = .{ 0, 0 }, .color = @bitCast(color) }, .{ .pos = .{ 2, 0 }, .uv = .{ 1, 0 }, .color = @bitCast(color) }, .{ .pos = .{ 2, 4 }, .uv = .{ 1, 1 }, .color = @bitCast(color) }, .{ .pos = .{ 0, 4 }, .uv = .{ 0, 1 }, .color = @bitCast(color) } };
            const list: shared.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 4, 4 }, .texture = tex, .first = 0, .count = 6, .vertex = 0, .erase = true }} };
            d.clear(picture.target, .{ 1, 1, 1, 1 });
            try d.draw(picture.target, .{ .lists = &.{list}, .width = 4, .height = 4 });
            const got = try picture.read(testing.allocator);
            defer testing.allocator.free(got);
            for (got[0..4]) |v| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(v)), 1);
            try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, got[8..12]);
        }
    }

    test "as much shows through something dark blended in linear light" {
        const device: On = try .create();
        defer device.release();
        var d: drawing.Drawer = try .init(device);
        defer d.deinit();
        var picture: Picture = try .init(device, 4, 4);
        defer picture.deinit();
        const white: u32 = 0xFFFFFFFF;
        const tex = try d.create(&.{.{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) }});
        defer d.destroy(tex);
        const black: u32 = 0xE6000000;
        const square = [_]shared.Vertex{ .{ .pos = .{ 0, 0 }, .uv = .{ 0, 0 }, .color = @bitCast(black) }, .{ .pos = .{ 4, 0 }, .uv = .{ 1, 0 }, .color = @bitCast(black) }, .{ .pos = .{ 4, 4 }, .uv = .{ 1, 1 }, .color = @bitCast(black) }, .{ .pos = .{ 0, 4 }, .uv = .{ 0, 1 }, .color = @bitCast(black) } };
        const list: shared.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 4, 4 }, .texture = tex, .first = 0, .count = 6, .vertex = 0 }} };
        // A tenth of white, which in linear light is a hundredth
        for ([_]shared.Output{ .srgb, .linearRgb }, [_]u8{ 25, 3 }) |output, want| {
            d.clear(picture.target, .{ 1, 1, 1, 1 });
            try d.draw(picture.target, .{ .lists = &.{list}, .width = 4, .height = 4, .output = output });
            const got = try picture.read(testing.allocator);
            defer testing.allocator.free(got);
            try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got[0])), 1);
        }
    }
};

test {
    _ = tests;
}
