//! Tests a game's `Views`: frames on every API, and a D3D11 game's textures.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const root = @import("root.zig");
const Viewing = @import("viewing.zig");
const Shared = root.Shared;

const testing = std.testing;
const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;

test "a D3D8 game's frames as they play" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    try playedOn(.d3d8);
}

test "a D3D9 game's frames as they play" {
    try playedOn(.d3d9);
}

test "a D3D10 game's frames as they play" {
    try playedOn(.d3d10);
}

test "a D3D11 game's frames as they play" {
    try playedOn(.d3d11);
}

test "a D3D12 game's frames as they play" {
    try playedOn(.d3d12);
}

test "an OpenGL game's frames as they play" {
    try playedOn(.opengl);
}

test "a Vulkan game's frames as they play" {
    try playedOn(.vulkan);
}

fn playedOn(api: Game.Api) !void {
    var game = try Game.createOrSkip(api);
    defer game.destroy();
    // Windows' own OpenGL can't
    if (api == .opengl and !root.opengl.canShare()) return error.SkipZigTest;
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const x = try v.views.view(.frame, 0);
    defer x.release();

    // It's only copied while it's drawn
    for (0..3) |_| try v.step();
    try testing.expectEqual(0, v.views.figures().copied);
    var last: ?u32 = null;
    const hdr: Shared.Frame = .{ .output = .hdr10, .white = 80 };
    for ([_]struct { [4]f32, Shared.Frame, [3]f32 }{
        // Transparent frames are drawn opaque
        .{ .{ 1, 0, 0, 0 }, .{}, .{ 1, 0, 0 } },
        .{ .{ 0, 1, 0, 1 }, .{}, .{ 0, 1, 0 } },
        .{ .{ 0.25, 0.5, 0.75, 1 }, .{}, .{ 0.25, 0.5, 0.75 } },
        // PQ for 20 nits, a quarter of white, then white, which is darkened like anything brighter
        .{ .{ 0.3567, 0.3567, 0.3567, 1 }, hdr, .{ 0.537, 0.537, 0.537 } },
        .{ .{ 0.4857, 0.4857, 0.4857, 1 }, hdr, .{ 0.954, 0.954, 0.954 } },
    }) |c| {
        v.color, v.frame_as, const want = c;
        // Earlier copies may still be on their way
        for (0..8) |_| {
            const s = try v.next(x, last);
            last = s.number;
            s.release();
        }
        const s = try v.next(x, last);
        defer s.release();
        // The one asked for is drawn, however many come after
        for (0..2) |_| (try v.next(x, null)).release();
        for (try v.shown(x, s, .{})) |got| try Viewing.close(.{ @round(want[0] * 255), @round(want[1] * 255), @round(want[2] * 255), 255 }, got);
        const read = try v.views.read(testing.allocator, s);
        defer testing.allocator.free(read.pixels);
        try testing.expectEqual(s.of.size, [2]u32{ read.width, read.height });
        const info = read.format.info().?;
        if (info.numeric != .unorm and info.numeric != .srgb) continue;
        const swaps = read.format == .b8g8r8a8_unorm or read.format == .b8g8r8a8_srgb;
        const pixel = read.pixels[read.pixels.len - 4 ..][0..3].*;
        for (pixel, [3]usize{ if (swaps) 2 else 0, 1, if (swaps) 0 else 2 }) |is, i| try testing.expectApproxEqAbs(v.color[i] * 255, @as(f32, @floatFromInt(is)), 1);
    }
    v.letGo();
    try testing.expectEqual(null, x.take());
}

test "a frame's there before the game's next, and ours has it till the GPU's read it" {
    for ([_]Game.Api{ .d3d10, .d3d11, .d3d12, .opengl, .vulkan }) |api| {
        var game = Game.createOrSkip(api) catch |err| if (err == error.SkipZigTest) continue else return err;
        defer game.destroy();
        if (api == .opengl and !root.opengl.canShare()) continue;
        var v: Viewing = try .init(&game);
        defer v.deinit();
        const x = try v.views.view(.frame, 0);
        defer x.release();
        x.ask();
        try v.step();
        const until = os.time.nanos() + 60 * std.time.ns_per_s;
        const s = while (true) : (os.thread.sleepMs(1)) {
            if (x.take()) |s| break s;
            try testing.expect(os.time.nanos() < until);
        };
        defer s.release();
        const holders = s.refs.holders();
        _ = try v.shown(x, s, .{});
        try testing.expectEqual(holders + 1, s.refs.holders());
        v.viewer.tidy();
        v.ours.settle();
        // The fence can take a little longer
        while (s.refs.holders() != holders) : (os.thread.sleepMs(1)) {
            try testing.expect(os.time.nanos() < until);
            v.viewer.tidy();
        }
    }
}

test "a frame's waited for on another thread, till the game's device has it or goes" {
    for ([_]bool{ true, false }) |is_there| {
        var game = try Game.create(.d3d11);
        defer game.destroy();
        const device = try root.Device.create(testing.allocator, game.handles());
        try game.paint(.{ 0, 0, 1, 1 });
        var why: root.Unsupported = .empty;
        const x = try device.shareFrame(game.handles(), game.shown(root.Shown), &why);
        defer x.release();
        device.sent(x, try device.send(&.{}));
        var got: os.atomic.Value(u32) = .init(0);
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(one: *Shared, to: *os.atomic.Value(u32)) void {
                to.store(if (one.wait(60_000)) 1 else 2, .release);
            }
        }.run, .{ x, &got });
        while (is_there and got.load(.acquire) == 0) : (os.thread.sleepMs(1)) try device.step();
        device.release();
        thread.join();
        try testing.expectEqual(@as(u32, if (is_there) 1 else 2), got.load(.acquire));
    }
}

test "a frame's upright, and what ours has open lasts past the game's device" {
    var game = try Game.create(.d3d11);
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const x = try v.views.view(.frame, 0);
    defer x.release();
    const s = try v.next(x, null);
    defer s.release();
    const before = try v.shown(x, s, .{});
    v.letGo();
    try testing.expectEqual(before, try v.shown(x, s, .{}));
}

const On = root.d3d11.drawing.On;

fn textureOf(on: anytype, comptime T: type, format: root.Dxgi, bind: D.D3D11_BIND_FLAG, left: T, right: T) !*D.ID3D11Texture2D {
    const all = try Viewing.pixels(T, .{ left, right });
    defer testing.allocator.free(all);
    var data: D.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = all.ptr, .SysMemPitch = 256 * @sizeOf(T) };
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 256, .Height = 128, .MipLevels = 1, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .BindFlags = bind };
    var out: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, &data, &out)));
    return out;
}

test "a D3D11 game's textures, solid, with depths and whole numbers stretched" {
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    const on = game.on.d3d11;
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const shader: D.D3D11_BIND_FLAG = .{ .D3D11_BIND_SHADER_RESOURCE = true };
    const target: D.D3D11_BIND_FLAG = .{ .D3D11_BIND_RENDER_TARGET = true };
    const depth: D.D3D11_BIND_FLAG = .{ .D3D11_BIND_DEPTH_STENCIL = true };
    const colors = Viewing.colors;
    const ends = Viewing.ends;
    const exact = [2][]const u8{ &.{ 0, 0x80, 0x40, 0x40 }, &.{ 0, 0x80, 0x40, 0x40 } };
    const cases = [_]struct { *D.ID3D11Texture2D, Viewing.Halves, ?[2][]const u8 }{
        .{ try textureOf(on, u32, .DXGI_FORMAT_R8G8B8A8_UNORM, shader, 0xFF0000FF, 0x40408000), colors, exact },
        .{ try textureOf(on, u32, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, shader, 0xFF0000FF, 0x40408000), colors, exact },
        // Shaders can't read its format
        .{ try textureOf(on, u32, .DXGI_FORMAT_R8G8B8A8_TYPELESS, target, 0xFF0000FF, 0x40408000), colors, exact },
        .{ try textureOf(on, u32, .DXGI_FORMAT_D24_UNORM_S8_UINT, depth, 0x01100000, 0x01180000), ends, null },
        .{ try textureOf(on, f32, .DXGI_FORMAT_R32_FLOAT, shader, 0.25, 0.5), ends, null },
        .{ try textureOf(on, u32, .DXGI_FORMAT_R32_UINT, shader, 7, 70000), ends, null },
        .{ try textureOf(on, i32, .DXGI_FORMAT_R32_SINT, shader, -7, 7), ends, null },
    };
    defer for (cases) |c| com.release(c[0]);
    for (cases) |c| {
        errdefer std.debug.print("{t}\n", .{root.d3d11.describe(c[0]).Format});
        try v.check(.{ .source = @intFromPtr(c[0]), .want = c[1], .is_data = std.meta.eql(c[1], ends), .exact = c[2] });
    }
    // Dropped views are gone
    try v.step();
    try testing.expectEqual(0, v.views.all.items.len);
}

test "a D3D11 game's multisampled textures, and a slice of a 3D one" {
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    const on = game.on.d3d11;
    var v: Viewing = try .init(&game);
    defer v.deinit();
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 256, .Height = 128, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 4 }, .BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true } };
    var sampled: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture2D(&desc, null, &sampled)));
    defer com.release(sampled);
    var view: *D.ID3D11RenderTargetView = undefined;
    try testing.expect(com.ok(on.device.CreateRenderTargetView(@ptrCast(sampled), null, &view)));
    defer com.release(view);
    var color = [4]f32{ 0, 0.5, 0.25, 1 };
    on.context.ClearRenderTargetView(view, &color[0]);
    try v.check(.{ .source = @intFromPtr(sampled), .want = @splat(Viewing.colors[1]) });

    const all = try Viewing.pixels(u32, .{ 0xFF0000FF, 0x40408000 });
    defer testing.allocator.free(all);
    const deep = try testing.allocator.alloc(u32, all.len * 2);
    defer testing.allocator.free(deep);
    for (0..2) |i| @memcpy(deep[i * all.len ..][0..all.len], all);
    var data: D.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = deep.ptr, .SysMemPitch = 256 * 4, .SysMemSlicePitch = 256 * 128 * 4 };
    var desc3: D.D3D11_TEXTURE3D_DESC = .{ .Width = 256, .Height = 128, .Depth = 2, .MipLevels = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var solid: *D.ID3D11Texture3D = undefined;
    try testing.expect(com.ok(on.device.CreateTexture3D(&desc3, &data, &solid)));
    defer com.release(solid);
    try v.check(.{ .source = @intFromPtr(solid), .want = Viewing.colors });
}

test "a texture's only copied again as the game changes it, into one it had before" {
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const texture = try textureOf(game.on.d3d11, u32, .DXGI_FORMAT_R8G8B8A8_UNORM, .{ .D3D11_BIND_SHADER_RESOURCE = true }, 1, 2);
    defer com.release(texture);
    const x = try v.views.view(.{ .texture = .{ .handle = @intFromPtr(texture) } }, 0);
    defer x.release();
    const first = (try v.next(x, null));
    const number = first.number;
    first.release();
    const until = os.time.nanos() + 700 * std.time.ns_per_ms;
    while (os.time.nanos() < until) : (os.thread.sleepMs(1)) {
        x.ask();
        try v.step();
    }
    const same = x.take().?;
    try testing.expectEqual(number, same.number);
    same.release();
    v.writes = 1;
    (try v.next(x, number)).release();
    // Targets update as often as frames
    v.is_target = true;
    var last = number;
    const began = os.time.nanos();
    for (0..5) |_| {
        const s = try v.next(x, last);
        last = s.number;
        s.release();
    }
    try testing.expect(os.time.nanos() - began < 2 * std.time.ns_per_s);
    try testing.expect(v.device.?.d3d11.shares.all.items.len <= 4);
    const frame = try v.views.view(.frame, 0);
    defer frame.release();
    const same_frame = try v.views.view(.frame, 0);
    defer same_frame.release();
    try testing.expectEqual(frame, same_frame);
}

test "an image's drawn by level as the game's are, with its bytes until it's dropped" {
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const Held = struct {
        fn dropped(ctx: *anyopaque) void {
            @as(*u32, @ptrCast(@alignCast(ctx))).* += 1;
        }
    };
    // Red then green, as solid blocks
    const Case = struct { root.Format, usize, []const []const u8 };
    const red = [_]u8{ 0x00, 0xF8, 0x00, 0xF8, 0, 0, 0, 0 };
    const green = [_]u8{ 0xE0, 0x07, 0xE0, 0x07, 0, 0, 0, 0 };
    for ([_]Case{
        .{ .bc1_rgba_unorm, 4 * 2, &.{ &red, &green } },
        .{ .r8g8b8a8_srgb, 16 * 8, &.{ &.{ 255, 0, 0, 255 }, &.{ 0, 255, 0, 255 } } },
    }) |c| {
        const format, const units, const colors = c;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(testing.allocator);
        for (0..units) |_| try bytes.appendSlice(testing.allocator, colors[0]);
        for (0..units / 4) |_| try bytes.appendSlice(testing.allocator, colors[1]);
        var dropped: u32 = 0;
        const x = try v.views.image(.{ .size = .{ 16, 8 }, .levels = 2, .bytes = bytes.items, .format = format, .was = format, .held = .{ .ctx = &dropped, .func = Held.dropped } });
        defer v.picture.deinit();
        for ([_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 } }, 0..) |want, level| {
            x.level.store(@intCast(level), .monotonic);
            const s = x.take().?;
            defer s.release();
            try testing.expectEqual([2]u32{ 16, 8 }, s.of.full);
            try testing.expectEqual(@as(u32, 16) >> @intCast(level), s.of.size[0]);
            for (try v.shown(x, s, .{})) |is| try Viewing.close(want, is);
        }
        const last = x.take().?;
        defer last.release();
        try testing.expectEqual(0, dropped);
        x.release();
        try testing.expectEqual(1, dropped);
        try testing.expectEqual(null, last.memory);
    }
    var dropped: u32 = 0;
    try testing.expectError(error.Unsupported, v.views.image(.{ .size = .{ 4, 4 }, .levels = 1, .bytes = &@as([16]u8, @splat(0)), .format = .astc_4x4_unorm, .was = .astc_4x4_unorm, .held = .{ .ctx = &dropped, .func = Held.dropped } }));
    try testing.expectEqual(0, dropped);
}

test "a cube's drawn from inside, as a ball and unfolded, where each pixel's said to be, and its layers alone" {
    const side = 64;
    var game: Game = try .create(.d3d11);
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    // Each pixel says where it is
    const all = try testing.allocator.alloc([4]u8, 6 * side * side);
    defer testing.allocator.free(all);
    var data: [6]D.D3D11_SUBRESOURCE_DATA = undefined;
    for (&data, 0..) |*d, i| {
        const layer = all[i * side * side ..][0 .. side * side];
        for (layer, 0..) |*p, n| p.* = .{ @intCast(i * 40), @intCast((n % side) * 4), @intCast((n / side) * 4), 255 };
        d.* = .{ .pSysMem = layer.ptr, .SysMemPitch = side * 4 };
    }
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = side, .Height = side, .MipLevels = 1, .ArraySize = 6, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_TEXTURECUBE = true } };
    var texture: *D.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(game.on.d3d11.device.CreateTexture2D(&desc, &data[0], &texture)));
    defer com.release(texture);

    var shown: root.Views.ShownCube = .{ .sides = undefined, .sharp = true };
    var copies: [6]*Shared = undefined;
    for (&shown.sides, &copies, 0..) |*view, *copy, i| {
        view.* = try v.views.view(.{ .texture = .{ .handle = @intFromPtr(texture), .layer = @intCast(i) } }, 0);
        copy.* = try v.next(view.*, null);
        const read = try v.views.read(testing.allocator, copy.*);
        defer testing.allocator.free(read.pixels);
        try testing.expectEqualSlices(u8, @ptrCast(all[i * side * side ..][0 .. side * side]), read.pixels);
    }
    defer for (shown.sides, copies) |view, copy| {
        copy.release();
        view.release();
    }
    // A layer past the end is the last one
    const past = try v.views.view(.{ .texture = .{ .handle = @intFromPtr(texture), .layer = 9 } }, 0);
    defer past.release();
    const last = try v.next(past, null);
    defer last.release();
    const read = try v.views.read(testing.allocator, last);
    defer testing.allocator.free(read.pixels);
    try testing.expectEqual(200, read.pixels[0]);

    var picture: root.d3d11.Viewer.CubePicture = .{};
    defer picture.deinit();
    const size: [2]u32 = .{ 200, 120 };
    const room: [2]f32 = .{ 200, 120 };
    for ([_]root.Cube{
        .{},
        .{ .yaw = 0.7, .pitch = -0.4, .field = 2 },
        .{ .yaw = -2.2, .pitch = 1.3, .flip = true },
        .{ .yaw = 0.7, .pitch = -0.4, .up = .{ 0, 0, 1 } },
        .{ .shape = .unfolded, .up = .{ 0, 0, -1 }, .at = root.Cube.fitted(.unfolded, room) },
        .{ .shape = .ball, .yaw = 1, .pitch = 0.5, .at = root.Cube.fitted(.ball, room) },
        .{ .shape = .unfolded, .at = root.Cube.fitted(.unfolded, room) },
        .{ .shape = .unfolded, .flip = true, .at = .{ .from = .{ -0.5, 0.25 }, .whole = .{ 2, 2.5 } } },
    }) |how| {
        shown.how = how;
        const view = picture.show(&v.viewer, testing.allocator, &shown, copies, size);
        const is = try v.pixelsOf(view);
        defer testing.allocator.free(is);
        const around = how.around(room, side);
        var wrong: usize = 0;
        var lines: usize = 0;
        for (is, 0..) |got, i| {
            const spot = root.Cube.spotAt(&around, .{ @as(f32, @floatFromInt(i % size[0])) + 0.5, @as(f32, @floatFromInt(i / size[0])) + 0.5 }) orelse {
                // The ball's edge is smooth
                if (got[3] > 140) wrong += 1;
                continue;
            };
            // On an edge between two, either is right
            const on_line = for (spot.at) |part| {
                if (@abs(part * side - @round(part * side)) < 0.001) break true;
            } else false;
            if (on_line) {
                lines += 1;
                continue;
            }
            const at = spot.pixel(side);
            const want = all[spot.side * side * side + at[1] * side + at[0]];
            for (want[0..3], got[0..3]) |w, g| if (@abs(@as(i32, w) - g) > 1) {
                wrong += 1;
                break;
            }
        }
        // Rounding can put a few on the next pixel
        if (wrong > is.len / 100) {
            std.debug.print("{d} of {d} are wrong for {any}\n", .{ wrong, is.len, how });
            return error.WrongPixels;
        }
        try testing.expect(lines < is.len / 4);
    }

    // All sides share one range, so the last is the brightest
    shown.how = .{ .shape = .unfolded, .at = root.Cube.fitted(.unfolded, room) };
    shown.look = .{ .stretch = true, .channels = .{ true, false, false, false } };
    const is = try v.pixelsOf(picture.show(&v.viewer, testing.allocator, &shown, copies, size));
    defer testing.allocator.free(is);
    const around = shown.how.around(room, side);
    for (is, 0..) |got, i| {
        const spot = root.Cube.spotAt(&around, .{ @as(f32, @floatFromInt(i % size[0])) + 0.5, @as(f32, @floatFromInt(i / size[0])) + 0.5 }) orelse continue;
        const want: f32 = @as(f32, @floatFromInt(spot.side * 40)) / 252 * 255;
        try testing.expectApproxEqAbs(want, @as(f32, @floatFromInt(got[0])), 2);
    }
}
