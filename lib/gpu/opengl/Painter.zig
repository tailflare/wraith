//! Draws on OpenGL frames with 1.1's fixed functions, in a context of ours. No HDR.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const calls = @import("calls.zig");
const Context = @import("Context.zig");

const Failure = root.Failure;
const Vertex = drawing.Vertex;
const Painter = @This();
const gl = calls.gl;

on: Context,
separate: ?calls.FnOf("glBlendFuncSeparate"),

/// `handles` are the game's.
pub fn init(_: std.mem.Allocator, handles: anytype) Failure!Painter {
    const on: Context = try .create(handles);
    errdefer on.destroy();
    const before = try on.enter();
    defer before.restore();
    return .{ .on = on, .separate = calls.procOf("glBlendFuncSeparate") };
}

/// Its textures go with its context.
pub fn deinit(p: *Painter) void {
    p.on.destroy();
}

/// It holds none of the game's.
pub fn letGo(_: *Painter) void {}

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    const before = try p.on.enter();
    defer before.restore();
    var texture: u32 = 0;
    gl("glGenTextures")(1, &texture);
    if (texture == 0) return error.Failed;
    errdefer gl("glDeleteTextures")(1, &texture);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, texture);
    defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, 0);
    filter(if (levels.len > 1) Gl.GL_LINEAR_MIPMAP_LINEAR else Gl.GL_LINEAR, Gl.GL_LINEAR);
    set(Gl.GL_TEXTURE_WRAP_S, Gl.GL_CLAMP_TO_EDGE);
    set(Gl.GL_TEXTURE_WRAP_T, Gl.GL_CLAMP_TO_EDGE);
    // Else it needs every level down to one pixel
    if (levels.len > 1) set(Gl.GL_TEXTURE_MAX_LEVEL, @intCast(levels.len - 1));
    spaceRows(0);
    for (levels, 0..) |l, i| gl("glTexImage2D")(Gl.GL_TEXTURE_2D, @intCast(i), Gl.GL_RGBA8, @intCast(l.width), @intCast(l.height), 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, @constCast(l.data));
    try calls.check();
    return texture;
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(p: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const before = try p.on.enter();
    defer before.restore();
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, @intCast(texture));
    defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, 0);
    spaceRows(pitch / 4);
    gl("glTexSubImage2D")(Gl.GL_TEXTURE_2D, 0, @intCast(at.x), @intCast(at.y), @intCast(at.width), @intCast(at.height), Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, @constCast(pixels));
    try calls.check();
}

pub fn destroy(p: *Painter, texture: drawing.Texture) void {
    const before = p.on.enter() catch return;
    defer before.restore();
    var name: u32 = @intCast(texture);
    gl("glDeleteTextures")(1, &name);
}

fn set(name: u32, to: i32) void {
    gl("glTexParameteri")(Gl.GL_TEXTURE_2D, name, to);
}

/// How the bound texture is drawn smaller and bigger than it is.
fn filter(smaller: i32, bigger: i32) void {
    set(Gl.GL_TEXTURE_MIN_FILTER, smaller);
    set(Gl.GL_TEXTURE_MAG_FILTER, bigger);
}

/// How many pixels each row is from the last, or 0 for the image's width.
fn spaceRows(length: u32) void {
    gl("glPixelStorei")(Gl.GL_UNPACK_ALIGNMENT, 1);
    gl("glPixelStorei")(Gl.GL_UNPACK_ROW_LENGTH, @intCast(length));
}

/// Over the frame about to be shown.
pub fn draw(p: *Painter, handles: anytype, f: drawing.Frame) Failure!void {
    p.on.aim(handles);
    const before = try p.on.enter();
    defer before.restore();
    const h: i32 = @intCast(f.height);
    p.setPipeline(&f);
    defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, 0);
    for (f.lists) |l| {
        // Each on its own, as indices can't be offset in 1.1
        const one: drawing.Frame = .{ .lists = &.{l}, .origin = f.origin, .scale = f.scale, .width = f.width, .height = f.height };
        var draws = one.draws();
        while (draws.next()) |d| {
            gl("glScissor")(d.cut[0], h - d.cut[3], d.cut[2] - d.cut[0], d.cut[3] - d.cut[1]);
            gl("glBindTexture")(Gl.GL_TEXTURE_2D, @intCast(d.texture));
            var smaller: i32 = undefined;
            if (d.sharp) {
                gl("glGetTexParameteriv")(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MIN_FILTER, &smaller);
                filter(Gl.GL_NEAREST, Gl.GL_NEAREST);
            }
            // It's the texture's, so it's put back for what else draws it
            defer if (d.sharp) filter(smaller, Gl.GL_LINEAR);
            const first: *Vertex = @constCast(&l.vertices[d.vertex]);
            gl("glVertexPointer")(2, Gl.GL_FLOAT, @sizeOf(Vertex), &first.pos);
            gl("glTexCoordPointer")(2, Gl.GL_FLOAT, @sizeOf(Vertex), &first.uv);
            gl("glColorPointer")(4, Gl.GL_UNSIGNED_BYTE, @sizeOf(Vertex), &first.color);
            gl("glDrawElements")(Gl.GL_TRIANGLES, @intCast(d.count), Gl.GL_UNSIGNED_INT, @constCast(&l.indices[d.first]));
        }
    }
    try calls.check();
}

/// Straight alpha over, textures by their vertices' colours, and nothing else.
fn setPipeline(p: *const Painter, f: *const drawing.Frame) void {
    gl("glViewport")(0, 0, @intCast(f.width), @intCast(f.height));
    for ([_]u32{ Gl.GL_LIGHTING, Gl.GL_CULL_FACE, Gl.GL_DEPTH_TEST, Gl.GL_STENCIL_TEST, Gl.GL_ALPHA_TEST, Gl.GL_FOG }) |name| calls.turn(name, false);
    for ([_]u32{ Gl.GL_BLEND, Gl.GL_SCISSOR_TEST, Gl.GL_TEXTURE_2D }) |name| calls.turn(name, true);
    if (p.separate) |blend| blend(Gl.GL_SRC_ALPHA, Gl.GL_ONE_MINUS_SRC_ALPHA, Gl.GL_ONE, Gl.GL_ONE_MINUS_SRC_ALPHA) else gl("glBlendFunc")(Gl.GL_SRC_ALPHA, Gl.GL_ONE_MINUS_SRC_ALPHA);
    gl("glPolygonMode")(Gl.GL_FRONT_AND_BACK, Gl.GL_FILL);
    gl("glShadeModel")(Gl.GL_SMOOTH);
    gl("glTexEnvi")(Gl.GL_TEXTURE_ENV, Gl.GL_TEXTURE_ENV_MODE, Gl.GL_MODULATE);
    for ([_]u32{ Gl.GL_TEXTURE, Gl.GL_MODELVIEW, Gl.GL_PROJECTION }) |matrix| {
        gl("glMatrixMode")(matrix);
        gl("glLoadIdentity")();
    }
    // Y down, as the vertices are
    const x: f64 = f.origin[0];
    const y: f64 = f.origin[1];
    gl("glOrtho")(x, x + @as(f64, @floatFromInt(f.width)) / f.scale, y + @as(f64, @floatFromInt(f.height)) / f.scale, y, -1, 1);
    for ([_]u32{ Gl.GL_VERTEX_ARRAY, Gl.GL_TEXTURE_COORD_ARRAY, Gl.GL_COLOR_ARRAY }) |array| gl("glEnableClientState")(array);
}
