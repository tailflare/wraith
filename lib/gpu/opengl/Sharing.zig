//! Copies an OpenGL game's textures into `Shared` ones, in a context of ours that has them too. A D3D11 device of ours makes those, by `WGL_NV_DX_interop2`.

const std = @import("std");
const os = @import("lib_os");
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const Shared = @import("../Shared.zig");
const calls = @import("calls.zig");
const format = @import("format.zig");
const opengl = @import("root.zig");
const Context = @import("Context.zig");
const Depth = @import("Spots.zig").Depth;
const d3d11 = @import("../d3d11/root.zig");
const On11 = d3d11.drawing.On;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const HANDLE = sys.Win32.Foundation.HANDLE;
const HDC = sys.Win32.Graphics.Gdi.HDC;
const Error = root.Error;
const Failure = root.Failure;
const FnOf = calls.FnOf;
const gl = calls.gl;
const levelOf = opengl.levelOf;
const Sharing = @This();

pub const Shares = Shared.Shares(Sharing);

a: std.mem.Allocator,
on: Context,
does: Does,
newer: Newer,

/// Null where they go through memory.
dx: ?Dx,

/// What's read from, and `between`'s.
frames: [2]u32 = @splat(0),

between: ?Between = null,

/// As `Kind`.
programs: [@typeInfo(Kind).@"enum".field_names.len]u32 = @splat(0),

marks: Shared.Marks(Sharing, Mark) = .{},

const Does = struct {
    glActiveTexture: FnOf("glActiveTexture"),
    glAttachShader: FnOf("glAttachShader"),
    glBindBuffer: FnOf("glBindBuffer"),
    glBindFramebuffer: FnOf("glBindFramebuffer"),
    glBindRenderbuffer: FnOf("glBindRenderbuffer"),
    glBindSampler: FnOf("glBindSampler"),
    glBlitFramebuffer: FnOf("glBlitFramebuffer"),
    glCheckFramebufferStatus: FnOf("glCheckFramebufferStatus"),
    glClientWaitSync: FnOf("glClientWaitSync"),
    glCompileShader: FnOf("glCompileShader"),
    glCreateProgram: FnOf("glCreateProgram"),
    glCreateShader: FnOf("glCreateShader"),
    glDeleteBuffers: FnOf("glDeleteBuffers"),
    glDeleteFramebuffers: FnOf("glDeleteFramebuffers"),
    glDeleteProgram: FnOf("glDeleteProgram"),
    glDeleteRenderbuffers: FnOf("glDeleteRenderbuffers"),
    glDeleteShader: FnOf("glDeleteShader"),
    glDeleteSync: FnOf("glDeleteSync"),
    glFenceSync: FnOf("glFenceSync"),
    glFramebufferRenderbuffer: FnOf("glFramebufferRenderbuffer"),
    glFramebufferTexture2D: FnOf("glFramebufferTexture2D"),
    glFramebufferTextureLayer: FnOf("glFramebufferTextureLayer"),
    glGenBuffers: FnOf("glGenBuffers"),
    glGenFramebuffers: FnOf("glGenFramebuffers"),
    glGenRenderbuffers: FnOf("glGenRenderbuffers"),
    glGetFramebufferAttachmentParameteriv: FnOf("glGetFramebufferAttachmentParameteriv"),
    glGetProgramiv: FnOf("glGetProgramiv"),
    glGetUniformLocation: FnOf("glGetUniformLocation"),
    glLinkProgram: FnOf("glLinkProgram"),
    glMapBufferRange: FnOf("glMapBufferRange"),
    glRenderbufferStorage: FnOf("glRenderbufferStorage"),
    glShaderSource: FnOf("glShaderSource"),
    glTexStorage2D: FnOf("glTexStorage2D"),
    glUniform1i: FnOf("glUniform1i"),
    glUseProgram: FnOf("glUseProgram"),
};

/// Null without.
const Newer = struct {
    glBufferStorage: ?FnOf("glBufferStorage") = null,
    glCopyImageSubData: ?FnOf("glCopyImageSubData") = null,
};

/// Our device. Locking never returns if anything else uses it.
const Dx = struct {
    on: On11,
    does: Interop,
    handle: HANDLE,

    /// At each of `marks`, after what unlocking gives it.
    fence: d3d11.Fence,

    const write_discard = 2;

    fn init() ?Dx {
        const does = calls.loadAll(Interop) orelse return null;
        const on = On11.createQuiet() catch return null;
        // It can be another graphics card's
        const handle = handleOf(does.wglDXOpenDeviceNV(on.device)) orelse {
            on.release();
            return null;
        };
        const fence = d3d11.Fence.init(on.device, on.context) catch {
            _ = does.wglDXCloseDeviceNV(handle);
            on.release();
            return null;
        };
        return .{ .on = on, .does = does, .handle = handle, .fence = fence };
    }

    fn deinit(dx: *const Dx) void {
        dx.fence.deinit();
        dx.on.release();
    }

    /// Has `buffer` be a texture like `shape`, which `x` says how to open.
    fn share(dx: *const Dx, shape: *const Shared.Shape, buffer: u32, x: *Shared) Failure!Object {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = shape.size[0], .Height = shape.size[1], .MipLevels = 1, .ArraySize = 1, .Format = shape.format, .SampleDesc = .{ .Count = 1 }, .Usage = .D3D11_USAGE_DEFAULT, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_SHARED = true } };
        var texture: *D.ID3D11Texture2D = undefined;
        try dxgi.check(dx.on.device.CreateTexture2D(&desc, null, &texture));
        errdefer com.release(texture);
        const resource = com.query(sys.Win32.Graphics.Dxgi.IDXGIResource, texture) orelse return error.Failed;
        defer com.release(resource);
        var handle: HANDLE = undefined;
        try dxgi.check(resource.GetSharedHandle(&handle));
        const lock = handleOf(dx.does.wglDXRegisterObjectNV(dx.handle, texture, buffer, Gl.GL_RENDERBUFFER, write_discard)) orelse return error.Failed;
        x.handle = @bitCast(@backingInt(handle));
        return .{ .texture = texture, .lock = lock };
    }

    fn handleOf(p: ?*anyopaque) ?HANDLE {
        return @fromBackingInt(@bitCast(@intFromPtr(p orelse return null)));
    }
};

/// Named as drivers name them.
const Interop = struct {
    wglDXOpenDeviceNV: *const fn (device: *anyopaque) callconv(.winapi) ?*anyopaque,
    wglDXCloseDeviceNV: *const fn (dx: HANDLE) callconv(.winapi) i32,
    wglDXRegisterObjectNV: *const fn (dx: HANDLE, object: *anyopaque, name: u32, kind: u32, access: u32) callconv(.winapi) ?*anyopaque,
    wglDXUnregisterObjectNV: *const fn (dx: HANDLE, object: HANDLE) callconv(.winapi) i32,
    wglDXLockObjectsNV: *const fn (dx: HANDLE, count: i32, objects: *const HANDLE) callconv(.winapi) i32,
    wglDXUnlockObjectsNV: *const fn (dx: HANDLE, count: i32, objects: *const HANDLE) callconv(.winapi) i32,
};

const Object = struct { texture: *D.ID3D11Texture2D, lock: HANDLE };

/// A renderbuffer, which is a D3D11 texture or is read into memory.
pub const Held = struct {
    buffer: u32,

    /// NVIDIA's driver loses what's written where several share one.
    frame: u32,

    as: union(enum) {
        object: Object,

        /// Of a buffer that stays mapped.
        memory: struct { buffer: u32, bytes: [*]const u8, row: u32 },
    },
};

/// Whether the current context's driver can do all this.
pub fn isAvailable() bool {
    return calls.loadAll(Does) != null;
}

/// With the game's `context` current. Through memory unless `is_direct`.
pub fn init(a: std.mem.Allocator, context: usize, is_direct: bool) Failure!Sharing {
    const dc = calls.wgl("wglGetCurrentDC").?();
    const on: Context = try .createSharing(.{ .context = context, .dc = @as(usize, @bitCast(@backingInt(dc))) });
    // The rest of OpenGL's that isn't shared goes with it
    errdefer on.destroy();
    const before = try on.enter();
    defer before.restore();
    const does = calls.loadAll(Does) orelse return error.Failed;
    var s: Sharing = .{ .a = a, .on = on, .does = does, .newer = calls.load(Newer), .dx = if (is_direct) .init() else null };
    does.glGenFramebuffers(s.frames.len, &s.frames[0]);
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[1]);
    gl("glDrawBuffer")(Gl.GL_NONE);
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, 0);
    calls.turn(Gl.GL_DITHER, false);
    gl("glPixelStorei")(Gl.GL_PACK_ALIGNMENT, 1);
    return s;
}

/// Fine once the game's context is gone.
pub fn deinit(s: *Sharing, shares: *Shares) void {
    // It can't be once its window's gone
    const before = s.enter() catch null;
    shares.deinit(s);
    s.marks.deinit(s);
    if (before) |b| {
        // These would stay with the game's
        for (s.programs) |p| s.does.glDeleteProgram(p);
        if (s.between) |*x| gl("glDeleteTextures")(1, &x.texture);
        if (s.dx) |*dx| _ = dx.does.wglDXCloseDeviceNV(dx.handle);
        b.restore();
    }
    s.on.destroy();
    if (s.dx) |*dx| dx.deinit();
}

/// Makes ours current till what's returned is put back.
pub fn enter(s: *Sharing) Failure!Context.Before {
    const last = s.on.dc;
    s.on.dc = calls.wgl("wglGetCurrentDC").?();
    return s.on.enter() catch {
        s.on.dc = last;
        return s.on.enter();
    };
}

fn isCurrent(s: *const Sharing) bool {
    return calls.current() == @as(usize, @bitCast(@backingInt(s.on.context)));
}

// For `Shares` and `Marks`, all in our context

pub fn makeShared(s: *Sharing, shape: *const Shared.Shape, x: *Shared) Failure!Held {
    const d = &s.does;
    var buffer: u32 = 0;
    d.glGenRenderbuffers(1, &buffer);
    errdefer d.glDeleteRenderbuffers(1, &buffer);
    var frame: u32 = 0;
    d.glGenFramebuffers(1, &frame);
    errdefer d.glDeleteFramebuffers(1, &frame);
    // Not every format can be, and that goes through memory
    if (s.dx) |*dx| if (dx.share(shape, buffer, x)) |object| return .{ .buffer = buffer, .frame = frame, .as = .{ .object = object } } else |_| calls.clearErrors();
    const as = format.Carrier.of(shape.format) orelse return error.Failed;
    const store = s.newer.glBufferStorage orelse return error.Failed;
    d.glBindRenderbuffer(Gl.GL_RENDERBUFFER, buffer);
    d.glRenderbufferStorage(Gl.GL_RENDERBUFFER, as.internal, @intCast(shape.size[0]), @intCast(shape.size[1]));
    d.glBindRenderbuffer(Gl.GL_RENDERBUFFER, 0);
    const row = shape.size[0] * as.bytes;
    const size: isize = @intCast(@as(usize, row) * shape.size[1]);
    const how = Gl.GL_MAP_READ_BIT | Gl.GL_MAP_PERSISTENT_BIT | Gl.GL_MAP_COHERENT_BIT;
    var pixels: u32 = 0;
    d.glGenBuffers(1, &pixels);
    errdefer d.glDeleteBuffers(1, &pixels);
    d.glBindBuffer(Gl.GL_PIXEL_PACK_BUFFER, pixels);
    defer d.glBindBuffer(Gl.GL_PIXEL_PACK_BUFFER, 0);
    store(Gl.GL_PIXEL_PACK_BUFFER, size, null, how);
    const bytes = d.glMapBufferRange(Gl.GL_PIXEL_PACK_BUFFER, 0, size, how) orelse return error.OutOfMemory;
    try calls.check();
    return .{ .buffer = buffer, .frame = frame, .as = .{ .memory = .{ .buffer = pixels, .bytes = @ptrCast(bytes), .row = row } } };
}

pub fn freeShared(s: *Sharing, held: *Held) void {
    // It's gone already with the last context that had it
    const is_there = s.isCurrent();
    if (is_there) s.does.glDeleteFramebuffers(1, &held.frame);
    switch (held.as) {
        .object => |o| {
            if (is_there) _ = s.dx.?.does.wglDXUnregisterObjectNV(s.dx.?.handle, o.lock);
            com.release(o.texture);
        },
        .memory => |*m| if (is_there) s.does.glDeleteBuffers(1, &m.buffer),
    }
    if (is_there) s.does.glDeleteRenderbuffers(1, &held.buffer);
}

pub fn arrived(_: *Sharing, x: *Shared, held: *Held) Failure!void {
    if (held.as == .memory) x.memory = .{ .bytes = held.as.memory.bytes, .row = held.as.memory.row };
}

pub fn fenceOf(s: *Sharing) ?Shared.Fence {
    return if (s.dx) |*dx| .{ .d3d11 = dx.fence.fence } else null;
}

pub fn mark(s: *Sharing) Failure!u64 {
    return s.marks.mark(s);
}

/// Both sides have to be, as a D3D11 texture only has what's written once unlocking it is done there.
pub fn reached(s: *Sharing) Failure!u64 {
    const at = try s.marks.reached();
    const dx = if (s.dx) |*dx| dx else return at;
    const there = dx.fence.reached();
    return if (there >= dx.fence.last) at else @min(at, there);
}

const Mark = struct {
    of: *Sharing,
    sync: Gl.GLsync,

    pub fn init(s: *Sharing) Failure!Mark {
        return .{ .of = s, .sync = s.does.glFenceSync(Gl.GL_SYNC_GPU_COMMANDS_COMPLETE, 0) orelse return error.Failed };
    }

    pub fn isReached(m: *const Mark) Failure!bool {
        return switch (m.of.does.glClientWaitSync(m.sync, Gl.GL_SYNC_FLUSH_COMMANDS_BIT, 0)) {
            Gl.GL_ALREADY_SIGNALED, Gl.GL_CONDITION_SATISFIED => true,
            Gl.GL_TIMEOUT_EXPIRED => false,
            else => error.Failed,
        };
    }

    pub fn deinit(m: Mark) void {
        if (m.of.isCurrent()) m.of.does.glDeleteSync(m.sync);
    }
};

/// The mark after all that's been shared, which it has the GPU start on.
pub fn send(s: *Sharing) Failure!u64 {
    const before = try s.enter();
    defer before.restore();
    const at = try s.mark();
    gl("glFlush")();
    // What unlocking gave it
    if (s.dx) |*dx| {
        try dx.fence.signal(at);
        dx.on.context.Flush();
    }
    return at;
}

// Copying

/// Where in its texture something is.
const Place = struct {
    size: [2]u32,
    full: [2]u32,
    level: u32 = 0,
    levels: u32 = 1,

    /// Its rows go up.
    is_up: bool,
};

const targets = [_]u32{ Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_2D_ARRAY, Gl.GL_TEXTURE_2D_MULTISAMPLE, Gl.GL_TEXTURE_CUBE_MAP, Gl.GL_TEXTURE_3D, Gl.GL_TEXTURE_RECTANGLE, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, Gl.GL_TEXTURE_CUBE_MAP_ARRAY };

pub fn copyTexture(s: *Sharing, shares: *Shares, name: u32, part: Shared.Part, is_up: bool, why: *root.Unsupported) Error!*Shared {
    const before = try s.enter();
    defer before.restore();
    if (gl("glIsTexture")(name) == 0) return root.unsupported(why, .empty);
    // Only binding it tells what it's for
    const target = for (targets) |t| {
        gl("glBindTexture")(t, name);
        if (gl("glGetError")() == 0) break t;
    } else return root.unsupported(why, .not_2d);
    defer gl("glBindTexture")(target, 0);
    const is_cube = target == Gl.GL_TEXTURE_CUBE_MAP;
    const face = if (is_cube) Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X + @min(part.layer, 5) else target;
    const full = [2]u32{ levelOf(face, 0, Gl.GL_TEXTURE_WIDTH), levelOf(face, 0, Gl.GL_TEXTURE_HEIGHT) };
    if (full[0] == 0 or full[1] == 0) return root.unsupported(why, .empty);
    const has_levels = switch (target) {
        Gl.GL_TEXTURE_2D_MULTISAMPLE, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, Gl.GL_TEXTURE_RECTANGLE => false,
        else => true,
    };
    const levels = if (has_levels) opengl.countLevels(face, full[0], full[1]) else 1;
    const level = part.levelOf(full, levels);
    const layer = if (is_cube) face - Gl.GL_TEXTURE_CUBE_MAP_POSITIVE_X else @min(part.layer, levelOf(face, level, Gl.GL_TEXTURE_DEPTH) -| 1);
    const at: Place = .{ .size = Shared.sizeOf(full, level), .full = full, .level = level, .levels = levels, .is_up = is_up };
    // Without all its levels only its base can be read
    const only: ?Only = if (has_levels) .enter(target, level) else null;
    defer if (only) |o| o.leave(target);
    const internal = levelOf(face, level, Gl.GL_TEXTURE_INTERNAL_FORMAT);
    const from: Texture = .{ .name = name, .target = target, .level = level, .layer = layer };

    if (levelOf(face, level, Gl.GL_TEXTURE_COMPRESSED) != 0 and s.newer.glCopyImageSubData != null) if (format.compressedOf(internal)) |blocks| {
        var of = Shared.Of.init(root.toDxgi(blocks).?, full, levels, level) catch unreachable;
        of.is_up = is_up;
        const size = [2]u32{ (at.size[0] + 3) / 4, (at.size[1] + 3) / 4 };
        return s.give(shares, .{ .size = size, .format = if (blocks.block().?.bytes == 8) .DXGI_FORMAT_R32G32_UINT else .DXGI_FORMAT_R32G32B32A32_UINT }, of, .{ .blocks = from });
    };

    const does = &s.does;
    does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, s.frames[0]);
    const color = colorOf(face, level, internal);
    const is_depth = levelOf(face, level, Gl.GL_TEXTURE_DEPTH_SIZE) != 0;
    const attachment = attachmentOf(internal, is_depth);
    switch (target) {
        Gl.GL_TEXTURE_2D_ARRAY, Gl.GL_TEXTURE_3D, Gl.GL_TEXTURE_2D_MULTISAMPLE_ARRAY, Gl.GL_TEXTURE_CUBE_MAP_ARRAY => does.glFramebufferTextureLayer(Gl.GL_READ_FRAMEBUFFER, attachment, name, @intCast(level), @intCast(layer)),
        else => does.glFramebufferTexture2D(Gl.GL_READ_FRAMEBUFFER, attachment, face, name, @intCast(level)),
    }
    defer s.detach(Gl.GL_READ_FRAMEBUFFER, attachment);
    if (s.canRead(is_depth)) return if (is_depth) s.copyDepth(shares, at, attachment, why) else s.copyColor(shares, at, color, .read, internal, why);
    if (is_depth) return root.unsupported(why, .{ .opengl = internal });

    // It can only be drawn from
    calls.clearErrors();
    if (target == Gl.GL_TEXTURE_2D) return s.copyColor(shares, at, color, .{ .drawn = name }, internal, why);
    const copy = s.newer.glCopyImageSubData orelse return root.unsupported(why, .{ .opengl = internal });
    const plain = try s.betweenOf(internal, at.size);
    copy(name, target, @intCast(level), 0, 0, @intCast(layer), plain, Gl.GL_TEXTURE_2D, 0, 0, 0, 0, @intCast(at.size[0]), @intCast(at.size[1]), 1);
    return s.copyColor(shares, at, color, .{ .drawn = plain }, internal, why);
}

/// Of a level of what's bound to `target`.
fn colorOf(target: u32, level: u32, internal: u32) format.Color {
    var color: format.Color = .{ .type = 0, .bits = undefined, .is_srgb = isSrgb(internal) };
    for (&color.bits, [_]u32{ Gl.GL_TEXTURE_RED_SIZE, Gl.GL_TEXTURE_GREEN_SIZE, Gl.GL_TEXTURE_BLUE_SIZE, Gl.GL_TEXTURE_ALPHA_SIZE }) |*b, what| b.* = levelOf(target, level, what);
    const grey = @max(levelOf(target, level, Gl.GL_TEXTURE_LUMINANCE_SIZE), levelOf(target, level, Gl.GL_TEXTURE_INTENSITY_SIZE));
    if (grey != 0) color.bits = .{ grey, grey, grey, @max(color.bits[3], grey) };
    for ([_]u32{ Gl.GL_TEXTURE_RED_TYPE, Gl.GL_TEXTURE_ALPHA_TYPE, Gl.GL_TEXTURE_LUMINANCE_TYPE, Gl.GL_TEXTURE_INTENSITY_TYPE }) |what| color.type = @max(color.type, levelOf(target, level, what));
    return color;
}

/// The levels the bound texture had, with just one meanwhile.
const Only = struct {
    were: [names.len]i32,

    const names = [_]u32{ Gl.GL_TEXTURE_BASE_LEVEL, Gl.GL_TEXTURE_MAX_LEVEL };

    fn enter(target: u32, level: u32) Only {
        var o: Only = undefined;
        for (names, &o.were) |name, *was| {
            gl("glGetTexParameteriv")(target, name, was);
            gl("glTexParameteri")(target, name, @intCast(level));
        }
        return o;
    }

    fn leave(o: *const Only, target: u32) void {
        for (names, o.were) |name, was| gl("glTexParameteri")(target, name, was);
    }
};

pub fn copyTarget(s: *Sharing, shares: *Shares, from: opengl.Target, why: *root.Unsupported) Error!*Shared {
    const size = switch (from) {
        .texture => |x| return s.copyTexture(shares, x.name, .{ .level = .{ .at = x.level }, .layer = x.layer }, true, why),
        inline else => |x| x.size,
    };
    // Its window's minimized
    if (size[0] == 0 or size[1] == 0) return error.DeviceLost;
    const at: Place = .{ .size = size, .full = size, .is_up = true };
    const before = try s.enter();
    defer before.restore();
    const does = &s.does;
    switch (from) {
        .back => |x| {
            does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, 0);
            return if (x.is_depth) s.copyDepth(shares, at, Gl.GL_DEPTH, why) else s.copyColor(shares, at, s.readColor(Gl.GL_BACK_LEFT), .read, 0, why);
        },
        .buffer => |x| {
            const is_depth = format.isDepth(x.format);
            const attachment = attachmentOf(x.format, is_depth);
            does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, s.frames[0]);
            does.glFramebufferRenderbuffer(Gl.GL_READ_FRAMEBUFFER, attachment, Gl.GL_RENDERBUFFER, x.name);
            defer s.detach(Gl.GL_READ_FRAMEBUFFER, attachment);
            if (!s.canRead(is_depth)) return root.unsupported(why, .{ .opengl = x.format });
            return if (is_depth) s.copyDepth(shares, at, attachment, why) else s.copyColor(shares, at, s.readColor(attachment), .read, x.format, why);
        },
        .texture => unreachable,
    }
}

fn attachmentOf(internal: u32, is_depth: bool) u32 {
    if (!is_depth) return Gl.GL_COLOR_ATTACHMENT0;
    return switch (internal) {
        Gl.GL_DEPTH_STENCIL, Gl.GL_DEPTH24_STENCIL8, Gl.GL_DEPTH32F_STENCIL8 => Gl.GL_DEPTH_STENCIL_ATTACHMENT,
        else => Gl.GL_DEPTH_ATTACHMENT,
    };
}

fn isSrgb(internal: u32) bool {
    return switch (internal) {
        // All those between are too
        Gl.GL_SRGB...Gl.GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT, Gl.GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM => true,
        Gl.GL_COMPRESSED_SRGB8_ETC2, Gl.GL_COMPRESSED_SRGB8_PUNCHTHROUGH_ALPHA1_ETC2, Gl.GL_COMPRESSED_SRGB8_ALPHA8_ETC2_EAC => true,
        Gl.GL_COMPRESSED_SRGB8_ALPHA8_ASTC_4x4_KHR...Gl.GL_COMPRESSED_SRGB8_ALPHA8_ASTC_12x12_KHR => true,
        else => false,
    };
}

/// So nothing of the game's stays because of us.
fn detach(s: *const Sharing, frame: u32, attachment: u32) void {
    s.does.glFramebufferRenderbuffer(frame, attachment, Gl.GL_RENDERBUFFER, 0);
}

fn canRead(s: *const Sharing, is_depth: bool) bool {
    // It's incomplete on older drivers with a color to read that isn't there
    gl("glReadBuffer")(if (is_depth) Gl.GL_NONE else Gl.GL_COLOR_ATTACHMENT0);
    return s.does.glCheckFramebufferStatus(Gl.GL_READ_FRAMEBUFFER) == Gl.GL_FRAMEBUFFER_COMPLETE;
}

/// What's bound to read has at `attachment`, 0 if there's none.
fn readHas(s: *const Sharing, attachment: u32, what: u32) u32 {
    const get = s.does.glGetFramebufferAttachmentParameteriv;
    var out: i32 = 0;
    get(Gl.GL_READ_FRAMEBUFFER, attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &out);
    if (out == Gl.GL_NONE) return 0;
    get(Gl.GL_READ_FRAMEBUFFER, attachment, what, &out);
    return @bitCast(out);
}

fn readColor(s: *const Sharing, attachment: u32) format.Color {
    var color: format.Color = .{ .type = s.readHas(attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE), .bits = undefined, .is_srgb = s.readHas(attachment, Gl.GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING) == Gl.GL_SRGB };
    for (&color.bits, [_]u32{ Gl.GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE, Gl.GL_FRAMEBUFFER_ATTACHMENT_GREEN_SIZE, Gl.GL_FRAMEBUFFER_ATTACHMENT_BLUE_SIZE, Gl.GL_FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE }) |*b, what| b.* = s.readHas(attachment, what);
    // NVIDIA's says nothing of those that have a sign
    if (color.type == Gl.GL_NONE) color.type = Gl.GL_SIGNED_NORMALIZED;
    return color;
}

/// Of what's bound to read.
fn copyDepth(s: *Sharing, shares: *Shares, at: Place, attachment: u32, why: *root.Unsupported) Error!*Shared {
    const is_window = attachment == Gl.GL_DEPTH;
    const depth = if (is_window) attachment else Gl.GL_DEPTH_ATTACHMENT;
    const its: Depth = .{
        .depth = s.readHas(depth, Gl.GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE),
        .stencil = s.readHas(if (is_window) Gl.GL_STENCIL else Gl.GL_STENCIL_ATTACHMENT, Gl.GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE),
        .is_float = s.readHas(depth, Gl.GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE) == Gl.GL_FLOAT,
    };
    if (its.depth == 0) return root.unsupported(why, .empty);
    // Only one just like it can have it, and then it's drawn from
    const plain = try s.betweenOf(its.format() catch return error.Failed, at.size);
    const does = &s.does;
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[1]);
    does.glFramebufferTexture2D(Gl.GL_DRAW_FRAMEBUFFER, its.attachment(), Gl.GL_TEXTURE_2D, plain, 0);
    s.blit(at.size, Gl.GL_DEPTH_BUFFER_BIT);
    s.detach(Gl.GL_DRAW_FRAMEBUFFER, its.attachment());
    return s.copyColor(shares, at, .{ .type = Gl.GL_FLOAT, .bits = .{ 32, 0, 0, 0 } }, .{ .drawn = plain }, 0, why);
}

fn blit(s: *const Sharing, size: [2]u32, what: u32) void {
    const wide: i32 = @intCast(size[0]);
    const high: i32 = @intCast(size[1]);
    s.does.glBlitFramebuffer(0, 0, wide, high, 0, 0, wide, high, what, Gl.GL_NEAREST);
}

/// A plain texture for what can't be read as it is.
const Between = struct { internal: u32, size: [2]u32, texture: u32 };

fn betweenOf(s: *Sharing, internal: u32, size: [2]u32) Failure!u32 {
    if (s.between) |*x| {
        if (x.internal == internal and std.meta.eql(x.size, size)) return x.texture;
        gl("glDeleteTextures")(1, &x.texture);
        s.between = null;
    }
    var x: Between = .{ .internal = internal, .size = size, .texture = 0 };
    gl("glGenTextures")(1, &x.texture);
    errdefer gl("glDeleteTextures")(1, &x.texture);
    const bound = calls.integer(Gl.GL_TEXTURE_BINDING_2D);
    gl("glBindTexture")(Gl.GL_TEXTURE_2D, x.texture);
    defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, bound);
    s.does.glTexStorage2D(Gl.GL_TEXTURE_2D, 1, internal, @intCast(size[0]), @intCast(size[1]));
    gl("glTexParameteri")(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MIN_FILTER, Gl.GL_NEAREST);
    try calls.check();
    s.between = x;
    return x.texture;
}

const Texture = struct { name: u32, target: u32, level: u32, layer: u32 };

/// From what's bound to read, a texture's base level, or its blocks.
const How = union(enum) { read, drawn: u32, blocks: Texture };

fn copyColor(s: *Sharing, shares: *Shares, at: Place, color: format.Color, how: How, internal: u32, why: *root.Unsupported) Error!*Shared {
    const as = color.carrier() orelse return root.unsupported(why, .{ .opengl = internal });
    var of = Shared.Of.init(as.dxgi, at.full, at.levels, at.level) catch unreachable;
    of.size = at.size;
    of.format = color.format(as);
    of.is_up = at.is_up;
    if (how == .drawn) try s.prepare(as.color, color.is_srgb);
    return s.give(shares, of.shape(as.dxgi, 1), of, how);
}

fn give(s: *Sharing, shares: *Shares, shape: Shared.Shape, of: Shared.Of, how: How) Error!*Shared {
    const to = try shares.take(s, shape, of);
    errdefer to.it.release();
    const does = &s.does;
    const held = &to.held;
    if (held.as == .object) if (s.dx.?.does.wglDXLockObjectsNV(s.dx.?.handle, 1, &held.as.object.lock) == 0) return error.Failed;
    defer if (held.as == .object) {
        _ = s.dx.?.does.wglDXUnlockObjectsNV(s.dx.?.handle, 1, &held.as.object.lock);
    };
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, held.frame);
    does.glFramebufferRenderbuffer(Gl.GL_DRAW_FRAMEBUFFER, Gl.GL_COLOR_ATTACHMENT0, Gl.GL_RENDERBUFFER, held.buffer);
    switch (how) {
        .read => s.blit(shape.size, Gl.GL_COLOR_BUFFER_BIT),
        .drawn => |x| {
            const bound = calls.integer(Gl.GL_TEXTURE_BINDING_2D);
            gl("glBindTexture")(Gl.GL_TEXTURE_2D, x);
            defer gl("glBindTexture")(Gl.GL_TEXTURE_2D, bound);
            gl("glViewport")(0, 0, @intCast(shape.size[0]), @intCast(shape.size[1]));
            gl("glRecti")(-1, -1, 1, 1);
            does.glUseProgram(0);
        },
        .blocks => |x| s.newer.glCopyImageSubData.?(x.name, x.target, @intCast(x.level), 0, 0, @intCast(x.layer), held.buffer, Gl.GL_RENDERBUFFER, 0, 0, 0, 0, @intCast(of.size[0]), @intCast(of.size[1]), 1),
    }
    if (held.as == .memory) {
        const as = format.Carrier.of(shape.format).?;
        does.glBindFramebuffer(Gl.GL_READ_FRAMEBUFFER, held.frame);
        does.glBindBuffer(Gl.GL_PIXEL_PACK_BUFFER, held.as.memory.buffer);
        gl("glReadPixels")(0, 0, @intCast(shape.size[0]), @intCast(shape.size[1]), as.channels, as.type, null);
        does.glBindBuffer(Gl.GL_PIXEL_PACK_BUFFER, 0);
    }
    try calls.check();
    return to.it;
}

/// What a program draws: a texture as it is, by what its numbers are, or `differ`, with and without samples.
const Kind = enum { color, whole, signed, differs, differs_sampled };

/// Uses the program that draws a texture as it is.
fn prepare(s: *Sharing, color: u32, is_srgb: bool) Failure!void {
    const p = try s.use(switch (color) {
        Gl.GL_UNSIGNED_INT => .whole,
        Gl.GL_INT => .signed,
        else => .color,
    });
    s.does.glUniform1i(s.does.glGetUniformLocation(p, "is_srgb"), @intFromBool(is_srgb));
}

fn use(s: *Sharing, kind: Kind) Failure!u32 {
    const d = &s.does;
    const p = &s.programs[@backingInt(kind)];
    if (p.* == 0) {
        const made = d.glCreateProgram();
        errdefer d.glDeleteProgram(made);
        s.attach(made, Gl.GL_VERTEX_SHADER, "", "void main() { gl_Position = gl_Vertex; }\n");
        const defines = switch (kind) {
            .color => "#define TEXTURE sampler2D\n#define TEXEL vec4\n",
            .whole => "#define TEXTURE usampler2D\n#define TEXEL uvec4\n",
            .signed => "#define TEXTURE isampler2D\n#define TEXEL ivec4\n",
            .differs => "#define TEXTURE sampler2D\n",
            .differs_sampled => "#extension GL_ARB_texture_multisample : require\n#define TEXTURE sampler2DMS\n",
        };
        s.attach(made, Gl.GL_FRAGMENT_SHADER, defines, if (kind == .differs or kind == .differs_sampled) differ else pixel);
        d.glLinkProgram(made);
        var is_linked: i32 = 0;
        d.glGetProgramiv(made, Gl.GL_LINK_STATUS, &is_linked);
        if (is_linked == 0) return error.Failed;
        p.* = made;
    }
    d.glUseProgram(p.*);
    return p.*;
}

/// Makes `channel` of texture `into` 0 where any sample of the depths in two others differs. All are the same size.
pub fn markDiffering(s: *Sharing, into: u32, channel: usize, depths: [2]u32, size: [2]u32, samples: u32) Failure!void {
    const before = try s.enter();
    defer before.restore();
    const does = &s.does;
    const target: u32 = if (samples > 1) Gl.GL_TEXTURE_2D_MULTISAMPLE else Gl.GL_TEXTURE_2D;
    const p = try s.use(if (samples > 1) .differs_sampled else .differs);
    defer does.glUseProgram(0);
    does.glUniform1i(does.glGetUniformLocation(p, "before"), 1);
    does.glUniform1i(does.glGetUniformLocation(p, "samples"), @intCast(samples));
    for (depths, 0..) |x, i| {
        does.glActiveTexture(Gl.GL_TEXTURE0 + @as(u32, @intCast(i)));
        gl("glBindTexture")(target, x);
    }
    defer for ([_]u32{ 1, 0 }) |i| {
        does.glActiveTexture(Gl.GL_TEXTURE0 + i);
        gl("glBindTexture")(target, 0);
    };
    does.glBindFramebuffer(Gl.GL_DRAW_FRAMEBUFFER, s.frames[0]);
    does.glFramebufferTexture2D(Gl.GL_DRAW_FRAMEBUFFER, Gl.GL_COLOR_ATTACHMENT0, target, into, 0);
    defer s.detach(Gl.GL_DRAW_FRAMEBUFFER, Gl.GL_COLOR_ATTACHMENT0);
    gl("glColorMask")(@intFromBool(channel == 0), @intFromBool(channel == 1), @intFromBool(channel == 2), @intFromBool(channel == 3));
    defer gl("glColorMask")(1, 1, 1, 1);
    gl("glViewport")(0, 0, @intCast(size[0]), @intCast(size[1]));
    gl("glRecti")(-1, -1, 1, 1);
    try calls.check();
}

fn attach(s: *const Sharing, program: u32, kind: u32, defines: [:0]const u8, code: [:0]const u8) void {
    const d = &s.does;
    const shader = d.glCreateShader(kind);
    // It stays with its program
    defer d.glDeleteShader(shader);
    var parts = [_]?[*:0]const u8{ "#version 130\n", defines.ptr, code.ptr };
    d.glShaderSource(shader, parts.len, &parts[0], null);
    d.glCompileShader(shader);
    d.glAttachShader(program, shader);
}

/// Reading an sRGB one decodes it.
const pixel =
    \\uniform TEXTURE tex;
    \\uniform bool is_srgb;
    \\out TEXEL result;
    \\
    \\void main()
    \\{
    \\    result = texelFetch(tex, ivec2(gl_FragCoord.xy), 0);
    \\    vec3 c = vec3(result.rgb);
    \\    if (is_srgb) result.rgb = TEXEL(mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, vec3(greaterThan(c, vec3(0.0031308)))), 0).rgb;
    \\}
    \\
;

const differ =
    \\uniform TEXTURE after;
    \\uniform TEXTURE before;
    \\uniform int samples;
    \\
    \\void main()
    \\{
    \\    ivec2 at = ivec2(gl_FragCoord.xy);
    \\    bool is_other = false;
    \\    for (int i = 0; i < samples; i++)
    \\        is_other = is_other || texelFetch(after, at, i).r != texelFetch(before, at, i).r;
    \\    if (!is_other)
    \\        discard;
    \\    gl_FragColor = vec4(0.0);
    \\}
    \\
;
