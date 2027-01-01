//! Tests reading an OpenGL game's textures, and that its state is put back.

const std = @import("std");
const Game = @import("lib_devices").Game;
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const calls = @import("calls.zig");

const testing = std.testing;
const a = testing.allocator;
const gl = calls.gl;

fn read(on: root.Device, texture: u32, which: root.Reading.Which) !root.Read {
    var why: root.Unsupported = .empty;
    errdefer std.debug.print("{f}\n", .{why});
    return root.Reading.now(a, on, .{ .handle = texture, .states = .{ .all = .{ .access = 0 } } }, which, &why);
}

test "an OpenGL game's textures read back, with what it had set as it was" {
    var game: Game = try .create(.opengl);
    defer game.destroy();
    if (!root.opengl.canShare()) return error.SkipZigTest;
    const reader = try root.Device.create(a, game.handles());
    defer reader.release();
    var names: [2]u32 = @splat(0);
    gl("glGenTextures")(2, &names[0]);
    defer gl("glDeleteTextures")(2, &names[0]);
    var bytes: [16 * 8 * 4 + 8 * 4 * 4]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, names[0]);
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, Gl.GL_RGBA8, 16, 8, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &bytes);
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 1, Gl.GL_RGBA8, 8, 4, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &bytes[16 * 8 * 4]);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, names[1]);
    gl("glPixelStorei")(Gl.GL_PACK_ROW_LENGTH, 40);
    gl("glPixelStorei")(Gl.GL_PACK_ALIGNMENT, 8);

    const all = try read(reader, names[0], .{});
    defer a.free(all.pixels);
    try testing.expectEqual([3]u32{ 16, 8, 2 }, [3]u32{ all.width, all.height, all.levels });
    try testing.expectEqualSlices(u8, &bytes, all.pixels);
    const small = try read(reader, names[0], .{ .largest = 8 });
    defer a.free(small.pixels);
    try testing.expectEqualSlices(u8, bytes[16 * 8 * 4 ..], small.pixels);
    try testing.expectEqual([3]u32{ names[1], 40, 8 }, [3]u32{ calls.integer(Gl.GL_TEXTURE_BINDING_2D), calls.integer(Gl.GL_PACK_ROW_LENGTH), calls.integer(Gl.GL_PACK_ALIGNMENT) });
    try testing.expectEqual(0, gl("glGetError")());

    // Named, but never filled
    var why: root.Unsupported = .not_2d;
    try testing.expectError(error.Unsupported, root.Reading.now(a, reader, .{ .handle = names[1], .states = .{ .all = .{ .access = 0 } } }, .{}, &why));
    try testing.expectEqual(.empty, std.meta.activeTag(why));
}

test "an OpenGL game's cube reads back whole" {
    var game: Game = try .create(.opengl);
    defer game.destroy();
    if (!root.opengl.canShare()) return error.SkipZigTest;
    const reader = try root.Device.create(a, game.handles());
    defer reader.release();
    var name: u32 = 0;
    gl("glGenTextures")(1, &name);
    defer gl("glDeleteTextures")(1, &name);
    var bytes: [6 * 4 * 4 * 4]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 3);
    gl("glBindTexture")(Gl.GL_TEXTURE_CUBE_MAP, name);
    for (0..6) |i| gl("glTexImage2D")(@intCast(Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + i), 0, Gl.GL_RGBA8, 4, 4, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &bytes[i * 64]);
    const cube = try read(reader, name, .{ .is_cube = true });
    defer a.free(cube.pixels);
    try testing.expect(cube.is_cube);
    try testing.expectEqualSlices(u8, &bytes, cube.pixels);
}

test "an OpenGL game's compressed and depth textures read back" {
    var game: Game = try .create(.opengl);
    defer game.destroy();
    if (!game.on.opengl.hasDriver()) return error.SkipZigTest;
    const reader = try root.Device.create(a, game.handles());
    defer reader.release();
    var names: [2]u32 = @splat(0);
    gl("glGenTextures")(2, &names[0]);
    defer gl("glDeleteTextures")(2, &names[0]);
    var blocks: [32]u8 = undefined;
    for (&blocks, 0..) |*b, i| b.* = @intCast(i);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, names[0]);
    calls.procOf("glCompressedTexImage2D").?(Gl.GL_TEXTURE_2D, 0, Gl.GL_COMPRESSED_RGBA_S3TC_DXT5_EXT, 8, 4, 0, blocks.len, &blocks);
    const got = try read(reader, names[0], .{});
    defer a.free(got.pixels);
    try testing.expectEqual(.bc3_unorm, got.format);
    try testing.expectEqualSlices(u8, &blocks, got.pixels);

    var depths: [8 * 4]f32 = @splat(0.25);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, names[1]);
    gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, Gl.GL_DEPTH_COMPONENT24, 8, 4, 0, Gl.GL_DEPTH_COMPONENT, Gl.GL_FLOAT, &depths);
    const depth = try read(reader, names[1], .{});
    defer a.free(depth.pixels);
    try testing.expectEqual(.r32_sfloat, depth.format);
    for (std.mem.bytesAsSlice(f32, depth.pixels)) |v| try testing.expectApproxEqAbs(0.25, v, 0.0001);
}

test "what an OpenGL game runs is timed" {
    var game: Game = try .create(.opengl);
    defer game.destroy();
    const reader = try root.Device.create(a, game.handles());
    defer reader.release();
    const clock = root.Clock.create(reader) catch |err| return if (err == error.Unsupported) error.SkipZigTest else err;
    defer clock.destroy();
    try testing.expectEqual(null, clock.opengl.mark({}));
    try clock.opengl.begin();
    const from = clock.opengl.mark({}).?;
    try game.paint(.{ 1, 0, 0, 1 });
    const to = clock.opengl.mark({}).?;
    const times = try clock.read(&.{ from, to });
    defer times.drop();
    try testing.expect(times.wait(5000));
    const nanos = try times.get(a);
    defer a.free(nanos);
    try testing.expect(nanos[from] != 0 and nanos[to] >= nanos[from]);
}
