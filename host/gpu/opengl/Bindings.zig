//! What an OpenGL game has bound and set, asked on its context's thread.

const std = @import("std");
const os = @import("lib_os");
const Gl = @import("opengl").OpenGL;
const gpu = @import("lib_gpu");
const Programs = @import("Programs.zig");
const Program = @import("../Program.zig");
const W = @import("wraith").Wraith;

const Bindings = @This();
const Sampler = Programs.Sampler;
const calls = gpu.opengl.calls;
const gl = calls.gl;
const integer = calls.integer;
const isOn = calls.isOn;

/// Added to a renderbuffer's name, as those are counted apart from textures'.
pub const renderbuffer = 1 << 32;

/// The window's own colors, and its depth after that.
pub const back = 1 << 33;

a: std.mem.Allocator,
context: usize = 0,
does: Calls = .{},

/// Major times 10 and minor, like 45.
version: u32 = 0,

/// By where each is bound. One that's unbound since is 0.
textures: std.array_hash_map.Auto(Place, u64) = .empty,

/// Something changed them that doesn't say how.
is_stale: bool = false,

/// The game's making a display list, which our calls would go in too.
in_list: bool = false,

/// It has OpenGL's own drawing and assembly programs, which newer contexts can be without.
has_fixed: bool = false,

pub const Place = struct { unit: u32, target: u32 };

/// The driver's, null without.
const Calls = struct {
    glActiveTexture: ?calls.FnOf("glActiveTexture") = null,
    glBindBuffer: ?calls.FnOf("glBindBuffer") = null,
    glBindFramebuffer: ?calls.FnOf("glBindFramebuffer") = null,
    glBindRenderbuffer: ?calls.FnOf("glBindRenderbuffer") = null,
    glColorMaski: ?calls.FnOf("glColorMaski") = null,
    glGetBooleani_v: ?calls.FnOf("glGetBooleani_v") = null,
    glGetFramebufferAttachmentParameteriv: ?calls.FnOf("glGetFramebufferAttachmentParameteriv") = null,
    glGetIntegeri_v: ?calls.FnOf("glGetIntegeri_v") = null,
    glGetProgramPipelineiv: ?calls.FnOf("glGetProgramPipelineiv") = null,
    glGetProgramivARB: ?calls.FnOf("glGetProgramivARB") = null,
    glGetRenderbufferParameteriv: ?calls.FnOf("glGetRenderbufferParameteriv") = null,
    glGetTextureParameteriv: ?calls.FnOf("glGetTextureParameteriv") = null,
    glGetUniformiv: ?calls.FnOf("glGetUniformiv") = null,
    glIsEnabledi: ?calls.FnOf("glIsEnabledi") = null,
    glStencilMaskSeparate: ?calls.FnOf("glStencilMaskSeparate") = null,
};

pub const Target = struct { target: u32, binding: u32, shape: W.TextureShape, since: u32 };

/// Each target and the first version with it, as asking an older one is an error the game would see.
pub const targets = [_]Target{
    .{ .target = Gl.GL_TEXTURE_2D, .binding = Gl.GL_TEXTURE_BINDING_2D, .shape = .flat, .since = 11 },
    .{ .target = Gl.GL_TEXTURE_1D, .binding = Gl.GL_TEXTURE_BINDING_1D, .shape = .line, .since = 11 },
    .{ .target = Gl.GL_TEXTURE_3D, .binding = Gl.GL_TEXTURE_BINDING_3D, .shape = .volume, .since = 12 },
    .{ .target = Gl.GL_TEXTURE_CUBE_MAP, .binding = Gl.GL_TEXTURE_BINDING_CUBE_MAP, .shape = .cube, .since = 13 },
    .{ .target = Gl.GL_TEXTURE_1D_ARRAY, .binding = Gl.GL_TEXTURE_BINDING_1D_ARRAY, .shape = .line, .since = 30 },
    .{ .target = Gl.GL_TEXTURE_2D_ARRAY, .binding = Gl.GL_TEXTURE_BINDING_2D_ARRAY, .shape = .flat, .since = 30 },
    .{ .target = Gl.GL_TEXTURE_RECTANGLE, .binding = Gl.GL_TEXTURE_BINDING_RECTANGLE, .shape = .flat, .since = 31 },
    .{ .target = Gl.GL_TEXTURE_2D_MULTISAMPLE, .binding = Gl.GL_TEXTURE_BINDING_2D_MULTISAMPLE, .shape = .flat, .since = 32 },
    .{ .target = Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, .binding = Gl.GL_TEXTURE_BINDING_2D_MULTISAMPLE_ARRAY, .shape = .flat, .since = 32 },
    .{ .target = Gl.GL_TEXTURE_CUBE_MAP_ARRAY, .binding = Gl.GL_TEXTURE_BINDING_CUBE_MAP_ARRAY, .shape = .cube, .since = 40 },
};

/// Null for one that only asks, or isn't a texture's. A cube's faces are its.
pub fn targetOf(target: u32) ?*const Target {
    const whole = if (target >= Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X and target < Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + 6) Gl.GL_TEXTURE_CUBE_MAP else target;
    return for (&targets) |*t| {
        if (t.target == whole) break t;
    } else null;
}

pub fn deinit(b: *Bindings) void {
    b.textures.deinit(b.a);
}

/// The game draws with `context` now, current here.
pub fn moved(b: *Bindings, context: usize) void {
    const a, const textures = .{ b.a, b.textures };
    b.* = .{ .a = a, .textures = textures, .context = context, .version = calls.version(), .does = calls.load(Calls) };
    b.textures.clearRetainingCapacity();
    b.has_fixed = b.version <= 30 or (b.version >= 32 and integer(Gl.GL_CONTEXT_PROFILE_MASK) & Gl.GL_CONTEXT_CORE_PROFILE_BIT == 0);
}

/// Whether this thread's is the one we follow.
pub fn isCurrent(b: *const Bindings) bool {
    return b.context != 0 and calls.current() == b.context;
}

// Textures

pub fn activeUnit(b: *const Bindings) u32 {
    return if (b.does.glActiveTexture == null) 0 else integer(Gl.GL_ACTIVE_TEXTURE) -% Gl.GL_TEXTURE0;
}

fn toUnit(b: *const Bindings, unit: u32) void {
    if (b.does.glActiveTexture) |go| go(Gl.GL_TEXTURE0 + unit);
}

/// What's bound already, from before this was followed.
pub fn look(b: *Bindings) void {
    b.textures.clearRetainingCapacity();
    b.is_stale = false;
    const units = if (b.does.glActiveTexture == null) 1 else integer(if (b.version >= 20) Gl.GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS else Gl.GL_MAX_TEXTURE_UNITS);
    const active = b.activeUnit();
    defer b.toUnit(active);
    for (0..units) |unit| {
        b.toUnit(@intCast(unit));
        for (targets) |t| {
            if (b.version < t.since) continue;
            const texture = integer(t.binding);
            if (texture != 0) b.set(.{ .unit = @intCast(unit), .target = t.target }, texture);
        }
    }
}

/// As `look`, only where any has been.
pub fn lookAgain(b: *Bindings) void {
    b.is_stale = false;
    const active = b.activeUnit();
    defer b.toUnit(active);
    for (b.textures.keys(), b.textures.values()) |place, *texture| {
        b.toUnit(place.unit);
        texture.* = integer(targetOf(place.target).?.binding);
    }
}

fn set(b: *Bindings, place: Place, texture: u32) void {
    if (texture == 0) {
        if (b.textures.getPtr(place)) |x| x.* = 0;
    } else b.textures.put(b.a, place, texture) catch {};
}

pub fn bind(b: *Bindings, unit: u32, target: u32, texture: u32) void {
    if (!b.in_list and targetOf(target) != null) b.set(.{ .unit = unit, .target = target }, texture);
}

/// By what `texture` is, and 0 is all of the unit's.
pub fn bindUnit(b: *Bindings, unit: u32, texture: u32) void {
    if (texture == 0) {
        for (b.textures.keys(), b.textures.values()) |place, *x| if (place.unit == unit) {
            x.* = 0;
        };
        return;
    }
    var target: i32 = 0;
    (b.does.glGetTextureParameteriv orelse {
        b.is_stale = true;
        return;
    })(texture, Gl.GL_TEXTURE_TARGET, &target);
    b.bind(unit, @bitCast(target), texture);
}

pub fn gone(b: *Bindings, texture: u32) void {
    for (b.textures.values()) |*x| if (x.* == texture) {
        x.* = 0;
    };
}

/// Where `texture` is bound. Null if it isn't.
pub fn placeOf(b: *const Bindings, texture: u32) ?Place {
    return for (b.textures.keys(), b.textures.values()) |place, x| {
        if (x == texture) break place;
    } else null;
}

fn at(b: *const Bindings, unit: u32, target: u32) u64 {
    return b.textures.get(.{ .unit = unit, .target = target }) orelse 0;
}

/// `to` where `texture` was. One the game's list changed stays.
pub fn swap(b: *const Bindings, texture: u64, to: u64) void {
    if (to == 0) return;
    const active = b.activeUnit();
    defer b.toUnit(active);
    for (b.textures.keys(), b.textures.values()) |place, x| {
        if (x != texture or place.target != Gl.GL_TEXTURE_2D) continue;
        b.toUnit(place.unit);
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, @intCast(to));
    }
}

/// The game's where they were.
pub fn putBack(b: *const Bindings) void {
    const active = b.activeUnit();
    defer b.toUnit(active);
    for (b.textures.keys(), b.textures.values()) |place, x| {
        if (x == 0 or place.target != Gl.GL_TEXTURE_2D) continue;
        b.toUnit(place.unit);
        gl("glBindTexture")(Gl.GL_TEXTURE_2D, @intCast(x));
    }
}

// Programs

const pipeline_stages = [_]u32{ Gl.GL_VERTEX_SHADER, Gl.GL_TESS_CONTROL_SHADER, Gl.GL_TESS_EVALUATION_SHADER, Gl.GL_GEOMETRY_SHADER, Gl.GL_FRAGMENT_SHADER };

/// A draw's, 0 for none, and one can be there twice. Assembly ones are the vertex then the pixel one.
pub const Set = [pipeline_stages.len]u64;

/// Those the next draw uses.
pub fn programs(b: *const Bindings) Set {
    var out: Set = @splat(0);
    if (b.version >= 20) out[0] = integer(Gl.GL_CURRENT_PROGRAM);
    if (out[0] != 0) return out;
    if (b.version >= 41) if (b.does.glGetProgramPipelineiv) |about| {
        const pipeline = integer(Gl.GL_PROGRAM_PIPELINE_BINDING);
        if (pipeline != 0) {
            for (pipeline_stages, &out) |stage, *to| {
                var program: i32 = 0;
                about(pipeline, stage, &program);
                to.* = @as(u32, @bitCast(program));
            }
            return out;
        }
    };
    if (b.has_fixed and b.does.glGetProgramivARB != null) for ([_]u32{ Gl.GL_VERTEX_PROGRAM_ARB, Gl.GL_FRAGMENT_PROGRAM_ARB }, out[0..2]) |target, *to| {
        if (isOn(target)) to.* = b.assemblyAt(target);
    };
    return out;
}

/// The assembly program that's bound for `target`, 0 for none.
pub fn assemblyAt(b: *const Bindings, target: u32) u64 {
    var program: i32 = 0;
    (b.does.glGetProgramivARB orelse return 0)(target, Gl.GL_PROGRAM_BINDING_ARB, &program);
    return if (program > 0) Programs.assembly + @as(u64, @intCast(program)) else 0;
}

/// What the next dispatch uses.
pub fn computeProgram(b: *const Bindings) Set {
    var out: Set = @splat(0);
    out[0] = integer(Gl.GL_CURRENT_PROGRAM);
    if (out[0] != 0) return out;
    const pipeline = integer(Gl.GL_PROGRAM_PIPELINE_BINDING);
    if (pipeline == 0) return out;
    var stage: i32 = 0;
    (b.does.glGetProgramPipelineiv orelse return out)(pipeline, Gl.GL_COMPUTE_SHADER, &stage);
    out[0] = @as(u32, @bitCast(stage));
    return out;
}

/// The texture `s` of `program` reads now. Null for none.
pub fn read(b: *const Bindings, program: u64, s: *const Sampler) ?W.DrawnTexture {
    const unit: u32 = switch (s.from) {
        .unit => |n| n,
        .location => |l| blk: {
            // Some samplers' uniforms are a handle of two parts
            var value: [2]i32 = @splat(0);
            (b.does.glGetUniformiv orelse return null)(@intCast(program), l, &value[0]);
            break :blk @bitCast(value[0]);
        },
    };
    if (!s.is_image) {
        const texture = b.at(unit, s.target);
        return if (texture == 0) null else .{ .handle = texture, .stage = .from(s.stage), .register = unit };
    }
    const about = b.does.glGetIntegeri_v orelse return null;
    if (unit >= integer(Gl.GL_MAX_IMAGE_UNITS)) return null;
    var image: [3]i32 = @splat(0);
    for ([_]u32{ Gl.GL_IMAGE_BINDING_NAME, Gl.GL_IMAGE_BINDING_LEVEL, Gl.GL_IMAGE_BINDING_ACCESS }, &image) |name, *to| about(name, unit, to);
    if (image[0] == 0) return null;
    return .{ .handle = @as(u32, @bitCast(image[0])), .stage = .from(s.stage), .register = unit, .level = @intCast(@max(image[1], 0)), .written = image[2] != Gl.GL_READ_ONLY };
}

/// Adds those OpenGL's own drawing reads to `out`, one of each unit's.
pub fn readFixed(b: *const Bindings, a: std.mem.Allocator, out: *std.ArrayList(W.DrawnTexture)) error{OutOfMemory}!void {
    const units = if (b.does.glActiveTexture == null) 1 else integer(Gl.GL_MAX_TEXTURE_UNITS);
    const active = b.activeUnit();
    defer b.toUnit(active);
    for (0..units) |unit| {
        const theirs = for ([_]u32{ Gl.GL_TEXTURE_CUBE_MAP, Gl.GL_TEXTURE_3D, Gl.GL_TEXTURE_RECTANGLE, Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_1D }) |target| {
            // The first that's on is what's read
            const texture = b.at(@intCast(unit), target);
            if (texture == 0) continue;
            b.toUnit(@intCast(unit));
            if (isOn(target)) break texture;
        } else continue;
        try out.append(a, .{ .handle = theirs, .stage = .from(.pixel), .register = @intCast(unit) });
    }
}

// What's drawn into

/// Whether it can draw into the game's own textures.
pub fn hasTargets(b: *const Bindings) bool {
    return b.version >= 30 and b.does.glGetFramebufferAttachmentParameteriv != null and b.does.glBindFramebuffer != null;
}

pub const most_colors = 16;

/// `at` of the framebuffer that's bound for `target`, which isn't the window's.
pub fn attachedAt(b: *const Bindings, target: u32, attachment: u32) ?struct { handle: u64, level: u32 = 0, layer: u32 = 0 } {
    const about = b.does.glGetFramebufferAttachmentParameteriv.?;
    var is: i32 = 0;
    about(target, attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &is);
    if (is != Gl.GL_TEXTURE and is != Gl.GL_RENDERBUFFER) return null;
    var name: i32 = 0;
    about(target, attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &name);
    if (is == Gl.GL_RENDERBUFFER) return .{ .handle = renderbuffer + @as(u64, @as(u32, @bitCast(name))) };
    var level: i32 = 0;
    about(target, attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL, &level);
    var layer: i32 = 0;
    if (b.version >= 30) about(target, attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER, &layer);
    return .{ .handle = @as(u32, @bitCast(name)), .level = @intCast(@max(level, 0)), .layer = @intCast(@max(layer, 0)) };
}

/// A renderbuffer's width, height and format.
pub fn aboutBuffer(b: *const Bindings, handle: u64) ?[3]u32 {
    const go = b.does.glBindRenderbuffer orelse return null;
    const about = b.does.glGetRenderbufferParameteriv orelse return null;
    const theirs = integer(Gl.GL_RENDERBUFFER_BINDING);
    go(Gl.GL_RENDERBUFFER, @intCast(handle - renderbuffer));
    defer go(Gl.GL_RENDERBUFFER, theirs);
    var out: [3]u32 = undefined;
    for ([_]u32{ Gl.GL_RENDERBUFFER_WIDTH, Gl.GL_RENDERBUFFER_HEIGHT, Gl.GL_RENDERBUFFER_INTERNAL_FORMAT }, &out) |name, *to| {
        var value: i32 = 0;
        about(Gl.GL_RENDERBUFFER, name, &value);
        to.* = @bitCast(value);
    }
    return out;
}

/// How the next draw is.
pub fn state(b: *const Bindings) W.DrawState {
    const tests = isOn(Gl.GL_DEPTH_TEST);
    var writes: u8 = 0;
    gl("glGetBooleanv")(Gl.GL_DEPTH_WRITEMASK, &writes);
    return .{
        .cull = if (!isOn(Gl.GL_CULL_FACE)) .none else if (integer(Gl.GL_CULL_FACE_MODE) == Gl.GL_FRONT) .front else .back,
        .wireframe = integer(Gl.GL_POLYGON_MODE) == Gl.GL_LINE,
        .depth = if (tests) .from(Program.comparisonOf(@intCast(integer(Gl.GL_DEPTH_FUNC) -% Gl.GL_NEVER +% 1))) else .none,
        .writesDepth = tests and writes != 0,
        .stencil = isOn(Gl.GL_STENCIL_TEST),
        .blends = b.blends(),
    };
}

fn blends(b: *const Bindings) bool {
    const is = if (b.version >= 30) b.does.glIsEnabledi else null;
    const get = is orelse return isOn(Gl.GL_BLEND);
    return for (0..@min(integer(Gl.GL_MAX_DRAW_BUFFERS), most_colors)) |i| {
        if (get(Gl.GL_BLEND, @intCast(i)) != 0) break true;
    } else false;
}
