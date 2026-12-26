//! Tells which pixels each OpenGL draw writes, by drawing it again into a channel of a canvas of ours. One that tests the window's own depth has a copy of it.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const calls = @import("calls.zig");
const opengl = @import("root.zig");
const canvas = @import("../Canvases.zig");

const Failure = root.Failure;
const Lists = root.Lists;
const Added = Lists.Added;
const FnOf = calls.FnOf;
const gl = calls.gl;
const integer = calls.integer;
const isOn = calls.isOn;
const Spots = @This();

const most_targets = 16;

canvases: canvas.Canvases(opengl.Device, Target),
lists: *Lists,
does: Calls,

/// With a canvas and a copy of the depth, then with another copy to compare with.
frames: [2]u32 = @splat(0),

depths: std.ArrayList(Depths) = .empty,

/// What each program's pixel shader writes, as `outputsOf` says.
outputs: std.hash_map.Auto(u32, ?u8) = .empty,

/// The driver's, of OpenGL 4.3 and older.
const Calls = struct {
    glBindFramebuffer: FnOf("glBindFramebuffer"),
    glBlitFramebuffer: FnOf("glBlitFramebuffer"),
    glCheckFramebufferStatus: FnOf("glCheckFramebufferStatus"),
    glClearBufferfv: FnOf("glClearBufferfv"),
    glColorMaski: FnOf("glColorMaski"),
    glDeleteFramebuffers: FnOf("glDeleteFramebuffers"),
    glDisablei: FnOf("glDisablei"),
    glDrawBuffers: FnOf("glDrawBuffers"),
    glEnablei: FnOf("glEnablei"),
    glFramebufferTexture2D: FnOf("glFramebufferTexture2D"),
    glGenFramebuffers: FnOf("glGenFramebuffers"),
    glGetBooleani_v: FnOf("glGetBooleani_v"),
    glGetFramebufferAttachmentParameteriv: FnOf("glGetFramebufferAttachmentParameteriv"),
    glGetProgramInterfaceiv: FnOf("glGetProgramInterfaceiv"),
    glGetProgramResourceName: FnOf("glGetProgramResourceName"),
    glGetProgramResourceiv: FnOf("glGetProgramResourceiv"),
    glGetQueryiv: FnOf("glGetQueryiv"),
    glIsEnabledi: FnOf("glIsEnabledi"),
    glPauseTransformFeedback: FnOf("glPauseTransformFeedback"),
    glResumeTransformFeedback: FnOf("glResumeTransformFeedback"),
    glStencilMaskSeparate: FnOf("glStencilMaskSeparate"),
};

/// A depth's bits as OpenGL gives them, 0 for none.
pub const Depth = struct {
    depth: u32 = 0,
    stencil: u32 = 0,
    is_float: bool = false,

    fn isAny(d: Depth) bool {
        return d.depth != 0 or d.stencil != 0;
    }

    fn mask(d: Depth) u32 {
        return @as(u32, if (d.depth != 0) Gl.GL_DEPTH_BUFFER_BIT else 0) | @as(u32, if (d.stencil != 0) Gl.GL_STENCIL_BUFFER_BIT else 0);
    }

    pub fn attachment(d: Depth) u32 {
        return if (d.stencil == 0) Gl.GL_DEPTH_ATTACHMENT else if (d.depth == 0) Gl.GL_STENCIL_ATTACHMENT else Gl.GL_DEPTH_STENCIL_ATTACHMENT;
    }

    /// It can only be copied to its own format.
    pub fn format(d: Depth) error{Unsupported}!u32 {
        if (d.depth == 0) return Gl.GL_STENCIL_INDEX8;
        if (d.stencil != 0) return if (d.is_float) Gl.GL_DEPTH32F_STENCIL8 else if (d.depth == 24) Gl.GL_DEPTH24_STENCIL8 else error.Unsupported;
        if (d.is_float) return Gl.GL_DEPTH_COMPONENT32F;
        return switch (d.depth) {
            16 => Gl.GL_DEPTH_COMPONENT16,
            24 => Gl.GL_DEPTH_COMPONENT24,
            32 => Gl.GL_DEPTH_COMPONENT32,
            else => error.Unsupported,
        };
    }
};

const Target = struct {
    device: *opengl.Device,
    texture: u32,

    pub fn init(d: *opengl.Device, shape: *const canvas.Shape) root.Error!Target {
        return .{ .device = d, .texture = try make(shape, Gl.GL_RGBA8) };
    }

    pub fn deinit(t: *const Target) void {
        // It's gone already with the game's context
        if (t.device.isCurrent()) gl("glDeleteTextures")(1, @constCast(&t.texture));
    }

    pub fn share(t: *const Target, d: *opengl.Device) root.Error!*root.Shared {
        var why: root.Unsupported = undefined;
        gl("glFlush")();
        return d.share(.{ .handle = t.texture, .states = .{ .all = .{ .access = 0 } } }, .{}, &why);
    }
};

/// Copies of the game's, to draw with and to compare with.
const Depths = struct { shape: canvas.Shape, of: Depth, textures: [2]u32 = @splat(0) };

fn targetOf(shape: *const canvas.Shape) u32 {
    return if (shape.samples > 1) Gl.GL_TEXTURE_2D_MULTISAMPLE else Gl.GL_TEXTURE_2D;
}

fn make(shape: *const canvas.Shape, internal: u32) Failure!u32 {
    const target = targetOf(shape);
    const wide: i32 = @intCast(shape.width);
    const high: i32 = @intCast(shape.height);
    const bound = integer(if (shape.samples > 1) Gl.GL_TEXTURE_BINDING_2D_MULTISAMPLE else Gl.GL_TEXTURE_BINDING_2D);
    defer gl("glBindTexture")(target, bound);
    var name: u32 = 0;
    gl("glGenTextures")(1, &name);
    errdefer gl("glDeleteTextures")(1, &name);
    gl("glBindTexture")(target, name);
    if (shape.samples > 1) {
        (calls.procOf("glTexImage2DMultisample") orelse return error.Failed)(target, @intCast(shape.samples), internal, wide, high, 1);
    } else {
        (calls.procOf("glTexStorage2D") orelse return error.Failed)(target, 1, internal, wide, high);
        gl("glTexParameteri")(target, Gl.GL_TEXTURE_MIN_FILTER, Gl.GL_NEAREST);
        gl("glTexParameteri")(target, Gl.GL_TEXTURE_MAG_FILTER, Gl.GL_NEAREST);
    }
    try calls.check();
    return name;
}

/// With its lists empty. In the game's context, as is all else. Unsupported if that's too old.
pub fn create(a: std.mem.Allocator, d: *opengl.Device, room: Lists.Room) root.Error!*Spots {
    // One that's older can still have them, as an extension
    const does = calls.loadAll(Calls) orelse return error.Unsupported;
    calls.clearErrors();
    const s = try a.create(Spots);
    errdefer a.destroy(s);
    s.* = .{ .canvases = try .create(d, room), .lists = undefined, .does = does };
    s.lists = s.canvases.lists();
    does.glGenFramebuffers(s.frames.len, &s.frames[0]);
    return s;
}

pub fn drop(s: *Spots) void {
    const d = s.canvases.device;
    if (d.isCurrent()) {
        s.does.glDeleteFramebuffers(s.frames.len, &s.frames[0]);
        for (s.depths.items) |*x| gl("glDeleteTextures")(x.textures.len, &x.textures[0]);
    }
    s.depths.deinit(d.a);
    s.outputs.deinit(d.a);
    s.canvases.deinit();
    d.a.destroy(s);
}

/// Empties its lists, for another frame.
pub fn clear(s: *Spots) Failure!void {
    try s.canvases.clear();
}

pub fn finish(s: *Spots) root.Error!void {
    try s.canvases.finish();
}

/// Which colors `program`'s pixel shader writes. Null if it has none.
pub fn outputsOf(s: *Spots, program: u32) ?u8 {
    const entry = s.outputs.getOrPut(s.canvases.device.a, program) catch return s.ask(program);
    if (!entry.found_existing) entry.value_ptr.* = s.ask(program);
    return entry.value_ptr.*;
}

fn ask(s: *const Spots, program: u32) ?u8 {
    const does = &s.does;
    var count: i32 = 0;
    does.glGetProgramInterfaceiv(program, Gl.GL_PROGRAM_OUTPUT, Gl.GL_ACTIVE_RESOURCES, &count);
    var out: u8 = 0;
    for (0..@intCast(@max(count, 0))) |i| {
        var names = [_]u32{ Gl.GL_REFERENCED_BY_FRAGMENT_SHADER, Gl.GL_LOCATION };
        var values: [2]i32 = .{ 0, -1 };
        does.glGetProgramResourceiv(program, Gl.GL_PROGRAM_OUTPUT, @intCast(i), names.len, &names[0], values.len, null, &values[0]);
        // They're another shader's, as it has none of these
        if (values[0] == 0) return null;
        if (values[1] >= 0) {
            if (values[1] < 8) out |= @as(u8, 1) << @intCast(values[1]);
            continue;
        }
        // OpenGL's own, of which only colors have these names
        var name: [16]u8 = @splat(0);
        does.glGetProgramResourceName(program, Gl.GL_PROGRAM_OUTPUT, @intCast(i), name.len, null, @ptrCast(&name[0]));
        for ([_][]const u8{ "gl_FragColor", "gl_FragData" }) |color| if (std.mem.startsWith(u8, &name, color)) {
            out |= 1;
        };
    }
    return out;
}

/// How the game's draws write. All of it's put back.
const Writes = struct {
    masks: [most_targets][4]u8 = undefined,
    count: usize,
    depth: u8 = 0,
    stencil: [2]u32,
    does_logic: bool,
    op: u32,

    /// Whatever's written is 0, and only colors are.
    fn enter(does: *const Calls) Writes {
        var w: Writes = .{ .count = @min(integer(Gl.GL_MAX_DRAW_BUFFERS), most_targets), .stencil = .{ integer(Gl.GL_STENCIL_WRITEMASK), integer(Gl.GL_STENCIL_BACK_WRITEMASK) }, .does_logic = isOn(Gl.GL_COLOR_LOGIC_OP), .op = integer(Gl.GL_LOGIC_OP_MODE) };
        for (w.masks[0..w.count], 0..) |*mask, i| does.glGetBooleani_v(Gl.GL_COLOR_WRITEMASK, @intCast(i), &mask[0]);
        gl("glGetBooleanv")(Gl.GL_DEPTH_WRITEMASK, &w.depth);
        gl("glColorMask")(1, 1, 1, 1);
        gl("glDepthMask")(0);
        gl("glStencilMask")(0);
        calls.turn(Gl.GL_COLOR_LOGIC_OP, true);
        gl("glLogicOp")(Gl.GL_CLEAR);
        return w;
    }

    fn leave(w: *const Writes, does: *const Calls) void {
        gl("glLogicOp")(w.op);
        calls.turn(Gl.GL_COLOR_LOGIC_OP, w.does_logic);
        does.glStencilMaskSeparate(Gl.GL_FRONT, w.stencil[0]);
        does.glStencilMaskSeparate(Gl.GL_BACK, w.stencil[1]);
        gl("glDepthMask")(w.depth);
        for (w.masks[0..w.count], 0..) |m, i| {
            // All at once first, as some drivers then answer wrongly with one at a time
            if (i == 0) gl("glColorMask")(m[0], m[1], m[2], m[3]) else if (!std.meta.eql(m, w.masks[0])) does.glColorMaski(@intCast(i), m[0], m[1], m[2], m[3]);
        }
    }
};

/// What a query counts, which drawing again would add to.
const counts = [_]u32{ Gl.GL_SAMPLES_PASSED, Gl.GL_ANY_SAMPLES_PASSED, Gl.GL_ANY_SAMPLES_PASSED_CONSERVATIVE, Gl.GL_PRIMITIVES_GENERATED };

/// Adds what the draw that `again.run()` does would write. `program` has its pixel shader, 0 for OpenGL's own, null for none. Puts the game's state back.
/// Unsupported while it counts what's drawn, or draws on several layers.
pub fn add(s: *Spots, size: [2]u32, program: ?u32, again: anytype) root.Error!Added {
    const does = &s.does;
    if (isOn(Gl.GL_RASTERIZER_DISCARD)) return s.lists.next(size[0], size[1]);
    for (counts) |what| {
        var theirs: i32 = 0;
        does.glGetQueryiv(what, Gl.GL_CURRENT_QUERY, &theirs);
        if (theirs != 0) return error.Unsupported;
    }
    calls.clearErrors();
    const outputs: u8 = if (program) |p| (if (p == 0) 1 else s.outputsOf(p) orelse 1) else 0;
    const its = try depthOf(does);
    const tests = its.isAny() and (isOn(Gl.GL_DEPTH_TEST) or isOn(Gl.GL_STENCIL_TEST));
    if (outputs == 0) {
        var writes: u8 = 0;
        gl("glGetBooleanv")(Gl.GL_DEPTH_WRITEMASK, &writes);
        if (its.depth == 0 or !isOn(Gl.GL_DEPTH_TEST) or writes == 0) return s.lists.next(size[0], size[1]);
    }
    const buffers_filled = integer(Gl.GL_TRANSFORM_FEEDBACK_ACTIVE) != 0 and integer(Gl.GL_TRANSFORM_FEEDBACK_PAUSED) == 0;
    if (buffers_filled) does.glPauseTransformFeedback();
    defer if (buffers_filled) does.glResumeTransformFeedback();
    const from = integer(Gl.GL_DRAW_FRAMEBUFFER_BINDING);
    const read = integer(Gl.GL_READ_FRAMEBUFFER_BINDING);
    defer {
        does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, from);
        does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, read);
    }
    const shape: canvas.Shape = .{ .width = size[0], .height = size[1], .samples = @max(integer(Gl.GL_SAMPLES), 1) };
    const depths = if (tests) try s.depthsOf(&shape, its) else null;
    const c = try s.canvases.next(shape);

    const place: u5 = if (outputs == 0) 0 else @intCast(@ctz(outputs));
    var into: [8]u32 = @splat(Gl.GL_NONE);
    into[place] = Gl.GL_COLOR_ATTACHMENT0;
    s.attach(&shape, Gl.GL_COLOR_ATTACHMENT0, 0, c.target.texture);
    does.glDrawBuffers(@as(i32, place) + 1, &into[0]);
    s.attach(&shape, Gl.GL_DEPTH_STENCIL_ATTACHMENT, 0, 0);
    if (depths) |x| s.attach(&shape, its.attachment(), 0, x.textures[0]);
    if (does.glCheckFramebufferStatus(Gl.GL_DRAW_FRAMEBUFFER) != Gl.GL_FRAMEBUFFER_COMPLETE) return error.Unsupported;
    if (depths) |x| {
        s.copyDepth(&shape, its, from, s.frames[0]);
        if (outputs == 0) {
            does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[1]);
            gl("glDrawBuffer")(Gl.GL_NONE);
            s.attach(&shape, Gl.GL_DEPTH_STENCIL_ATTACHMENT, 1, 0);
            s.attach(&shape, its.attachment(), 1, x.textures[1]);
            s.copyDepth(&shape, its, from, s.frames[1]);
        }
    }
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[0]);
    try calls.check();
    {
        const writes: Writes = .enter(does);
        defer writes.leave(does);
        if (c.count == 0) s.whiten(place);
        gl("glColorMask")(@intFromBool(c.count == 0), @intFromBool(c.count == 1), @intFromBool(c.count == 2), @intFromBool(c.count == 3));
        if (outputs != 0) again.run();
    }
    if (outputs == 0) {
        gl("glDrawBuffer")(Gl.GL_NONE);
        again.run();
        gl("glFlush")();
        try s.canvases.device.markDiffering(c.target.texture, c.count, depths.?.textures, size, shape.samples);
    }
    return s.canvases.drew(c);
}

/// To frame `i`, which is drawn on from here.
fn attach(s: *const Spots, shape: *const canvas.Shape, attachment: u32, i: usize, texture: u32) void {
    s.does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[i]);
    s.does.glFramebufferTexture2D(Gl.GL_DRAW_FRAMEBUFFER, attachment, targetOf(shape), texture, 0);
}

fn depthsOf(s: *Spots, shape: *const canvas.Shape, its: Depth) root.Error!*const Depths {
    for (s.depths.items) |*x| if (std.meta.eql(x.shape, shape.*) and std.meta.eql(x.of, its)) return x;
    const a = s.canvases.device.a;
    try s.depths.ensureUnusedCapacity(a, 1);
    var x: Depths = .{ .shape = shape.*, .of = its };
    errdefer gl("glDeleteTextures")(x.textures.len, &x.textures[0]);
    for (&x.textures) |*to| to.* = try make(shape, try its.format());
    s.depths.appendAssumeCapacity(x);
    return &s.depths.items[s.depths.items.len - 1];
}

/// All 1 again. Within `Writes`, which lets all of it be written.
fn whiten(s: *const Spots, place: u5) void {
    const does = &s.does;
    const cuts = does.glIsEnabledi(Gl.GL_SCISSOR_TEST, 0) != 0;
    if (cuts) does.glDisablei(Gl.GL_SCISSOR_TEST, 0);
    defer if (cuts) does.glEnablei(Gl.GL_SCISSOR_TEST, 0);
    var ones: [4]f32 = @splat(1);
    does.glClearBufferfv(Gl.GL_COLOR, place, &ones[0]);
}

/// Leaves other framebuffers bound.
fn copyDepth(s: *const Spots, shape: *const canvas.Shape, its: Depth, from: u32, to: u32) void {
    const does = &s.does;
    const cuts = does.glIsEnabledi(Gl.GL_SCISSOR_TEST, 0) != 0;
    if (cuts) does.glDisablei(Gl.GL_SCISSOR_TEST, 0);
    defer if (cuts) does.glEnablei(Gl.GL_SCISSOR_TEST, 0);
    const wide: i32 = @intCast(shape.width);
    const high: i32 = @intCast(shape.height);
    does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, from);
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, to);
    does.glBlitFramebuffer(0, 0, wide, high, 0, 0, wide, high, its.mask(), Gl.GL_NEAREST);
}

/// Of what the game draws on, which can't have layers.
fn depthOf(does: *const Calls) error{Unsupported}!Depth {
    const about = does.glGetFramebufferAttachmentParameteriv;
    const is_window = integer(Gl.GL_DRAW_FRAMEBUFFER_BINDING) == 0;
    const get = struct {
        fn get(f: @TypeOf(about), at: u32, name: u32) u32 {
            var value: i32 = 0;
            f(Gl.GL_DRAW_FRAMEBUFFER, at, name, &value);
            return @bitCast(value);
        }
    }.get;
    const color = integer(Gl.GL_DRAW_BUFFER0);
    const parts = [_]u32{ if (is_window) Gl.GL_DEPTH else Gl.GL_DEPTH_ATTACHMENT, if (is_window) Gl.GL_STENCIL else Gl.GL_STENCIL_ATTACHMENT, color };
    var out: Depth = .{};
    for (parts, 0..) |at, i| {
        if (i == 2 and (is_window or at < Gl.GL_COLOR_ATTACHMENT0)) continue;
        const is = get(about, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE);
        if (is == Gl.GL_NONE) continue;
        if (is == Gl.GL_TEXTURE and get(about, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_LAYERED) != 0) return error.Unsupported;
        switch (i) {
            0 => {
                out.depth = get(about, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE);
                out.is_float = out.depth != 0 and get(about, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE) == Gl.GL_FLOAT;
            },
            1 => out.stencil = get(about, at, Gl.GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE),
            else => {},
        }
    }
    return out;
}
