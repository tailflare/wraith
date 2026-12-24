//! What a game makes and draws with in OpenGL. A shader is known by its program.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const Resources = @import("Resources.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const Recorder = @This();
const wglGetProcAddress_fn = os.sys.Win32.Graphics.OpenGL.wglGetProcAddress_fn;

/// Added to the older assembly programs' numbers, which are counted apart.
const assembly = 1 << 32;

seen: *Resources,

/// The context last looked at.
known: usize = 0,

asks: Asks = .{},
makes: Makes = .{},
uses: Uses = .{},

/// What compiled shaders given to the driver are of, as it won't give them back.
binaries_lock: os.sync.Mutex = .{},

binaries: std.hash_map.Auto(u32, Resources.Hashed) = .empty,

const Asks = Group(*Recorder, .{
    .wglGetProcAddress = Heard("wglGetProcAddress", *Recorder, @typeInfo(wglGetProcAddress_fn).pointer.child, asked),
});

const Makes = Group(*Recorder, .{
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

const Uses = Group(*Recorder, .{
    .glBindTexture = Of("glBindTexture", bound(1)),
    .glBindTextureUnit = Of("glBindTextureUnit", bound(1)),
    .glBindMultiTextureEXT = Of("glBindMultiTextureEXT", bound(2)),
    .glBindTextures = Of("glBindTextures", boundSeveral),
    .glTexSubImage1D = Of("glTexSubImage1D", filled),
    .glTexSubImage2D = Of("glTexSubImage2D", filled),
    .glTexSubImage3D = Of("glTexSubImage3D", filled),
    .glCompressedTexSubImage1D = Of("glCompressedTexSubImage1D", filled),
    .glCompressedTexSubImage2D = Of("glCompressedTexSubImage2D", filled),
    .glCompressedTexSubImage3D = Of("glCompressedTexSubImage3D", filled),
    .glCopyTexSubImage1D = Of("glCopyTexSubImage1D", filled),
    .glCopyTexSubImage2D = Of("glCopyTexSubImage2D", filled),
    .glCopyTexSubImage3D = Of("glCopyTexSubImage3D", filled),
    .glTextureSubImage1D = Of("glTextureSubImage1D", filledNamed(0)),
    .glTextureSubImage2D = Of("glTextureSubImage2D", filledNamed(0)),
    .glTextureSubImage3D = Of("glTextureSubImage3D", filledNamed(0)),
    .glCompressedTextureSubImage1D = Of("glCompressedTextureSubImage1D", filledNamed(0)),
    .glCompressedTextureSubImage2D = Of("glCompressedTextureSubImage2D", filledNamed(0)),
    .glCompressedTextureSubImage3D = Of("glCompressedTextureSubImage3D", filledNamed(0)),
    .glCopyImageSubData = Of("glCopyImageSubData", filledNamed(6)),
    .glUseProgram = Of("glUseProgram", usedProgram),
    .glUseProgramStages = Of("glUseProgramStages", usedStages),
    .glBindProgramPipeline = Of("glBindProgramPipeline", boundPipeline),
    .glBindProgramARB = Of("glBindProgramARB", boundAssembly),
    .glBegin = Of("glBegin", drew),
    .glDrawArrays = Of("glDrawArrays", drew),
    .glDrawElements = Of("glDrawElements", drew),
    .glDrawRangeElements = Of("glDrawRangeElements", drew),
    .glMultiDrawArrays = Of("glMultiDrawArrays", drew),
    .glMultiDrawElements = Of("glMultiDrawElements", drew),
    .glDrawArraysInstanced = Of("glDrawArraysInstanced", drew),
    .glDrawElementsInstanced = Of("glDrawElementsInstanced", drew),
    .glDrawElementsBaseVertex = Of("glDrawElementsBaseVertex", drew),
    .glDrawRangeElementsBaseVertex = Of("glDrawRangeElementsBaseVertex", drew),
    .glDrawElementsInstancedBaseVertex = Of("glDrawElementsInstancedBaseVertex", drew),
    .glMultiDrawElementsBaseVertex = Of("glMultiDrawElementsBaseVertex", drew),
    .glDrawArraysIndirect = Of("glDrawArraysIndirect", drew),
    .glDrawElementsIndirect = Of("glDrawElementsIndirect", drew),
    .glDrawArraysInstancedBaseInstance = Of("glDrawArraysInstancedBaseInstance", drew),
    .glDrawElementsInstancedBaseInstance = Of("glDrawElementsInstancedBaseInstance", drew),
    .glDrawElementsInstancedBaseVertexBaseInstance = Of("glDrawElementsInstancedBaseVertexBaseInstance", drew),
    .glMultiDrawArraysIndirect = Of("glMultiDrawArraysIndirect", drew),
    .glMultiDrawElementsIndirect = Of("glMultiDrawElementsIndirect", drew),
    .glMultiDrawArraysIndirectCount = Of("glMultiDrawArraysIndirectCount", drew),
    .glMultiDrawElementsIndirectCount = Of("glMultiDrawElementsIndirectCount", drew),
    .glDrawTransformFeedback = Of("glDrawTransformFeedback", drew),
    .glDrawTransformFeedbackStream = Of("glDrawTransformFeedbackStream", drew),
    .glDrawTransformFeedbackInstanced = Of("glDrawTransformFeedbackInstanced", drew),
    .glDrawTransformFeedbackStreamInstanced = Of("glDrawTransformFeedbackStreamInstanced", drew),
    .glDrawMeshTasksEXT = Of("glDrawMeshTasksEXT", drew),
    .glDrawMeshTasksNV = Of("glDrawMeshTasksNV", drew),
    .glDispatchCompute = Of("glDispatchCompute", dispatched),
    .glDispatchComputeIndirect = Of("glDispatchComputeIndirect", dispatched),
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
    .{ "glUseProgramObjectARB", "glUseProgram" },
};

/// OpenGL 1.1's are `opengl32.dll`'s own, and the rest the driver's.
fn FnOf(comptime name: []const u8) type {
    const Pointer = if (@hasDecl(Gl, name ++ "_fn")) @field(Gl, name ++ "_fn") else @FieldType(Gl.Context, name);
    return switch (@typeInfo(Pointer)) {
        .optional => |o| o.child,
        else => Pointer,
    };
}

fn Of(comptime name: []const u8, comptime heard: anytype) type {
    return Heard(name, *Recorder, @typeInfo(FnOf(name)).pointer.child, heard);
}

fn isExported(comptime name: []const u8) bool {
    return @hasDecl(Gl, name ++ "_fn");
}

/// Records what's made with `dll`, `opengl32.dll`, from here on. Any thread.
pub fn watch(r: *Recorder, dll: usize) void {
    inline for (.{ &r.makes, &r.uses }) |group| inline for (@TypeOf(group.*).names) |name| {
        if (comptime isExported(name)) if (os.module.findExport(dll, name)) |at| group.find(r, name, at);
    };
    if (os.module.findExport(dll, "wglGetProcAddress")) |at| r.asks.find(r, "wglGetProcAddress", at);
    r.asks.enter(r);
    r.makes.enter(r);
}

/// Each frame, with the game's `context` current.
pub fn step(r: *Recorder, context: usize) void {
    if (r.known != context) {
        r.known = context;
        // Those it asked for before Wraith came
        inline for (.{ &r.makes, &r.uses }) |group| inline for (@TypeOf(group.*).names) |name| {
            if (comptime !isExported(name)) group.find(r, name, @intFromPtr(procOf(name)));
        };
        r.makes.enter(r);
    }
    if (Resources.counting.load(.monotonic)) r.uses.enter(r) else _ = r.uses.leave();
}

/// False if a call never left, and then nothing's freed.
pub fn close(r: *Recorder) bool {
    const asks = r.asks.close();
    const uses = r.uses.close();
    if (!r.makes.close() or !uses or !asks) return false;
    r.binaries.deinit(r.seen.a);
    return true;
}

/// The current context's.
fn procOf(comptime name: [:0]const u8) ?FnOf(name) {
    const get = os.module.lazy("opengl32.dll", "wglGetProcAddress", wglGetProcAddress_fn) orelse return null;
    const at = @intFromPtr(get(name.ptr) orelse return null);
    return if (isMissing(at)) null else @ptrFromInt(at);
}

/// What drivers answer for one they don't have.
fn isMissing(at: usize) bool {
    return at <= 3 or at == std.math.maxInt(usize);
}

/// The game asked where one is, usually before it calls it at all.
fn asked(r: *Recorder, a: anytype, found: anytype) void {
    const at = @intFromPtr(found orelse return);
    if (isMissing(at) or Resources.isOurs()) return;
    const name = std.mem.span(a[0]);
    if (!std.mem.startsWith(u8, name, "gl")) return;
    inline for (.{ &r.makes, &r.uses }) |group| inline for (@TypeOf(group.*).names) |one| {
        if (comptime !isExported(one)) if (std.mem.eql(u8, name, one)) return group.find(r, one, at);
    };
    inline for (older) |pair| if (std.mem.eql(u8, name, pair[0])) {
        inline for (.{ &r.makes, &r.uses }) |group| if (comptime @TypeOf(group.*).has(pair[1])) return group.find(r, pair[1], at);
    };
}

// Textures

const Shape = W.TextureShape;

/// What `target` is of, and what says which one's bound there. Null for one that only asks, or isn't a texture's.
fn placeOf(target: u32) ?struct { shape: Shape, binding: u32, first: bool = true } {
    return switch (target) {
        Gl.GL_TEXTURE_1D => .{ .shape = .line, .binding = Gl.GL_TEXTURE_BINDING_1D },
        Gl.GL_TEXTURE_1D_ARRAY => .{ .shape = .line, .binding = Gl.GL_TEXTURE_BINDING_1D_ARRAY },
        Gl.GL_TEXTURE_2D => .{ .shape = .flat, .binding = Gl.GL_TEXTURE_BINDING_2D },
        Gl.GL_TEXTURE_RECTANGLE => .{ .shape = .flat, .binding = Gl.GL_TEXTURE_BINDING_RECTANGLE },
        Gl.GL_TEXTURE_2D_ARRAY => .{ .shape = .flat, .binding = Gl.GL_TEXTURE_BINDING_2D_ARRAY },
        Gl.GL_TEXTURE_2D_MULTISAMPLE => .{ .shape = .flat, .binding = Gl.GL_TEXTURE_BINDING_2D_MULTISAMPLE },
        Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY => .{ .shape = .flat, .binding = Gl.GL_TEXTURE_BINDING_2D_MULTISAMPLE_ARRAY },
        Gl.GL_TEXTURE_3D => .{ .shape = .volume, .binding = Gl.GL_TEXTURE_BINDING_3D },
        Gl.GL_TEXTURE_CUBE_MAP, Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X => .{ .shape = .cube, .binding = Gl.GL_TEXTURE_BINDING_CUBE_MAP },
        Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + 1...Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + 5 => .{ .shape = .cube, .binding = Gl.GL_TEXTURE_BINDING_CUBE_MAP, .first = false },
        Gl.GL_TEXTURE_CUBE_MAP_ARRAY => .{ .shape = .cube, .binding = Gl.GL_TEXTURE_BINDING_CUBE_MAP_ARRAY },
        else => null,
    };
}

fn boundAt(binding: u32) u64 {
    var texture: i32 = 0;
    (Gl.glGetIntegerv_find() orelse return 0)(binding, &texture);
    return @as(u32, @bitCast(texture));
}

/// Its first level, given `dims` of `size`. A 1D array's second, and a 2D array's third, is its layers.
fn what(handle: u64, target: u32, shape: Shape, size: [3]u32) W.SeenTexture {
    const array: u32 = switch (target) {
        Gl.GL_TEXTURE_1D_ARRAY => size[1],
        Gl.GL_TEXTURE_2D_ARRAY, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, Gl.GL_TEXTURE_CUBE_MAP_ARRAY => size[2],
        else => if (shape == .cube) 6 else 1,
    };
    return .{
        .handle = handle,
        .shape = shape,
        .size = .{ .width = size[0], .height = if (shape == .line) 1 else size[1] },
        .depth = if (shape == .volume) size[2] else 1,
        .layers = array,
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
    if (Resources.isOurs()) return;
    const place = placeOf(target) orelse return;
    const handle = boundAt(place.binding);
    if (number != 0 or !place.first) {
        r.seen.deepenTexture(handle, @intCast(@max(number, 0) + 1));
        if (given) r.seen.wroteTexture(handle);
        return;
    }
    var it = what(handle, target, place.shape, size);
    it.format = r.nameOf(format);
    it.writes = @intFromBool(given);
    r.seen.sizedTexture(it);
}

/// `glTexStorage*` and multisampled ones, whose second is its levels or samples.
fn stored(comptime dims: usize, comptime second: enum { levels, bound }) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            if (Resources.isOurs()) return;
            const place = placeOf(a[0]) orelse return;
            var it = what(boundAt(place.binding), a[0], place.shape, sizeAt(dims, 3, a));
            it.format = r.nameOf(a[2]);
            if (second == .levels) it.levels = @intCast(@max(a[1], 1));
            r.seen.sizedTexture(it);
        }
    }.heard;
}

/// As `stored`, for a texture given by name.
fn storedNamed(comptime dims: usize, comptime has_levels: bool) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            if (Resources.isOurs()) return;
            var target: i32 = 0;
            if (procOf("glGetTextureParameteriv")) |get| get(a[0], Gl.GL_TEXTURE_TARGET, &target);
            const place = placeOf(@bitCast(target));
            const shape: Shape = if (place) |p| p.shape else switch (dims) {
                1 => .line,
                2 => .flat,
                else => .volume,
            };
            var it = what(a[0], @bitCast(target), shape, sizeAt(dims, 3, a));
            it.format = r.nameOf(a[2]);
            if (has_levels) it.levels = @intCast(@max(a[1], 1));
            r.seen.sizedTexture(it);
        }
    }.heard;
}

fn goneTextures(r: *Recorder, a: anytype, _: void) void {
    for (slice(a[1], a[0])) |texture| r.seen.goneTexture(texture);
}

fn slice(first: ?*u32, count: i32) []const u32 {
    return if (first) |p| @as([*]const u32, @ptrCast(p))[0..@intCast(@max(count, 0))] else &.{};
}

fn bound(comptime i: usize) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            if (!Resources.isOurs()) r.use(a[i]);
        }
    }.heard;
}

fn boundSeveral(r: *Recorder, a: anytype, _: void) void {
    if (Resources.isOurs()) return;
    for (slice(a[2], a[1])) |texture| r.use(texture);
}

fn use(r: *Recorder, texture: u32) void {
    if (texture == 0 or r.seen.usedTexture(texture)) return;
    // Made before Wraith came, or only named so far, and its size can only be asked while it's bound
    r.describe(texture);
    _ = r.seen.usedTexture(texture);
}

/// Asks the driver, for one it has by name.
fn describe(r: *Recorder, texture: u32) void {
    const parameter = procOf("glGetTextureParameteriv") orelse return;
    const levelParameter = procOf("glGetTextureLevelParameteriv") orelse return;
    var target: i32 = 0;
    parameter(texture, Gl.GL_TEXTURE_TARGET, &target);
    const place = placeOf(@bitCast(target)) orelse return;
    var size: [3]i32 = @splat(0);
    for ([_]u32{ Gl.GL_TEXTURE_WIDTH, Gl.GL_TEXTURE_HEIGHT, Gl.GL_TEXTURE_DEPTH }, &size) |which, *to| levelParameter(texture, 0, which, to);
    // Only named so far
    if (size[0] <= 0) return;
    var format: i32 = 0;
    levelParameter(texture, 0, Gl.GL_TEXTURE_INTERNAL_FORMAT, &format);
    var it = what(texture, @bitCast(target), place.shape, .{ @intCast(size[0]), @intCast(@max(size[1], 1)), @intCast(@max(size[2], 1)) });
    it.format = r.nameOf(@bitCast(format));
    r.seen.sizedTexture(it);
}

fn filled(r: *Recorder, a: anytype, _: void) void {
    const place = placeOf(a[0]) orelse return;
    if (!Resources.isOurs()) r.seen.wroteTexture(boundAt(place.binding));
}

fn filledNamed(comptime i: usize) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            r.seen.wroteTexture(a[i]);
        }
    }.heard;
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

fn nameOf(r: *Recorder, format: u32) @FieldType(W.SeenTexture, "format") {
    inline for (formats) |name| if (format == @field(Gl, name)) return .from(name[3..]);
    // How many channels, as OpenGL 1 had it
    if (format <= 4) return .from(([_][]const u8{ "", "1", "2", "3", "4" })[format]);
    var buf: [16]u8 = undefined;
    return r.seen.intern(std.fmt.bufPrint(&buf, "0x{X}", .{format}) catch unreachable);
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

fn madeBinary(r: *Recorder, a: anytype, _: void) void {
    const start = a[3] orelse return;
    if (Resources.isOurs()) return;
    const code = r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..@intCast(@max(a[4], 0))]);
    r.binaries_lock.lock();
    defer r.binaries_lock.unlock();
    for (slice(a[1], a[0])) |shader| r.binaries.put(r.seen.a, shader, code) catch {};
}

fn goneShader(r: *Recorder, a: anytype, _: void) void {
    r.binaries_lock.lock();
    defer r.binaries_lock.unlock();
    _ = r.binaries.remove(a[0]);
}

fn linked(r: *Recorder, a: anytype, _: void) void {
    if (!Resources.isOurs()) r.describeProgram(a[0]);
}

/// Asks the driver for its shaders, which it has as long as they're attached.
fn describeProgram(r: *Recorder, program: u32) void {
    const attached = procOf("glGetAttachedShaders") orelse return;
    const about = procOf("glGetShaderiv") orelse return;
    // A stage can be of several
    var shaders: [32]u32 = undefined;
    var count: i32 = 0;
    attached(program, shaders.len, &count, &shaders[0]);
    var parts: [std.enums.values(W.ShaderStage).len]Resources.Part = undefined;
    var n: usize = 0;
    for (shaders[0..@intCast(@max(count, 0))]) |shader| {
        var kind: i32 = 0;
        about(shader, Gl.GL_SHADER_TYPE, &kind);
        const stage = stageOf(@bitCast(kind)) orelse continue;
        const part = for (parts[0..n]) |*p| {
            if (p.stage == stage) break p;
        } else blk: {
            parts[n] = .{ .stage = stage };
            n += 1;
            break :blk &parts[n - 1];
        };
        part.code = r.seen.joined(part.code, r.codeOf(shader));
    }
    if (n == 0) return r.seen.madePipeline(program, &.{.{ .stage = null }});
    r.seen.madePipeline(program, parts[0..n]);
}

fn codeOf(r: *Recorder, shader: u32) Resources.Hashed {
    {
        r.binaries_lock.lock();
        defer r.binaries_lock.unlock();
        if (r.binaries.get(shader)) |code| return code;
    }
    const about = procOf("glGetShaderiv") orelse return .{};
    const source = procOf("glGetShaderSource") orelse return .{};
    var size: i32 = 0;
    about(shader, Gl.GL_SHADER_SOURCE_LENGTH, &size);
    if (size <= 1) return .{};
    const text = r.seen.a.alloc(u8, @intCast(size)) catch return .{};
    defer r.seen.a.free(text);
    var len: i32 = 0;
    source(shader, size, &len, &text[0]);
    return r.seen.hashed(text[0..@intCast(@max(len, 0))]);
}

/// Its stages aren't told, only that it's this one.
fn loadedProgram(r: *Recorder, a: anytype, _: void) void {
    const start = a[2] orelse return;
    if (Resources.isOurs()) return;
    r.seen.madePipeline(a[0], &.{.{ .stage = null, .code = r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..@intCast(@max(a[3], 0))]) }});
}

fn madeProgram(r: *Recorder, a: anytype, program: u32) void {
    if (program == 0 or Resources.isOurs()) return;
    const texts = @as([*]const ?[*:0]const u8, @ptrCast(a[2] orelse return))[0..@intCast(@max(a[1], 0))];
    var code: Resources.Hashed = .{};
    for (texts) |text| code = r.seen.joined(code, r.seen.hashed(std.mem.span(text orelse continue)));
    r.seen.madePipeline(program, &.{.{ .stage = stageOf(a[0]), .code = code }});
}

fn goneProgram(r: *Recorder, a: anytype, _: void) void {
    r.seen.gonePipeline(a[0]);
}

fn usedProgram(r: *Recorder, a: anytype, _: void) void {
    if (!Resources.isOurs()) r.useProgram(a[0]);
}

fn useProgram(r: *Recorder, program: u32) void {
    if (program == 0 or r.seen.usedPipeline(program)) return;
    r.describeProgram(program);
    _ = r.seen.usedPipeline(program);
}

fn usedStages(r: *Recorder, a: anytype, _: void) void {
    if (!Resources.isOurs()) r.useProgram(a[2]);
}

fn boundPipeline(r: *Recorder, a: anytype, _: void) void {
    if (a[0] == 0 or Resources.isOurs()) return;
    const about = procOf("glGetProgramPipelineiv") orelse return;
    var last: u32 = 0;
    for ([_]u32{ Gl.GL_VERTEX_SHADER, Gl.GL_TESS_CONTROL_SHADER, Gl.GL_TESS_EVALUATION_SHADER, Gl.GL_GEOMETRY_SHADER, Gl.GL_FRAGMENT_SHADER, Gl.GL_COMPUTE_SHADER }) |stage| {
        var program: i32 = 0;
        about(a[0], stage, &program);
        // One can have several
        if (program != last) r.useProgram(@bitCast(program));
        last = @bitCast(program);
    }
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
    const start = a[3] orelse return;
    if (Resources.isOurs()) return;
    var program: i32 = 0;
    (procOf("glGetProgramivARB") orelse return)(a[0], Gl.GL_PROGRAM_BINDING_ARB, &program);
    if (program <= 0) return;
    r.seen.madePipeline(assembly + @as(u64, @intCast(program)), &.{.{ .stage = assemblyStage(a[0]), .code = r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..@intCast(@max(a[2], 0))]) }});
}

fn goneAssembly(r: *Recorder, a: anytype, _: void) void {
    for (slice(a[1], a[0])) |program| r.seen.gonePipeline(assembly + @as(u64, program));
}

fn boundAssembly(r: *Recorder, a: anytype, _: void) void {
    if (a[1] != 0 and !Resources.isOurs()) r.seen.usedOldPipeline(assembly + @as(u64, a[1]), assemblyStage(a[0]));
}

fn drew(r: *Recorder, _: anytype, _: void) void {
    r.seen.drew();
}

fn dispatched(r: *Recorder, _: anytype, _: void) void {
    r.seen.dispatched();
}
