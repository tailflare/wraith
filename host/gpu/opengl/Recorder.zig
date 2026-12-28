//! What an OpenGL game makes, until it's deleted. A shader is known by its program.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const StringPool = @import("lib_memory").StringPool;
const root = @import("../root.zig");
const Bindings = @import("Bindings.zig");
const Program = @import("../Program.zig");
const Programs = @import("Programs.zig");
const Shaders = @import("../Shaders.zig");
const Textures = @import("../Textures.zig");
const Uses = @import("Uses.zig");
const samplers = @import("samplers.zig");
const W = @import("wraith").Wraith;

const Recorder = @This();
const calls = gpu.opengl.calls;
const FnOf = calls.FnOf;
const gl = calls.gl;
const integer = calls.integer;
const isExported = calls.isExported;
const procOf = calls.procOf;
const targetOf = Bindings.targetOf;
const Wgl = os.sys.Win32.Graphics.OpenGL;

/// The context last looked at.
known: os.atomic.Value(usize) = .init(0),

asks: Asks = .{},
makes: Makes = .{},
uses: Uses,
programs: Programs,

/// Its textures, as they're listed and replaced.
seen: Textures,

/// For what follows.
lock: os.sync.Mutex = .{},

names: StringPool,

/// What compiled shaders given to the driver are, as it won't give them back.
binaries: std.hash_map.Auto(u32, *Shaders.Code) = .empty,

/// Programs that are deleted once nothing has them current.
leaving: std.ArrayList(u32) = .empty,

const Asks = hook.Group(*Recorder, root.hooking, .{
    .wglCreateContext = hook.Heard("render wglCreateContext", *Recorder, @typeInfo(Wgl.wglCreateContext_fn).pointer.child, madeContext),
    .wglGetProcAddress = hook.Heard("render wglGetProcAddress", *Recorder, @typeInfo(Wgl.wglGetProcAddress_fn).pointer.child, asked),
});

const Makes = hook.Group(*Recorder, root.hooking, .{
    .glTexImage1D = Of("glTexImage1D", sized(1, 3, 7)),
    .glTexImage2D = Of("glTexImage2D", sized(2, 3, 8)),
    .glTexImage3D = Of("glTexImage3D", sized(3, 3, 9)),
    .glCompressedTexImage1D = Of("glCompressedTexImage1D", sized(1, 3, 6)),
    .glCompressedTexImage2D = Of("glCompressedTexImage2D", sized(2, 3, 7)),
    .glCompressedTexImage3D = Of("glCompressedTexImage3D", sized(3, 3, 8)),
    .glCopyTexImage1D = Of("glCopyTexImage1D", copiedImage(1)),
    .glCopyTexImage2D = Of("glCopyTexImage2D", copiedImage(2)),
    .glTexImage2DMultisample = Of("glTexImage2DMultisample", stored(2, .bound)),
    .glTexImage3DMultisample = Of("glTexImage3DMultisample", stored(3, .bound)),
    .glTexStorage1D = Of("glTexStorage1D", stored(1, .levels)),
    .glTexStorage2D = Of("glTexStorage2D", stored(2, .levels)),
    .glTexStorage3D = Of("glTexStorage3D", stored(3, .levels)),
    .glTexStorage2DMultisample = Of("glTexStorage2DMultisample", stored(2, .bound)),
    .glTexStorage3DMultisample = Of("glTexStorage3DMultisample", stored(3, .bound)),
    .glTextureStorage1D = Of("glTextureStorage1D", storedNamed(1, true)),
    .glTextureStorage2D = Of("glTextureStorage2D", storedNamed(2, true)),
    .glTextureStorage3D = Of("glTextureStorage3D", storedNamed(3, true)),
    .glTextureStorage2DMultisample = Of("glTextureStorage2DMultisample", storedNamed(2, false)),
    .glTextureStorage3DMultisample = Of("glTextureStorage3DMultisample", storedNamed(3, false)),
    .glGenerateMipmap = Of("glGenerateMipmap", deepened),
    .glGenerateTextureMipmap = Of("glGenerateTextureMipmap", deepenedNamed),
    .glFramebufferTexture = Of("glFramebufferTexture", attached(2)),
    .glFramebufferTexture1D = Of("glFramebufferTexture1D", attached(3)),
    .glFramebufferTexture2D = Of("glFramebufferTexture2D", attached(3)),
    .glFramebufferTexture3D = Of("glFramebufferTexture3D", attached(3)),
    .glFramebufferTextureLayer = Of("glFramebufferTextureLayer", attached(2)),
    .glNamedFramebufferTexture = Of("glNamedFramebufferTexture", attached(2)),
    .glNamedFramebufferTextureLayer = Of("glNamedFramebufferTextureLayer", attached(2)),
    .glDeleteTextures = Of("glDeleteTextures", goneTextures),
    .glShaderBinary = Of("glShaderBinary", madeBinary),
    .glDeleteShader = Of("glDeleteShader", goneShader),
    .glLinkProgram = Of("glLinkProgram", linked),
    .glProgramBinary = Of("glProgramBinary", loadedProgram),
    .glCreateShaderProgramv = Of("glCreateShaderProgramv", madeProgram),
    .glDeleteProgram = Of("glDeleteProgram", goneProgram),
    .glProgramStringARB = Of("glProgramStringARB", madeAssembly),
    .glDeleteProgramsARB = Of("glDeleteProgramsARB", goneAssembly),
});

/// What the game can also call one of ours by.
const older = .{
    .{ "glTexImage3DEXT", "glTexImage3D" },
    .{ "glTexSubImage3DEXT", "glTexSubImage3D" },
    .{ "glCompressedTexImage1DARB", "glCompressedTexImage1D" },
    .{ "glCompressedTexImage2DARB", "glCompressedTexImage2D" },
    .{ "glCompressedTexImage3DARB", "glCompressedTexImage3D" },
    .{ "glCompressedTexSubImage1DARB", "glCompressedTexSubImage1D" },
    .{ "glCompressedTexSubImage2DARB", "glCompressedTexSubImage2D" },
    .{ "glCompressedTexSubImage3DARB", "glCompressedTexSubImage3D" },
    .{ "glDrawRangeElementsEXT", "glDrawRangeElements" },
    .{ "glMultiDrawArraysEXT", "glMultiDrawArrays" },
    .{ "glMultiDrawElementsEXT", "glMultiDrawElements" },
    .{ "glDrawArraysInstancedARB", "glDrawArraysInstanced" },
    .{ "glDrawArraysInstancedEXT", "glDrawArraysInstanced" },
    .{ "glDrawElementsInstancedARB", "glDrawElementsInstanced" },
    .{ "glDrawElementsInstancedEXT", "glDrawElementsInstanced" },
    .{ "glMultiDrawArraysIndirectCountARB", "glMultiDrawArraysIndirectCount" },
    .{ "glMultiDrawElementsIndirectCountARB", "glMultiDrawElementsIndirectCount" },
    .{ "glBindTextureEXT", "glBindTexture" },
    .{ "glDeleteTexturesEXT", "glDeleteTextures" },
    .{ "glLinkProgramARB", "glLinkProgram" },
    .{ "glFramebufferTexture1DEXT", "glFramebufferTexture1D" },
    .{ "glFramebufferTexture2DEXT", "glFramebufferTexture2D" },
    .{ "glFramebufferTexture3DEXT", "glFramebufferTexture3D" },
    .{ "glBlitFramebufferEXT", "glBlitFramebuffer" },
    .{ "glGenerateMipmapEXT", "glGenerateMipmap" },
};

fn Of(comptime name: []const u8, comptime heard: anytype) type {
    const F = @typeInfo(FnOf(name)).pointer.child;
    return hook.Heard("render " ++ name, *Recorder, F, struct {
        fn call(r: *Recorder, a: anytype, result: @typeInfo(F).@"fn".return_type.?) void {
            if (root.isOurs()) return;
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            heard(r, a, result);
        }
    }.call);
}

pub fn init(a: std.mem.Allocator) Recorder {
    var seen: Textures = .init(a);
    seen.by_draw = true;
    seen.draws_up = true;
    seen.tells_draws.store(true, .monotonic);
    return .{ .seen = seen, .programs = .init(a), .uses = .init(a), .names = .init(a) };
}

/// What `opengl32.dll`, at `base`, has itself.
pub fn find(r: *Recorder, base: usize) void {
    inline for (Asks.names) |name| if (os.module.findExport(base, name)) |at| r.asks.find(r, name, at);
    inline for (Makes.names) |name| if (comptime isExported(name)) if (os.module.findExport(base, name)) |at| r.makes.find(r, name, at);
    inline for (Uses.names) |name| if (comptime isExported(name)) if (os.module.findExport(base, name)) |at| r.uses.find(name, at);
}

pub fn enter(r: *Recorder) void {
    r.asks.enter(r);
    r.makes.enter(r);
}

/// Until `enter`, and forgets what it knows.
pub fn leave(r: *Recorder) void {
    _ = r.asks.leave();
    _ = r.makes.leave();
    r.uses.dropClock();
    r.forget();
    // What's found and bound is looked for again
    r.known.store(0, .release);
}

fn forget(r: *Recorder) void {
    r.seen.forget();
    r.programs.forget();
    r.lock.lock();
    defer r.lock.unlock();
    var it = r.binaries.valueIterator();
    while (it.next()) |code| code.*.drop();
    r.binaries.clearRetainingCapacity();
    r.leaving.clearRetainingCapacity();
}

/// False if a call never left.
pub fn close(r: *Recorder) bool {
    var is_clear = r.asks.close();
    if (!r.makes.close()) is_clear = false;
    if (!r.uses.close()) is_clear = false;
    if (!is_clear) return false;
    // Its context may not be current here
    r.seen.replaced.letGo(false);
    r.forget();
    r.seen.deinit();
    r.programs.deinit();
    r.binaries.deinit(r.seen.a);
    r.leaving.deinit(r.seen.a);
    r.names.deinit();
    return true;
}

/// Each frame, on the thread that shows it, with the game's `context` current.
pub fn step(r: *Recorder, context: usize) void {
    if (r.known.swap(context, .acq_rel) != context) {
        // Ours went with the last one
        r.seen.replaced.letGo(false);
        // Those it asked for before Wraith came
        inline for (Makes.names) |name| if (comptime !isExported(name)) r.makes.find(r, name, @intFromPtr(procOf(name)));
        inline for (Uses.names) |name| if (comptime !isExported(name)) r.uses.find(name, @intFromPtr(procOf(name)));
        r.uses.moved(context);
    }
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    r.seen.replaced.sweep(true);
    r.uses.step();
    r.forgetPrograms();
    r.programs.endFrame();
    r.seen.endFrame();
}

/// Every one it's seen, in `a`. Any thread.
pub fn listShaders(r: *Recorder, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    return r.programs.list(a);
}

/// A shader's, by its hash, for the caller to drop. Null if it wasn't recorded.
pub fn findCode(r: *Recorder, hash: u64) ?*Shaders.Code {
    return r.programs.shaders.find(hash);
}

/// The game's context is only used on its own thread, as ours is.
pub fn hold(_: *Recorder) void {}

pub fn carryOn(_: *Recorder) void {}

/// Any it makes another way needs one of these first.
fn madeContext(r: *Recorder, _: anytype, context: Wgl.HGLRC) void {
    if (os.sys.opt(context) != null and !root.isOurs()) r.seen.saw_device.store(true, .monotonic);
}

/// The game asked where one is, usually before it calls it at all.
fn asked(r: *Recorder, a: anytype, found: anytype) void {
    const at = @intFromPtr(found orelse return);
    if (calls.isMissing(at) or root.isOurs()) return;
    const name = std.mem.span(a[0]);
    if (!std.mem.startsWith(u8, name, "gl")) return;
    inline for (Makes.names ++ Uses.names) |one| if (comptime !isExported(one)) if (std.mem.eql(u8, name, one)) return r.findOne(one, at);
    inline for (older) |pair| if (std.mem.eql(u8, name, pair[0])) return r.findOne(pair[1], at);
}

/// Some are in both.
fn findOne(r: *Recorder, comptime name: []const u8, at: usize) void {
    if (comptime Makes.has(name)) r.makes.find(r, name, at);
    if (comptime Uses.has(name)) r.uses.find(name, at);
}

// Textures

/// The one that's bound for `t`.
fn boundAt(t: *const Bindings.Target) u32 {
    return integer(t.binding);
}

/// Its first level, given `size`. A 1D array's second, and a 2D array's third, is its layers.
fn whatOf(r: *Recorder, handle: u64, t: *const Bindings.Target, size: [3]u32, format: u32) W.SeenTexture {
    const layers: u32 = switch (t.target) {
        Gl.GL_TEXTURE_1D_ARRAY => size[1],
        Gl.GL_TEXTURE_2D_ARRAY, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, Gl.GL_TEXTURE_CUBE_MAP_ARRAY => size[2],
        else => if (t.shape == .cube) 6 else 1,
    };
    return .{
        .handle = handle,
        .shape = t.shape,
        .size = .{ .width = size[0], .height = if (t.shape == .line) 1 else size[1] },
        .depth = if (t.shape == .volume) size[2] else 1,
        .layers = layers,
        .format = r.nameOf(format),
        .formatNumber = format,
        .target = isDepth(format),
    };
}

/// `args` from `at` on, as far as `dims`.
fn sizeAt(comptime dims: usize, comptime at: usize, args: anytype) [3]u32 {
    var out: [3]u32 = @splat(1);
    inline for (0..dims) |i| out[i] = @intCast(@max(args[at + i], 0));
    return out;
}

/// `glTexImage*`, whose size is at `at` and pixels at `pixels`.
fn sized(comptime dims: usize, comptime at: usize, comptime pixels: usize) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            r.level(a[0], a[1], @bitCast(a[2]), sizeAt(dims, at, a), a[pixels] != null);
        }
    }.heard;
}

fn copiedImage(comptime dims: usize) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            r.level(a[0], a[1], a[2], sizeAt(dims, 5, a), true);
        }
    }.heard;
}

fn level(r: *Recorder, target: u32, number: i32, format: u32, size: [3]u32, given: bool) void {
    const t = targetOf(target) orelse return;
    const handle = boundAt(t);
    const by: u5 = @intCast(std.math.clamp(number, 0, 31));
    const had = r.seen.describe(handle);
    if (had != null and (by != 0 or (target != t.target and target != Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X))) {
        r.seen.deepen(handle, @as(u32, by) + 1);
        if (given) r.seen.wrote(handle);
        return;
    }
    // The smallest can come first
    var whole = size;
    const dims: usize = switch (t.target) {
        Gl.GL_TEXTURE_1D, Gl.GL_TEXTURE_1D_ARRAY => 1,
        Gl.GL_TEXTURE_3D => 3,
        else => 2,
    };
    for (whole[0..dims]) |*x| x.* <<|= by;
    var it = r.whatOf(handle, t, whole, format);
    it.levels = @as(u32, by) + 1;
    if (had) |x| if (std.meta.eql(x[0].size, it.size)) {
        it.levels = @max(it.levels, x[0].levels);
    };
    it.writes = @intFromBool(given);
    r.note(it);
}

fn note(r: *Recorder, it: W.SeenTexture) void {
    if (!root.isDrivers(r.seen.a)) r.seen.sized(it);
}

/// `glTexStorage*` and multisampled ones, whose second is its levels or samples.
fn stored(comptime dims: usize, comptime second: enum { levels, bound }) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            const t = targetOf(a[0]) orelse return;
            var it = r.whatOf(boundAt(t), t, sizeAt(dims, 3, a), a[2]);
            if (second == .levels) it.levels = @intCast(@max(a[1], 1));
            r.note(it);
        }
    }.heard;
}

/// As `stored`, for a texture given by name.
fn storedNamed(comptime dims: usize, comptime has_levels: bool) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            const t = targetNamed(a[0]) orelse return;
            var it = r.whatOf(a[0], t, sizeAt(dims, 3, a), a[2]);
            if (has_levels) it.levels = @intCast(@max(a[1], 1));
            r.note(it);
        }
    }.heard;
}

/// What `texture` is, if the driver can be asked by name.
fn targetNamed(texture: u32) ?*const Bindings.Target {
    var target: i32 = 0;
    (procOf("glGetTextureParameteriv") orelse return null)(texture, Gl.GL_TEXTURE_TARGET, &target);
    return targetOf(@bitCast(target));
}

fn deepened(r: *Recorder, a: anytype, _: void) void {
    if (targetOf(a[0])) |t| r.deepen(boundAt(t));
}

fn deepenedNamed(r: *Recorder, a: anytype, _: void) void {
    r.deepen(a[0]);
}

/// It has all its levels now.
fn deepen(r: *Recorder, texture: u32) void {
    const what, _ = r.seen.describe(texture) orelse return;
    const most = @max(what.size.width, what.size.height, what.depth, 1);
    r.seen.deepen(texture, std.math.log2_int(u32, most) + 1);
    r.seen.wrote(texture);
}

/// To what's drawn into, with the texture at `at`.
fn attached(comptime at: usize) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            r.seen.isTarget(a[at]);
        }
    }.heard;
}

fn goneTextures(r: *Recorder, a: anytype, _: void) void {
    const is_current = r.uses.bindings.isCurrent();
    for (sliceOf(a[1], a[0])) |texture| {
        r.seen.gone(texture);
        if (is_current) r.uses.bindings.gone(texture);
    }
}

pub fn sliceOf(first: ?*u32, count: i32) []const u32 {
    return if (first) |p| @as([*]const u32, @ptrCast(p))[0..@intCast(@max(count, 0))] else &.{};
}

/// Whether it's known, noting one that was made before Wraith came. As ours.
pub fn see(r: *Recorder, texture: u32) bool {
    if (texture == 0) return false;
    if (r.seen.knows(texture)) return true;
    r.describe(texture);
    return r.seen.knows(texture);
}

/// Asks the driver, which can only be of one that's bound or by newer names.
fn describe(r: *Recorder, texture: u32) void {
    const place = r.uses.bindings.placeOf(texture);
    const t = if (place) |p| targetOf(p.target).? else targetNamed(texture) orelse return;
    const theirs = boundAt(t);
    gl("glBindTexture")(t.target, texture);
    defer gl("glBindTexture")(t.target, theirs);
    // A cube's is of its faces
    const face: u32 = if (t.target == Gl.GL_TEXTURE_CUBE_MAP) Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X else t.target;
    const ask = struct {
        fn ask(of: u32, at: i32, name: u32) u32 {
            var out: i32 = 0;
            gl("glGetTexLevelParameteriv")(of, at, name, &out);
            return @intCast(@max(out, 0));
        }
    }.ask;
    const size = [3]u32{ ask(face, 0, Gl.GL_TEXTURE_WIDTH), @max(ask(face, 0, Gl.GL_TEXTURE_HEIGHT), 1), if (r.uses.bindings.version >= 12) @max(ask(face, 0, Gl.GL_TEXTURE_DEPTH), 1) else 1 };
    // Only named so far
    if (size[0] == 0) return;
    var it = r.whatOf(texture, t, size, ask(face, 0, Gl.GL_TEXTURE_INTERNAL_FORMAT));
    const most = switch (t.target) {
        Gl.GL_TEXTURE_RECTANGLE, Gl.GL_TEXTURE_2D_MULTISAMPLE, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY => 1,
        else => std.math.log2_int(u32, @max(size[0], size[1], it.depth)) + 1,
    };
    while (it.levels < most and ask(face, @intCast(it.levels), Gl.GL_TEXTURE_WIDTH) != 0) it.levels += 1;
    r.note(it);
}

fn isDepth(format: u32) bool {
    return switch (format) {
        Gl.GL_DEPTH_COMPONENT, Gl.GL_DEPTH_COMPONENT16, Gl.GL_DEPTH_COMPONENT24, Gl.GL_DEPTH_COMPONENT32, Gl.GL_DEPTH_COMPONENT32F, Gl.GL_DEPTH_STENCIL, Gl.GL_DEPTH24_STENCIL8, Gl.GL_DEPTH32F_STENCIL8, Gl.GL_STENCIL_INDEX8 => true,
        else => false,
    };
}

/// The formats games mostly use. Any other's its number, as OpenGL has many names for most.
const formats = .{
    "GL_RGB",                                 "GL_RGBA",                          "GL_RGB8",                          "GL_RGBA8",                         "GL_SRGB8",                               "GL_SRGB8_ALPHA8",
    "GL_RGB5_A1",                             "GL_RGBA4",                         "GL_RGB565",                        "GL_RGB10_A2",                      "GL_R11F_G11F_B10F",                      "GL_RGB9_E5",
    "GL_RED",                                 "GL_R8",                            "GL_RG8",                           "GL_R16F",                          "GL_RG16F",                               "GL_RGBA16F",
    "GL_RGBA16",                              "GL_R32F",                          "GL_RG32F",                         "GL_RGBA32F",                       "GL_ALPHA",                               "GL_ALPHA8",
    "GL_LUMINANCE",                           "GL_LUMINANCE8",                    "GL_LUMINANCE_ALPHA",               "GL_LUMINANCE8_ALPHA8",             "GL_INTENSITY8",                          "GL_DEPTH_COMPONENT",
    "GL_DEPTH_COMPONENT16",                   "GL_DEPTH_COMPONENT24",             "GL_DEPTH_COMPONENT32F",            "GL_DEPTH24_STENCIL8",              "GL_DEPTH32F_STENCIL8",                   "GL_COMPRESSED_RGB_S3TC_DXT1_EXT",
    "GL_COMPRESSED_RGBA_S3TC_DXT1_EXT",       "GL_COMPRESSED_RGBA_S3TC_DXT3_EXT", "GL_COMPRESSED_RGBA_S3TC_DXT5_EXT", "GL_COMPRESSED_SRGB_S3TC_DXT1_EXT", "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT1_EXT", "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT3_EXT",
    "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT", "GL_COMPRESSED_RED_RGTC1",          "GL_COMPRESSED_RG_RGTC2",           "GL_COMPRESSED_RGBA_BPTC_UNORM",    "GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM",    "GL_COMPRESSED_RGB_BPTC_SIGNED_FLOAT",
    "GL_COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT",
};

const Name = @FieldType(W.SeenTexture, "format");

/// Lasts as long as this does.
pub fn nameOf(r: *Recorder, format: u32) Name {
    inline for (formats) |name| if (format == @field(Gl, name)) return .from(name[3..]);
    // How many channels, as OpenGL 1 had it
    if (format <= 4) return .from(([_][]const u8{ "", "1", "2", "3", "4" })[format]);
    var buf: [16]u8 = undefined;
    return r.intern(std.fmt.bufPrint(&buf, "0x{X}", .{format}) catch unreachable);
}

/// Lasts as long as this does.
pub fn intern(r: *Recorder, name: []const u8) Name {
    r.lock.lock();
    defer r.lock.unlock();
    return .from(r.names.intern(name) catch return .empty);
}

// Shaders

fn stageOf(kind: u32) ?W.ShaderStage {
    return switch (kind) {
        Gl.GL_VERTEX_SHADER => .vertex,
        Gl.GL_TESS_CONTROL_SHADER => .hull,
        Gl.GL_TESS_EVALUATION_SHADER => .domain,
        Gl.GL_GEOMETRY_SHADER => .geometry,
        Gl.GL_FRAGMENT_SHADER => .pixel,
        Gl.GL_COMPUTE_SHADER => .compute,
        Gl.GL_TASK_SHADER_EXT => .amplification,
        Gl.GL_MESH_SHADER_EXT => .mesh,
        else => null,
    };
}

fn bytesOf(start: *const anyopaque, len: i32) []const u8 {
    return @as([*]const u8, @ptrCast(start))[0..@intCast(@max(len, 0))];
}

fn madeBinary(r: *Recorder, a: anytype, _: void) void {
    const code = r.programs.shaders.take(bytesOf(a[3] orelse return, a[4])) catch return;
    defer code.drop();
    r.lock.lock();
    defer r.lock.unlock();
    for (sliceOf(a[1], a[0])) |shader| {
        const entry = r.binaries.getOrPut(r.seen.a, shader) catch return;
        if (entry.found_existing) entry.value_ptr.*.drop();
        entry.value_ptr.* = code.hold();
    }
}

fn goneShader(r: *Recorder, a: anytype, _: void) void {
    r.lock.lock();
    defer r.lock.unlock();
    if (r.binaries.fetchRemove(a[0])) |kv| kv.value.drop();
}

fn linked(r: *Recorder, a: anytype, _: void) void {
    r.stays(a[0]);
    r.describeProgram(a[0]) catch {};
}

const stage_count = std.enums.values(W.ShaderStage).len;

/// Asks the driver for its shaders, which it has as long as they're attached.
fn describeProgram(r: *Recorder, program: u32) !void {
    const a = r.seen.a;
    const get = procOf("glGetAttachedShaders") orelse return;
    const about = procOf("glGetShaderiv") orelse return;
    var count: i32 = 0;
    (procOf("glGetProgramiv") orelse return)(program, Gl.GL_ATTACHED_SHADERS, &count);
    // Deleted, or made before Wraith came
    if (count <= 0) return r.programs.put(program, &.{.{ .stage = null, .code = null }});
    // A stage can be of several
    const shaders = try a.alloc(u32, @intCast(count));
    defer a.free(shaders);
    get(program, count, &count, &shaders[0]);
    var code: [stage_count]std.ArrayList(u8) = @splat(.empty);
    defer for (&code) |*c| c.deinit(a);
    var stages: [stage_count]W.ShaderStage = undefined;
    var n: usize = 0;
    for (shaders[0..@intCast(@max(count, 0))]) |shader| {
        var kind: i32 = 0;
        about(shader, Gl.GL_SHADER_TYPE, &kind);
        const stage = stageOf(@bitCast(kind)) orelse continue;
        const i = std.mem.findScalar(W.ShaderStage, stages[0..n], stage) orelse new: {
            stages[n] = stage;
            n += 1;
            break :new n - 1;
        };
        try r.addCode(&code[i], shader);
    }
    var parts: [stage_count]Program.Stage = undefined;
    var made: usize = 0;
    errdefer for (parts[0..made]) |p| if (p.code) |c| c.drop();
    for (parts[0..n], stages[0..n], code[0..n]) |*p, stage, *c| {
        p.* = .{ .stage = stage, .code = if (c.items.len == 0) null else try r.programs.shaders.take(c.items) };
        made += 1;
    }
    // From here it drops them itself
    const all = parts[0..made];
    made = 0;
    return r.programs.put(program, if (all.len == 0) &.{.{ .stage = null, .code = null }} else all);
}

/// What `shader` was compiled from, after what `out` has.
fn addCode(r: *Recorder, out: *std.ArrayList(u8), shader: u32) !void {
    {
        r.lock.lock();
        defer r.lock.unlock();
        if (r.binaries.get(shader)) |code| return out.appendSlice(r.seen.a, code.bytes);
    }
    const about = procOf("glGetShaderiv") orelse return;
    const source = procOf("glGetShaderSource") orelse return;
    var size: i32 = 0;
    about(shader, Gl.GL_SHADER_SOURCE_LENGTH, &size);
    if (size <= 1) return;
    const to = try out.addManyAsSlice(r.seen.a, @intCast(size));
    var len: i32 = 0;
    source(shader, size, &len, &to[0]);
    out.items.len -= to.len - @as(usize, @intCast(std.math.clamp(len, 0, size)));
}

/// Its stages aren't told, only that it's this one.
fn loadedProgram(r: *Recorder, a: anytype, _: void) void {
    const code = r.programs.shaders.take(bytesOf(a[2] orelse return, a[3])) catch return;
    r.stays(a[0]);
    r.programs.put(a[0], &.{.{ .stage = null, .code = code }}) catch {};
}

fn madeProgram(r: *Recorder, a: anytype, program: u32) void {
    if (program == 0) return;
    const texts = @as([*]const ?[*:0]const u8, @ptrCast(a[2] orelse return))[0..@intCast(@max(a[1], 0))];
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(r.seen.a);
    for (texts) |text| all.appendSlice(r.seen.a, std.mem.span(text orelse continue)) catch return;
    const code = r.programs.shaders.take(all.items) catch return;
    r.stays(program);
    r.programs.put(program, &.{.{ .stage = stageOf(a[0]), .code = code }}) catch {};
}

/// One that's current stays until it isn't.
fn goneProgram(r: *Recorder, a: anytype, _: void) void {
    if (a[0] == 0) return;
    if (gone: {
        const is = procOf("glIsProgram") orelse break :gone true;
        if (is(a[0]) == 0) break :gone true;
        r.lock.lock();
        defer r.lock.unlock();
        if (std.mem.findScalar(u32, r.leaving.items, a[0]) == null) r.leaving.append(r.seen.a, a[0]) catch break :gone true;
        break :gone false;
    }) r.programs.gone(a[0]);
}

/// Another has its number now.
fn stays(r: *Recorder, program: u32) void {
    r.lock.lock();
    defer r.lock.unlock();
    if (std.mem.findScalar(u32, r.leaving.items, program)) |i| _ = r.leaving.swapRemove(i);
}

/// Those that aren't current anymore.
fn forgetPrograms(r: *Recorder) void {
    r.lock.lock();
    defer r.lock.unlock();
    if (r.leaving.items.len == 0) return;
    const is = procOf("glIsProgram") orelse return;
    var i = r.leaving.items.len;
    while (i != 0) {
        i -= 1;
        if (is(r.leaving.items[i]) != 0) continue;
        r.programs.gone(r.leaving.swapRemove(i));
    }
}

/// Has the program known, with what it samples. An assembly one's bound for `target`. As ours.
pub fn seeProgram(r: *Recorder, handle: u64, target: u32) !void {
    if (handle == 0) return;
    if (r.programs.knows(handle) == .no) {
        if (handle >= Programs.assembly) try r.describeAssembly(handle, target) else try r.describeProgram(@intCast(handle));
    }
    if (r.programs.knows(handle) != .yes) return;
    const a = r.seen.a;
    if (handle < Programs.assembly) {
        const all, const picks = try samplers.of(a, @intCast(handle), r.uses.bindings.version);
        return r.programs.setSamplers(handle, all, picks);
    }
    const code = r.programs.codeOf(handle) orelse return r.programs.setSamplers(handle, &.{}, false);
    defer code.drop();
    r.programs.setSamplers(handle, try samplers.ofAssembly(a, code.bytes), false);
}

// Assembly programs, from before GLSL

fn assemblyStage(target: u32) ?W.ShaderStage {
    return switch (target) {
        Gl.GL_VERTEX_PROGRAM_ARB => .vertex,
        Gl.GL_FRAGMENT_PROGRAM_ARB => .pixel,
        else => null,
    };
}

fn madeAssembly(r: *Recorder, a: anytype, _: void) void {
    var program: i32 = 0;
    (procOf("glGetProgramivARB") orelse return)(a[0], Gl.GL_PROGRAM_BINDING_ARB, &program);
    if (program <= 0) return;
    const code = r.programs.shaders.take(bytesOf(a[3] orelse return, a[2])) catch return;
    r.programs.put(Programs.assembly + @as(u64, @intCast(program)), &.{.{ .stage = assemblyStage(a[0]), .code = code }}) catch {};
}

/// Of the one that's bound for `target`.
fn describeAssembly(r: *Recorder, handle: u64, target: u32) !void {
    const a = r.seen.a;
    var len: i32 = 0;
    (procOf("glGetProgramivARB") orelse return)(target, Gl.GL_PROGRAM_LENGTH_ARB, &len);
    const text = try a.alloc(u8, @intCast(@max(len, 0)));
    defer a.free(text);
    const get = procOf("glGetProgramStringARB") orelse return;
    if (text.len != 0) get(target, Gl.GL_PROGRAM_STRING_ARB, text.ptr);
    const code = if (text.len == 0) null else try r.programs.shaders.take(text);
    try r.programs.put(handle, &.{.{ .stage = assemblyStage(target), .code = code }});
}

fn goneAssembly(r: *Recorder, a: anytype, _: void) void {
    for (sliceOf(a[1], a[0])) |program| r.programs.gone(Programs.assembly + @as(u64, program));
}
