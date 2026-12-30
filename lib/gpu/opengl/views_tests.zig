//! What `Views` show of an OpenGL game's textures, and what's shared of what it draws on.

const std = @import("std");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const Viewing = @import("../viewing.zig");
const calls = @import("calls.zig");
const opengl = @import("root.zig");

const testing = std.testing;
const a = testing.allocator;
const gl = calls.gl;
const integer = calls.integer;
const Shared = root.Shared;
const Halves = Viewing.Halves;
const colors = Viewing.colors;
const ends = Viewing.ends;
const greys = Viewing.greys;

test "what OpenGL copied is there at D3D11's fence, however busy it is" {
    try copiedWhileBusy(.fence);
}

test "what OpenGL copied is there once a step says so, however busy it is" {
    try copiedWhileBusy(.step);
}

fn copiedWhileBusy(by: enum { fence, step }) !void {
    var game = try gameOf();
    defer game.destroy();
    const s: *opengl.Device = try .create(a, game.handles().opengl.context);
    defer s.release();
    var reader: root.d3d11.Viewer.Reader = .{};
    defer reader.deinit();
    const busy = bound(Gl.GL_TEXTURE_2D);
    defer drop(busy);
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, Gl.GL_RGBA8, 2048, 2048, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, null);
    var why: root.Unsupported = .empty;
    var waited: usize = 0;
    for (0..30) |i| {
        const red: u8 = if (i % 2 == 0) 255 else 0;
        for (0..30) |_| proc("glGenerateMipmap")(Gl.GL_TEXTURE_2D);
        try game.paint(.{ @floatFromInt(red / 255), 0, 0, 1 });
        const x = try s.shareFrame(game.shown(root.Shown).size, &why);
        defer x.release();
        const at = try s.send();
        s.shares.sent(x, at);
        switch (by) {
            .fence => {
                if (!x.hasArrived()) waited += 1;
                while (!x.hasArrived()) os.thread.sleepMs(1);
            },
            .step => {
                if (!x.isReady()) waited += 1;
                while (!x.isReady()) try s.step();
                if (s.sharing.?.dx) |*dx| try testing.expect(dx.fence.reached() >= at);
            },
        }
        const read = try reader.read(a, a, x);
        defer a.free(read.pixels);
        try testing.expectEqual(red, @max(read.pixels[0], read.pixels[2]));
    }
    // How often depends on the card
    try testing.expect(waited > 0);
}

fn proc(comptime name: [:0]const u8) calls.FnOf(name) {
    return calls.procOf(name).?;
}

fn gameOf() !Game {
    var game: Game = try .create(.opengl);
    if (opengl.canShare()) return game;
    game.destroy();
    return error.SkipZigTest;
}

/// A new texture that's bound to `target`.
fn bound(target: u32) u32 {
    var name: u32 = 0;
    gl("glGenTextures")(1, &name);
    gl("glBindTexture")(target, name);
    return name;
}

fn drop(name: u32) void {
    var x = name;
    gl("glDeleteTextures")(1, &x);
}

fn fill(comptime T: type, internal: u32, channels: u32, kind: u32, values: [2]T) !u32 {
    const all = try Viewing.pixels(T, values);
    defer a.free(all);
    const name = bound(Gl.GL_TEXTURE_2D);
    // One the game can't draw with yet, as it's to have more levels
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, @intCast(internal), 256, 128, 0, channels, kind, all.ptr);
    try calls.check();
    return name;
}

/// As `fill`, in blocks.
fn fillBlocks(comptime size: usize, internal: u32, values: [2][size]u8) !u32 {
    const name = bound(Gl.GL_TEXTURE_2D);
    // The first is one that isn't looked at
    for (0..7) |l| {
        const wide = @max(@as(usize, 64) >> @intCast(l), 1);
        const high = @max(@as(usize, 32) >> @intCast(l), 1);
        const all = try a.alloc([size]u8, wide * high);
        defer a.free(all);
        for (all, 0..) |*b, i| b.* = values[if (l == 1) 0 else @intFromBool((i % wide >= wide / 2) != (i / wide < high / 2))];
        proc("glCompressedTexImage2D")(Gl.GL_TEXTURE_2D, @intCast(l), internal, @intCast(@as(usize, 256) >> @intCast(l)), @intCast(@as(usize, 128) >> @intCast(l)), 0, @intCast(all.len * size), all.ptr);
    }
    try calls.check();
    return name;
}

fn checkAll(is_direct: bool) !void {
    var game = try gameOf();
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    v.device = try .create(a, game.handles());
    v.device.?.opengl.is_direct = is_direct;
    const rgba = Gl.GL_RGBA;
    const byte = Gl.GL_UNSIGNED_BYTE;
    const plain = [2]u32{ 0xFF0000FF, 0x40408000 };
    const exact = [2][]const u8{ &.{ 0, 0x80, 0x40, 0x40 }, &.{ 0, 0x80, 0x40, 0x40 } };
    const bright = [2][4]f32{ .{ 0, 0, 0, 1 }, .{ 60000, 60000, 60000, 1 } };
    const some = [2]f32{ 0.25, 0.5 };
    const whole = [2][4]u32{ .{ 3, 3, 3, 1 }, .{ 100, 100, 100, 1 } };
    const signed = [2][4]i32{ .{ -100, -100, -100, 1 }, .{ 100, 100, 100, 1 } };
    const red = [8]u8{ 0, 0xF8, 0, 0xF8, 0, 0, 0, 0 };
    const green = [8]u8{ 8, 4, 8, 4, 0, 0, 0, 0 };
    // As close as 5 and 6 bits come
    const fewer: Halves = .{ colors[0], .{ 0, 130, 66, 255 } };
    const cases = [_]struct { []const u8, u32, Halves, ?[2][]const u8 }{
        .{ "RGBA8", try fill(u32, Gl.GL_RGBA8, rgba, byte, plain), colors, exact },
        .{ "SRGB8_ALPHA8", try fill(u32, Gl.GL_SRGB8_ALPHA8, rgba, byte, plain), colors, exact },
        .{ "SRGB8", try fill(u32, Gl.GL_SRGB8, rgba, byte, plain), colors, null },
        .{ "RGB8", try fill(u32, Gl.GL_RGB8, rgba, byte, plain), colors, .{ &.{ 0, 0x80, 0x40, 0xFF }, &.{ 0, 0x80, 0x40, 0xFF } } },
        .{ "RGB5", try fill(u32, Gl.GL_RGB5, rgba, byte, plain), fewer, null },
        .{ "RGB10_A2", try fill(u32, Gl.GL_RGB10_A2, rgba, byte, plain), colors, null },
        .{ "RGBA16", try fill(u32, Gl.GL_RGBA16, rgba, byte, plain), colors, null },
        .{ "RGBA8_SNORM", try fill([4]f32, Gl.GL_RGBA8_SNORM, rgba, Gl.GL_FLOAT, .{ @splat(0), @splat(1) }), ends, null },
        .{ "RGBA16_SNORM", try fill([4]f32, Gl.GL_RGBA16_SNORM, rgba, Gl.GL_FLOAT, .{ @splat(0), @splat(1) }), ends, null },
        .{ "R8", try fill(u8, Gl.GL_R8, Gl.GL_RED, byte, .{ 0x40, 0xC0 }), greys, .{ &.{0xC0}, &.{0xC0} } },
        .{ "LUMINANCE8", try fill(u8, Gl.GL_LUMINANCE8, Gl.GL_LUMINANCE, byte, .{ 0x40, 0xC0 }), greys, null },
        .{ "LUMINANCE", try fill(u8, Gl.GL_LUMINANCE, Gl.GL_LUMINANCE, byte, .{ 0x40, 0xC0 }), greys, null },
        .{ "INTENSITY8", try fill(u8, Gl.GL_INTENSITY8, Gl.GL_LUMINANCE, byte, .{ 0x40, 0xC0 }), greys, null },
        .{ "RGBA16F", try fill([4]f32, Gl.GL_RGBA16F, rgba, Gl.GL_FLOAT, bright), ends, null },
        .{ "RGB16F", try fill([4]f32, Gl.GL_RGB16F, rgba, Gl.GL_FLOAT, bright), ends, null },
        .{ "RGBA32F", try fill([4]f32, Gl.GL_RGBA32F, rgba, Gl.GL_FLOAT, bright), ends, .{ std.mem.asBytes(&bright[1]), std.mem.asBytes(&bright[1]) } },
        .{ "RGB32F", try fill([4]f32, Gl.GL_RGB32F, rgba, Gl.GL_FLOAT, bright), ends, .{ std.mem.asBytes(&bright[1]), std.mem.asBytes(&bright[1]) } },
        .{ "R11F_G11F_B10F", try fill([4]f32, Gl.GL_R11F_G11F_B10F, rgba, Gl.GL_FLOAT, bright), ends, null },
        .{ "RGB9_E5", try fill([4]f32, Gl.GL_RGB9_E5, rgba, Gl.GL_FLOAT, bright), ends, null },
        .{ "R16F", try fill(f32, Gl.GL_R16F, Gl.GL_RED, Gl.GL_FLOAT, .{ 0, 60000 }), ends, null },
        .{ "R32F", try fill(f32, Gl.GL_R32F, Gl.GL_RED, Gl.GL_FLOAT, some), ends, .{ std.mem.asBytes(&some[1]), std.mem.asBytes(&some[1]) } },
        .{ "R32UI", try fill(u32, Gl.GL_R32UI, Gl.GL_RED_INTEGER, Gl.GL_UNSIGNED_INT, .{ 7, 70000 }), ends, .{ &.{ 0x70, 0x11, 1, 0 }, &.{ 0x70, 0x11, 1, 0 } } },
        .{ "R32I", try fill(i32, Gl.GL_R32I, Gl.GL_RED_INTEGER, Gl.GL_INT, .{ -7, 7 }), ends, null },
        .{ "RGBA8UI", try fill([4]u32, Gl.GL_RGBA8UI, Gl.GL_RGBA_INTEGER, Gl.GL_UNSIGNED_INT, whole), ends, .{ &.{ 100, 100, 100, 1 }, &.{ 100, 100, 100, 1 } } },
        .{ "RGB10_A2UI", try fill([4]u32, Gl.GL_RGB10_A2UI, Gl.GL_RGBA_INTEGER, Gl.GL_UNSIGNED_INT, whole), ends, null },
        .{ "RGB8UI", try fill([4]u32, Gl.GL_RGB8UI, Gl.GL_RGBA_INTEGER, Gl.GL_UNSIGNED_INT, whole), ends, null },
        .{ "RGB32UI", try fill([4]u32, Gl.GL_RGB32UI, Gl.GL_RGBA_INTEGER, Gl.GL_UNSIGNED_INT, whole), ends, null },
        .{ "RGBA16I", try fill([4]i32, Gl.GL_RGBA16I, Gl.GL_RGBA_INTEGER, Gl.GL_INT, signed), ends, null },
        .{ "RGB16I", try fill([4]i32, Gl.GL_RGB16I, Gl.GL_RGBA_INTEGER, Gl.GL_INT, signed), ends, null },
        .{ "DEPTH_COMPONENT16", try fill(f32, Gl.GL_DEPTH_COMPONENT16, Gl.GL_DEPTH_COMPONENT, Gl.GL_FLOAT, some), ends, null },
        .{ "DEPTH_COMPONENT24", try fill(f32, Gl.GL_DEPTH_COMPONENT24, Gl.GL_DEPTH_COMPONENT, Gl.GL_FLOAT, some), ends, null },
        .{ "DEPTH_COMPONENT32F", try fill(f32, Gl.GL_DEPTH_COMPONENT32F, Gl.GL_DEPTH_COMPONENT, Gl.GL_FLOAT, some), ends, .{ std.mem.asBytes(&some[1]), std.mem.asBytes(&some[1]) } },
        .{ "DEPTH24_STENCIL8", try fill(u32, Gl.GL_DEPTH24_STENCIL8, Gl.GL_DEPTH_STENCIL, Gl.GL_UNSIGNED_INT_24_8, .{ 0x40000001, 0x80000002 }), ends, null },
        .{ "DEPTH32F_STENCIL8", try fill([2]u32, Gl.GL_DEPTH32F_STENCIL8, Gl.GL_DEPTH_STENCIL, Gl.GL_FLOAT_32_UNSIGNED_INT_24_8_REV, .{ .{ @bitCast(some[0]), 1 }, .{ @bitCast(some[1]), 2 } }), ends, null },
        .{ "BC1", try fillBlocks(8, Gl.GL_COMPRESSED_RGBA_S3TC_DXT1_EXT, .{ red, green }), fewer, .{ &green, &green } },
        .{ "BC3 sRGB", try fillBlocks(16, Gl.GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT, .{ @as([8]u8, @splat(0xFF)) ++ red, @as([8]u8, @splat(0xFF)) ++ green }), fewer, null },
        .{ "BC4", try fillBlocks(8, Gl.GL_COMPRESSED_RED_RGTC1, .{ .{ 0x40, 0x40, 0, 0, 0, 0, 0, 0 }, .{ 0xC0, 0xC0, 0, 0, 0, 0, 0, 0 } }), greys, null },
        .{ "ETC2", try fillBlocks(8, Gl.GL_COMPRESSED_RGB8_ETC2, .{ .{ 0xFF, 0, 0, 0, 0, 0, 0, 0 }, .{ 0, 0x88, 0x44, 0, 0, 0, 0, 0 } }), .{ .{ 255, 2, 2, 255 }, .{ 2, 138, 70, 255 } }, null },
    };
    defer for (cases) |c| drop(c[1]);
    const names = [_]u32{ Gl.GL_TEXTURE_BINDING_2D, Gl.GL_READ_FRAMEBUFFER_BINDING, Gl.GL_DRAW_FRAMEBUFFER_BINDING, Gl.GL_READ_BUFFER, Gl.GL_CURRENT_PROGRAM, Gl.GL_PIXEL_PACK_BUFFER_BINDING, Gl.GL_RENDERBUFFER_BINDING, Gl.GL_PACK_ALIGNMENT };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var before: [names.len]u32 = undefined;
        for (names, &before) |name, *x| x.* = integer(name);
        const is_data = std.meta.eql(c[2], ends);
        try v.check(.{ .source = c[1], .want = c[2], .is_data = is_data, .exact = c[3] });
        if (std.mem.startsWith(u8, c[0], "BC")) for ([_]u32{ 2, 5 }) |l| try v.check(.{ .source = c[1], .want = c[2], .level = l, .size = .{ @as(u32, 256) >> @intCast(l), @as(u32, 128) >> @intCast(l) } });
        for (names, before) |name, x| try testing.expectEqual(x, integer(name));
        try testing.expectEqual(0, gl("glGetError")());
        for (v.device.?.opengl.shares.all.items) |o| try testing.expectEqual(is_direct, o.held.as == .object);
    }
}

test "an OpenGL game's textures, solid, with depths and whole numbers stretched" {
    try checkAll(true);
}

test "an OpenGL game's textures through memory, where the driver shares none" {
    try checkAll(false);
}

/// The bytes of what `s` has, once it's there.
fn bytesOf(device: root.Device, s: *Shared) ![]u8 {
    device.sent(s, try device.send(&.{}));
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (!s.isReady() and os.time.nanos() < until) : (os.thread.sleepMs(1)) try device.step();
    var reader: root.d3d11.Viewer.Reader = .{};
    defer reader.deinit();
    return (try reader.read(a, a, s)).pixels;
}

/// That a part of a texture has `want` first and last.
fn expectPart(device: root.Device, name: u32, part: Shared.Part, want: [2]u32) !void {
    var why: root.Unsupported = .empty;
    const s = device.share(.{ .handle = name, .states = .{ .all = .{ .access = 0 } } }, part, &why) catch |err| {
        std.debug.print("{t}: {f}\n", .{ err, why });
        return err;
    };
    defer s.release();
    try expectShared(device, s, want);
}

fn expectShared(device: root.Device, s: *Shared, want: [2]u32) !void {
    const got = try bytesOf(device, s);
    defer a.free(got);
    const is = [2]u32{ std.mem.readInt(u32, got[0..4], .little), std.mem.readInt(u32, got[got.len - 4 ..][0..4], .little) };
    // Fewer bits only come close
    if (s.of.isData()) return for (want, is) |w, i| try testing.expectApproxEqAbs(@as(f32, @bitCast(w)), @as(f32, @bitCast(i)), 0.0001);
    try testing.expectEqual(want, is);
}

fn expectTarget(device: root.Device, from: opengl.Target, want: [2]u32) !void {
    var why: root.Unsupported = .empty;
    const s = device.opengl.shareTarget(from, &why) catch |err| {
        std.debug.print("{t}: {f}\n", .{ err, why });
        return err;
    };
    defer s.release();
    try expectShared(device, s, want);
}

test "a layer, a face or a slice of an OpenGL game's textures, of any level" {
    var game = try gameOf();
    defer game.destroy();
    const device: root.Device = try .create(a, game.handles());
    defer device.release();
    // Level 0 is 8 across, each layer has its level and number, and each row its own number
    for ([_]u32{ Gl.GL_TEXTURE_2D_ARRAY, Gl.GL_TEXTURE_3D, Gl.GL_TEXTURE_CUBE_MAP, Gl.GL_TEXTURE_CUBE_MAP_ARRAY }) |target| for ([_]u32{ Gl.GL_RGBA8, Gl.GL_LUMINANCE8_ALPHA8 }) |internal| {
        errdefer std.debug.print("target 0x{x}, format 0x{x}\n", .{ target, internal });
        const name = bound(target);
        defer drop(name);
        const is_plain = internal == Gl.GL_RGBA8;
        const layers: u32 = if (target == Gl.GL_TEXTURE_CUBE_MAP) 6 else 12;
        for (0..2) |l| {
            const side = @as(u32, 8) >> @intCast(l);
            const deep = if (target == Gl.GL_TEXTURE_3D) layers >> @intCast(l) else layers;
            var all: [12 * 64][4]u8 = undefined;
            for (0..deep) |z| for (0..side) |y| for (0..side) |x| {
                all[(z * side + y) * side + x] = .{ @intCast(z), @intCast(z), @intCast(z), @intCast(l * 16 + y) };
            };
            if (target == Gl.GL_TEXTURE_CUBE_MAP) {
                for (0..6) |z| gl("glTexImage2D")(Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + @as(u32, @intCast(z)), @intCast(l), @intCast(internal), @intCast(side), @intCast(side), 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &all[z * side * side]);
            } else proc("glTexImage3D")(target, @intCast(l), @intCast(internal), @intCast(side), @intCast(side), @intCast(deep), 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &all);
        }
        try calls.check();
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, 5 }, .{ 1, 0 }, .{ 1, 4 } }) |at| {
            errdefer std.debug.print("level {d}, layer {d}\n", .{ at[0], at[1] });
            const first = std.mem.readInt(u32, &.{ @intCast(at[1]), @intCast(at[1]), @intCast(at[1]), @intCast(at[0] * 16) }, .little);
            try expectPart(device, name, .{ .level = .{ .at = at[0] }, .layer = at[1] }, .{ first, first + (((@as(u32, 8) >> @intCast(at[0])) - 1) << 24) });
        }
        // Its last is as far as it goes
        if (is_plain) try expectPart(device, name, .{ .layer = 100 }, .{ (layers - 1) * 0x10101, (layers - 1) * 0x10101 + (7 << 24) });
        try testing.expectEqual(0, gl("glGetError")());
    };
    const name = bound(Gl.GL_TEXTURE_RECTANGLE);
    defer drop(name);
    var two = [2]u32{ 0x11223344, 0x55667788 };
    gl("glTexImage2D")(Gl.GL_TEXTURE_RECTANGLE, 0, Gl.GL_RGBA8, 1, 2, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &two);
    try expectPart(device, name, .{}, two);
}

test "a shared OpenGL texture's bytes are those the game's reads give, and one that's only alpha is grey" {
    var game = try gameOf();
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    const device: root.Device = try .create(a, game.handles());
    v.device = device;
    var all: [16 * 8]u32 = undefined;
    for (&all, 0..) |*x, i| x.* = @intCast(i * 0x01020304);
    const name = bound(Gl.GL_TEXTURE_2D);
    defer drop(name);
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, Gl.GL_RGBA8, 16, 8, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &all);
    var why: root.Unsupported = .empty;
    const texture: root.Texture = .{ .handle = name, .states = .{ .all = .{ .access = 0 } } };
    const s = try device.share(texture, .{}, &why);
    defer s.release();
    const got = try bytesOf(device, s);
    defer a.free(got);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&all), got);

    const alpha = try fill(u8, Gl.GL_ALPHA8, Gl.GL_ALPHA, Gl.GL_UNSIGNED_BYTE, .{ 0x40, 0xC0 });
    defer drop(alpha);
    const x = try v.views.view(.{ .texture = .{ .handle = alpha } }, 0);
    defer x.release();
    const there = try v.next(x, null);
    defer there.release();
    for (greys, try v.shown(x, there, .{})) |want, is| try Viewing.close(want, is);
}

const bottom = [4]f32{ 1, 0, 0, 1 };
const top = [4]f32{ 0, 0, 1, 1 };
const upright = [2]u32{ 0xFFFF0000, 0xFF0000FF };
const depths = [2]u32{ @bitCast(@as(f32, 0.5)), @bitCast(@as(f32, 0.25)) };

/// What's drawn on is 64 by 32 at least, and its bottom half gets another color and depth.
fn drawHalves() void {
    const what = Gl.GL_COLOR_BUFFER_BIT | Gl.GL_DEPTH_BUFFER_BIT;
    gl("glClearColor")(top[0], top[1], top[2], top[3]);
    gl("glClearDepth")(0.5);
    gl("glClear")(what);
    calls.turn(Gl.GL_SCISSOR_TEST, true);
    gl("glScissor")(0, 0, 4096, 16);
    gl("glClearColor")(bottom[0], bottom[1], bottom[2], bottom[3]);
    gl("glClearDepth")(0.25);
    gl("glClear")(what);
    calls.turn(Gl.GL_SCISSOR_TEST, false);
}

test "what an OpenGL game draws on, upright, with and without samples" {
    var game = try gameOf();
    defer game.destroy();
    const device: root.Device = try .create(a, game.handles());
    defer device.release();
    drawHalves();
    const size = game.shown(root.Shown).size;
    try expectTarget(device, .{ .back = .{ .size = size, .is_depth = false } }, upright);
    try expectTarget(device, .{ .back = .{ .size = size, .is_depth = true } }, depths);

    var frame: u32 = 0;
    proc("glGenFramebuffers")(1, &frame);
    defer proc("glDeleteFramebuffers")(1, &frame);
    proc("glBindFramebuffer")(Gl.GL_FRAMEBUFFER, frame);
    defer proc("glBindFramebuffer")(Gl.GL_FRAMEBUFFER, 0);
    for ([_]u32{ 0, 4 }) |samples| for ([_]u32{ Gl.GL_DEPTH_COMPONENT16, Gl.GL_DEPTH_COMPONENT24, Gl.GL_DEPTH_COMPONENT32F, Gl.GL_DEPTH24_STENCIL8, Gl.GL_DEPTH32F_STENCIL8 }) |depth| {
        errdefer std.debug.print("{d} samples, depth 0x{x}\n", .{ samples, depth });
        const formats = [2]u32{ Gl.GL_RGBA8, depth };
        const has_stencil = depth == Gl.GL_DEPTH24_STENCIL8 or depth == Gl.GL_DEPTH32F_STENCIL8;
        const places = [2]u32{ Gl.GL_COLOR_ATTACHMENT0, if (has_stencil) Gl.GL_DEPTH_STENCIL_ATTACHMENT else Gl.GL_DEPTH_ATTACHMENT };
        var buffers: [2]u32 = undefined;
        proc("glGenRenderbuffers")(2, &buffers[0]);
        defer proc("glDeleteRenderbuffers")(2, &buffers[0]);
        for (buffers, formats, places) |buffer, format, place| {
            proc("glBindRenderbuffer")(Gl.GL_RENDERBUFFER, buffer);
            proc("glRenderbufferStorageMultisample")(Gl.GL_RENDERBUFFER, @intCast(samples), format, 64, 32);
            proc("glFramebufferRenderbuffer")(Gl.GL_FRAMEBUFFER, place, Gl.GL_RENDERBUFFER, buffer);
        }
        drawHalves();
        try calls.check();
        try expectTarget(device, .{ .buffer = .{ .name = buffers[0], .size = .{ 64, 32 }, .format = formats[0] } }, upright);
        try expectTarget(device, .{ .buffer = .{ .name = buffers[1], .size = .{ 64, 32 }, .format = depth } }, depths);

        const target: u32 = if (samples == 0) Gl.GL_TEXTURE_2D_ARRAY else Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY;
        var textures: [2]u32 = undefined;
        for (&textures, formats, places) |*texture, format, place| {
            texture.* = bound(target);
            if (samples == 0) proc("glTexStorage3D")(target, 1, format, 64, 32, 3) else proc("glTexStorage3DMultisample")(target, @intCast(samples), format, 64, 32, 3, 1);
            proc("glFramebufferTextureLayer")(Gl.GL_FRAMEBUFFER, place, texture.*, 0, 2);
        }
        defer for (textures) |texture| drop(texture);
        drawHalves();
        try calls.check();
        for (textures, [_][2]u32{ upright, depths }) |texture, want| {
            try expectTarget(device, .{ .texture = .{ .name = texture, .level = 0, .layer = 2 } }, want);
            // As a texture its first row's its top one
            try expectPart(device, texture, .{ .layer = 2 }, .{ want[1], want[0] });
        }
        try testing.expectEqual(frame, integer(Gl.GL_READ_FRAMEBUFFER_BINDING));
        try testing.expectEqual(0, gl("glGetError")());
    };
}

test "an OpenGL game's multisampled textures of any format" {
    var game = try gameOf();
    defer game.destroy();
    var v: Viewing = try .init(&game);
    defer v.deinit();
    var frame: u32 = 0;
    proc("glGenFramebuffers")(1, &frame);
    defer proc("glDeleteFramebuffers")(1, &frame);
    const target = Gl.GL_TEXTURE_2D_MULTISAMPLE;
    for ([_]u32{ Gl.GL_RGBA8, Gl.GL_SRGB8_ALPHA8, Gl.GL_RGB5_A1, Gl.GL_RGB10_A2, Gl.GL_RGBA16, Gl.GL_RGBA16F, Gl.GL_R11F_G11F_B10F, Gl.GL_RGBA32F }) |format| {
        errdefer std.debug.print("format 0x{x}\n", .{format});
        const name = bound(target);
        defer drop(name);
        proc("glTexStorage2DMultisample")(target, 4, format, 256, 128, 1);
        proc("glBindFramebuffer")(Gl.GL_FRAMEBUFFER, frame);
        proc("glFramebufferTexture2D")(Gl.GL_FRAMEBUFFER, Gl.GL_COLOR_ATTACHMENT0, target, name, 0);
        gl("glClearColor")(0, 1, 0, 1);
        gl("glClear")(Gl.GL_COLOR_BUFFER_BIT);
        proc("glBindFramebuffer")(Gl.GL_FRAMEBUFFER, 0);
        try calls.check();
        const x = try v.views.view(.{ .texture = .{ .handle = name } }, 0);
        defer x.release();
        const s = try v.next(x, null);
        defer s.release();
        v.picture.deinit();
        for (try v.shown(x, s, .{ .clip = true })) |is| try Viewing.close(.{ 0, 255, 0, 255 }, is);
    }
}

test "an OpenGL texture that isn't one, and a device let go of after its game or with another's context" {
    var game = try gameOf();
    defer game.destroy();
    const device: root.Device = try .create(a, game.handles());
    var why: root.Unsupported = .not_2d;
    const none: root.Texture = .{ .handle = 12345, .states = .{ .all = .{ .access = 0 } } };
    try testing.expectError(error.Unsupported, device.share(none, .{}, &why));
    try testing.expectEqual(.empty, std.meta.activeTag(why));
    const line = bound(Gl.GL_TEXTURE_1D);
    defer drop(line);
    try testing.expectError(error.Unsupported, device.share(.{ .handle = line, .states = none.states }, .{}, &why));
    try testing.expectEqual(.not_2d, std.meta.activeTag(why));

    {
        var other: Game = try .create(.opengl);
        defer other.destroy();
        const its: root.Device = try .create(a, other.handles());
        const s = try its.shareFrame(other.handles(), other.shown(root.Shown), &why);
        defer s.release();
        try testing.expect(game.on.opengl.makeCurrent());
        // It isn't the current one
        try testing.expectError(error.Failed, its.shareFrame(other.handles(), other.shown(root.Shown), &why));
        try its.step();
        its.release();
        try testing.expectEqual(.gone, s.state.load(.acquire));
        try testing.expectEqual(game.handles().opengl.context, calls.current());
    }
    try testing.expect(game.on.opengl.makeCurrent());
    const s = try device.shareFrame(game.handles(), game.shown(root.Shown), &why);
    defer s.release();
    var gone: Game = try .create(.opengl);
    const last: root.Device = try .create(a, gone.handles());
    const x = try last.shareFrame(gone.handles(), gone.shown(root.Shown), &why);
    defer x.release();
    gone.destroy();
    last.release();
    try testing.expect(game.on.opengl.makeCurrent());
    device.release();
    try testing.expectEqual(0, gl("glGetError")());
}
