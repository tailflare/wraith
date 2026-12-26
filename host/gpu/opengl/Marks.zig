//! What an OpenGL draw is given in place of the game's textures and colors.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const gpu = @import("lib_gpu");
const Bindings = @import("Bindings.zig");
const Replaced = @import("../Replaced.zig");

const calls = gpu.opengl.calls;
const gl = calls.gl;
const integer = calls.integer;
const isOn = calls.isOn;
const turn = calls.turn;

/// One magenta pixel, which what's marked is drawn with.
pub const Flat = struct {
    /// 0 until it's needed.
    name: u32 = 0,

    /// 0 if it can't be made.
    pub fn take(f: *Flat, b: *const Bindings) u32 {
        if (f.name != 0) return f.name;
        gl("glGenTextures")(1, &f.name);
        const room: Room = .take(b, f.name);
        defer room.restore(b);
        var magenta = [4]u8{ 255, 0, 255, 255 };
        gl("glTexImage2D")(Gl.GL_TEXTURE_2D, 0, Gl.GL_RGBA8, 1, 1, 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, &magenta);
        return f.name;
    }

    /// With the context current.
    pub fn drop(f: *Flat) void {
        if (f.name != 0) gl("glDeleteTextures")(1, &f.name);
        f.name = 0;
    }
};

/// Puts what's in place of the game's where those are. False if nothing is.
pub fn replace(b: *const Bindings, replaced: *Replaced) bool {
    if (!replaced.isAny()) return false;
    var any = false;
    for (b.textures.values(), 0..) |t, i| {
        if (t == 0 or std.mem.findScalar(u64, b.textures.values()[0..i], t) != null) continue;
        const one = replaced.get(t) orelse continue;
        defer one.release();
        const o = one.object(isSrgb(b, t), Making{ .b = b, .theirs = @intCast(t) }, makeTexture) orelse continue;
        b.swap(t, o.bound);
        any = true;
    }
    return any;
}

fn isSrgb(b: *const Bindings, texture: u64) bool {
    if (b.version < 21) return false;
    const theirs = integer(Gl.GL_TEXTURE_BINDING_2D);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, @intCast(texture));
    defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, theirs);
    var format: i32 = 0;
    gl("glGetTexLevelParameteriv")(Gl.GL_TEXTURE_2D, 0, Gl.GL_TEXTURE_INTERNAL_FORMAT, &format);
    return switch (format) {
        Gl.GL_SRGB, Gl.GL_SRGB8, Gl.GL_SRGB_ALPHA, Gl.GL_SRGB8_ALPHA8, 0x8C4C...0x8C4F, 0x8E8D => true,
        else => false,
    };
}

const Making = struct { b: *const Bindings, theirs: u32 };

/// Read as the game's is, as that's part of a texture here.
fn makeTexture(m: Making, pixels: *const Replaced.Picture, srgb: bool) ?Replaced.Object {
    const b = m.b;
    const as: struct { i32, u32 } = switch (pixels.format) {
        .r8g8b8a8_unorm => .{ if (srgb) Gl.GL_SRGB8_ALPHA8 else Gl.GL_RGBA8, Gl.GL_UNSIGNED_BYTE },
        .r16g16b16a16_sfloat => .{ Gl.GL_RGBA16F, Gl.GL_HALF_FLOAT },
        else => return null,
    };
    calls.clearErrors();
    var ours: u32 = 0;
    gl("glGenTextures")(1, &ours);
    const room: Room = .take(b, ours);
    defer room.restore(b);
    var levels = pixels.each();
    var i: i32 = 0;
    while (levels.next()) |l| : (i += 1) gl("glTexImage2D")(Gl.GL_TEXTURE_2D, i, as[0], @intCast(l.width), @intCast(l.height), 0, Gl.GL_RGBA, as[1], @constCast(l.bytes.ptr));
    if (b.version >= 12) gl("glTexParameteri")(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MAX_LEVEL, i - 1);
    for ([_]u32{ Gl.GL_TEXTURE_MIN_FILTER, Gl.GL_TEXTURE_MAG_FILTER, Gl.GL_TEXTURE_WRAP_S, Gl.GL_TEXTURE_WRAP_T }) |name| {
        var how: i32 = 0;
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, m.theirs);
        gl("glGetTexParameteriv")(Gl.GL_TEXTURE_2D, name, &how);
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, ours);
        gl("glTexParameteri")(Gl.GL_TEXTURE_2D, name, how);
    }
    calls.check() catch {
        gl("glDeleteTextures")(1, &ours);
        return null;
    };
    return .{ .handle = ours, .bound = ours, .free = freeTexture };
}

fn freeTexture(o: Replaced.Object) void {
    var name: u32 = @intCast(o.bound);
    gl("glDeleteTextures")(1, &name);
}

/// What the game had for filling a texture, with ours set.
const Room = struct {
    texture: u32,
    buffer: u32,
    were: [names.len]u32,

    const names = [_]u32{ Gl.GL_UNPACK_SWAP_BYTES, Gl.GL_UNPACK_ROW_LENGTH, Gl.GL_UNPACK_SKIP_ROWS, Gl.GL_UNPACK_SKIP_PIXELS };

    fn take(b: *const Bindings, texture: u32) Room {
        var x: Room = .{ .texture = integer(Gl.GL_TEXTURE_BINDING_2D), .buffer = 0, .were = undefined };
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, texture);
        if (b.version >= 21 and b.does.glBindBuffer != null) x.buffer = integer(Gl.GL_PIXEL_UNPACK_BUFFER_BINDING);
        if (x.buffer != 0) b.does.glBindBuffer.?(Gl.GL_PIXEL_UNPACK_BUFFER, 0);
        for (names, &x.were) |name, *was| {
            was.* = integer(name);
            gl("glPixelStorei")(name, 0);
        }
        return x;
    }

    fn restore(x: *const Room, b: *const Bindings) void {
        for (names, x.were) |name, was| gl("glPixelStorei")(name, @bitCast(was));
        if (x.buffer != 0) b.does.glBindBuffer.?(Gl.GL_PIXEL_UNPACK_BUFFER, x.buffer);
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, x.texture);
    }
};

/// What the game had for what a draw writes.
pub const Output = struct {
    masks: [most][4]u8 = @splat(@splat(0)),
    count: usize = 1,
    depth: u8 = 0,
    stencil: [2]u32 = @splat(0),
    logic: bool,
    op: u32,
    srgb: bool,

    const most = 16;

    pub fn take(b: *const Bindings) Output {
        var o: Output = .{ .logic = isOn(Gl.GL_COLOR_LOGIC_OP), .op = integer(Gl.GL_LOGIC_OP_MODE), .srgb = b.version >= 30 and isOn(Gl.GL_FRAMEBUFFER_SRGB) };
        if (b.version >= 30 and b.does.glColorMaski != null and b.does.glGetBooleani_v != null) {
            o.count = std.math.clamp(integer(Gl.GL_MAX_DRAW_BUFFERS), 1, most);
            for (o.masks[0..o.count], 0..) |*mask, i| b.does.glGetBooleani_v.?(Gl.GL_COLOR_WRITEMASK, @intCast(i), &mask[0]);
        } else gl("glGetBooleanv")(Gl.GL_COLOR_WRITEMASK, &o.masks[0][0]);
        gl("glGetBooleanv")(Gl.GL_DEPTH_WRITEMASK, &o.depth);
        o.stencil[0] = integer(Gl.GL_STENCIL_WRITEMASK);
        o.stencil[1] = if (b.does.glStencilMaskSeparate != null and b.version >= 20) integer(Gl.GL_STENCIL_BACK_WRITEMASK) else o.stencil[0];
        return o;
    }

    pub fn restore(o: *const Output, b: *const Bindings) void {
        o.colors(b, .{ true, true, true, true });
        o.depths(b);
        turn(Gl.GL_COLOR_LOGIC_OP, o.logic);
        gl("glLogicOp")(o.op);
        if (o.srgb) turn(Gl.GL_FRAMEBUFFER_SRGB, true);
    }

    fn depths(o: *const Output, b: *const Bindings) void {
        gl("glDepthMask")(o.depth);
        if (o.stencil[0] == o.stencil[1]) return gl("glStencilMask")(o.stencil[0]);
        b.does.glStencilMaskSeparate.?(Gl.GL_FRONT, o.stencil[0]);
        b.does.glStencilMaskSeparate.?(Gl.GL_BACK, o.stencil[1]);
    }

    /// Those of theirs that are in `which`.
    fn colors(o: *const Output, b: *const Bindings, which: [4]bool) void {
        for (o.masks[0..o.count], 0..) |theirs, i| {
            var mask: [4]u8 = undefined;
            for (&mask, theirs, which) |*to, x, on| to.* = if (on) x else 0;
            // All at once first, as some drivers then answer wrongly with one at a time
            if (i == 0) gl("glColorMask")(mask[0], mask[1], mask[2], mask[3]) else if (!std.meta.eql(theirs, o.masks[0])) b.does.glColorMaski.?(@intCast(i), mask[0], mask[1], mask[2], mask[3]);
        }
    }

    /// Nothing's written.
    pub fn hide(_: *const Output) void {
        gl("glColorMask")(0, 0, 0, 0);
        gl("glDepthMask")(0);
        gl("glStencilMask")(0);
    }

    /// For a draw that only takes the green out. False if it can't be drawn twice.
    pub fn clearGreen(o: *const Output, b: *const Bindings) bool {
        if (b.version >= 40 and integer(Gl.GL_TRANSFORM_FEEDBACK_ACTIVE) != 0) return false;
        if (isFloat(b)) return false;
        o.fill(Gl.GL_CLEAR);
        gl("glDepthMask")(0);
        gl("glStencilMask")(0);
        o.colors(b, .{ false, true, false, false });
        return true;
    }

    /// For one that fills the rest. A float target takes the game's own instead.
    pub fn setOthers(o: *const Output, b: *const Bindings) void {
        o.fill(Gl.GL_SET);
        o.depths(b);
        o.colors(b, .{ true, false, true, true });
    }

    /// sRGB would have it do nothing.
    fn fill(o: *const Output, op: u32) void {
        if (o.srgb) turn(Gl.GL_FRAMEBUFFER_SRGB, false);
        turn(Gl.GL_COLOR_LOGIC_OP, true);
        gl("glLogicOp")(op);
    }
};

/// Whether what's drawn to first has float colors, which a logic op leaves alone.
fn isFloat(b: *const Bindings) bool {
    if (!b.hasTargets() or integer(Gl.GL_DRAW_FRAMEBUFFER_BINDING) == 0) return false;
    const about = b.does.glGetFramebufferAttachmentParameteriv.?;
    const at = integer(Gl.GL_DRAW_BUFFER0);
    if (at < Gl.GL_COLOR_ATTACHMENT0) return false;
    var is: i32 = 0;
    about(Gl.GL_DRAW_FRAMEBUFFER, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &is);
    if (is == 0) return false;
    about(Gl.GL_DRAW_FRAMEBUFFER, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE, &is);
    return is == Gl.GL_FLOAT;
}
