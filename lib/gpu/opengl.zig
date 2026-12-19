//! Draws with OpenGL on our own context, so the game's state is never touched. Uses OpenGL 1.1's fixed functions, which every driver has. No HDR.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const math = @import("lib_math");
const root = @import("root.zig");
const d3d11 = @import("d3d11.zig");
const Live = @import("Live.zig");

const sys = os.sys;
const Gl = sys.Win32.Graphics.OpenGL;
const HDC = sys.Win32.Graphics.Gdi.HDC;
const HANDLE = sys.Win32.Foundation.HANDLE;
const D = sys.Win32.Graphics.Direct3D11;
const com = os.com;
const Error = root.Error;

// From OpenGL 1.2 on, so Windows' has none of them
const GL_CLAMP_TO_EDGE = 0x812F;
const GL_TEXTURE_MAX_LEVEL = 0x813D;
const BlendFuncSeparate = *const fn (u32, u32, u32, u32) callconv(.winapi) void;

/// `opengl32.dll`'s `name`.
fn gl(comptime name: []const u8) ?@field(Gl, name ++ "_fn") {
    return os.module.lazy("opengl32.dll", name, @field(Gl, name ++ "_fn"));
}

/// The driver's `name`, while a context's current.
fn extension(comptime T: type, name: [:0]const u8) ?T {
    const p = gl("wglGetProcAddress").?(@constCast(name.ptr)) orelse return null;
    return switch (@intFromPtr(p)) {
        // What some drivers give for none
        1, 2, 3, std.math.maxInt(usize) => null,
        else => @ptrCast(p),
    };
}

/// See `root.Guest`.
pub const Guest = struct {
    dc: HDC,
    context: Gl.HGLRC,
    separate: ?BlendFuncSeparate,

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        const make = gl("wglCreateContext") orelse return error.Failed;
        const dc: HDC = @fromBackingInt(@bitCast(handles.dc));
        var g: Guest = .{ .dc = dc, .context = sys.opt(make(dc)) orelse return error.Failed, .separate = null };
        errdefer _ = gl("wglDeleteContext").?(g.context);
        const before: Current = try .take(&g);
        defer before.restore();
        g.separate = extension(BlendFuncSeparate, "glBlendFuncSeparate");
        return g;
    }

    /// Its textures go with its context.
    pub fn deinit(g: *Guest) void {
        _ = gl("wglDeleteContext").?(g.context);
    }

    pub fn letGo(_: *Guest) void {}

    /// The game's current state, to restore after ours.
    const Current = struct {
        dc: HDC,
        context: Gl.HGLRC,

        fn take(g: *const Guest) Error!Current {
            const before: Current = .{ .dc = gl("wglGetCurrentDC").?(), .context = gl("wglGetCurrentContext").?() };
            if (!sys.ok(gl("wglMakeCurrent").?(g.dc, g.context))) return error.Failed;
            // Only ours count from here
            for (0..16) |_| if (gl("glGetError").?() == 0) break;
            return before;
        }

        fn restore(c: Current) void {
            _ = gl("wglMakeCurrent").?(c.dc, c.context);
        }
    };

    fn check() Error!void {
        if (gl("glGetError").?() != 0) return error.Failed;
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        const before: Current = try .take(g);
        defer before.restore();
        var tex: u32 = 0;
        gl("glGenTextures").?(1, &tex);
        if (tex == 0) return error.Failed;
        errdefer gl("glDeleteTextures").?(1, &tex);
        gl("glBindTexture").?(Gl.GL_TEXTURE_2D, tex);
        defer gl("glBindTexture").?(Gl.GL_TEXTURE_2D, 0);
        filter(if (levels.len > 1) Gl.GL_LINEAR_MIPMAP_LINEAR else Gl.GL_LINEAR, Gl.GL_LINEAR);
        const set = gl("glTexParameteri").?;
        set(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        set(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        // Else it needs every level down to one pixel
        if (levels.len > 1) set(Gl.GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, @intCast(levels.len - 1));
        rows(0);
        for (levels, 0..) |l, i| gl("glTexImage2D").?(Gl.GL_TEXTURE_2D, @intCast(i), Gl.GL_RGBA8, @intCast(l.width), @intCast(l.height), 0, Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, @constCast(l.data));
        try check();
        return tex;
    }

    pub fn update(g: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        const before: Current = try .take(g);
        defer before.restore();
        gl("glBindTexture").?(Gl.GL_TEXTURE_2D, @intCast(texture));
        defer gl("glBindTexture").?(Gl.GL_TEXTURE_2D, 0);
        rows(pitch / 4);
        gl("glTexSubImage2D").?(Gl.GL_TEXTURE_2D, 0, @intCast(at.x), @intCast(at.y), @intCast(at.width), @intCast(at.height), Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, @constCast(pixels));
        return check();
    }

    /// How the bound texture is drawn smaller and bigger than it is.
    fn filter(smaller: i32, bigger: i32) void {
        const set = gl("glTexParameteri").?;
        set(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MIN_FILTER, smaller);
        set(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MAG_FILTER, bigger);
    }

    /// Sets how many pixels each row is from the last, or 0 for the image's width.
    fn rows(length: u32) void {
        gl("glPixelStorei").?(Gl.GL_UNPACK_ALIGNMENT, 1);
        gl("glPixelStorei").?(Gl.GL_UNPACK_ROW_LENGTH, @intCast(length));
    }

    pub fn destroy(g: *Guest, texture: root.Texture) void {
        const before = Current.take(g) catch return;
        defer before.restore();
        const name: u32 = @intCast(texture);
        gl("glDeleteTextures").?(1, @constCast(&name));
    }

    // Drawing

    pub fn draw(g: *Guest, handles: anytype, f: root.Frame) Error!void {
        // One window can have another DC each frame
        g.dc = @fromBackingInt(@bitCast(handles.dc));
        const before: Current = try .take(g);
        defer before.restore();
        const w: i32 = @intCast(f.width);
        const h: i32 = @intCast(f.height);
        gl("glViewport").?(0, 0, w, h);
        for ([_]u32{ Gl.GL_LIGHTING, Gl.GL_CULL_FACE, Gl.GL_DEPTH_TEST, Gl.GL_STENCIL_TEST, Gl.GL_ALPHA_TEST, Gl.GL_FOG }) |off| gl("glDisable").?(off);
        for ([_]u32{ Gl.GL_BLEND, Gl.GL_SCISSOR_TEST, Gl.GL_TEXTURE_2D }) |on| gl("glEnable").?(on);
        if (g.separate) |blend| blend(Gl.GL_SRC_ALPHA, Gl.GL_ONE_MINUS_SRC_ALPHA, Gl.GL_ONE, Gl.GL_ONE_MINUS_SRC_ALPHA) else gl("glBlendFunc").?(Gl.GL_SRC_ALPHA, Gl.GL_ONE_MINUS_SRC_ALPHA);
        gl("glPolygonMode").?(Gl.GL_FRONT_AND_BACK, Gl.GL_FILL);
        gl("glShadeModel").?(Gl.GL_SMOOTH);
        gl("glTexEnvi").?(Gl.GL_TEXTURE_ENV, Gl.GL_TEXTURE_ENV_MODE, Gl.GL_MODULATE);
        for ([_]u32{ Gl.GL_TEXTURE, Gl.GL_MODELVIEW, Gl.GL_PROJECTION }) |matrix| {
            gl("glMatrixMode").?(matrix);
            gl("glLoadIdentity").?();
        }
        // Y down, as the vertices are
        const x: f64 = f.origin[0];
        const y: f64 = f.origin[1];
        gl("glOrtho").?(x, x + @as(f64, @floatFromInt(w)) / f.scale, y + @as(f64, @floatFromInt(h)) / f.scale, y, -1, 1);
        for ([_]u32{ Gl.GL_VERTEX_ARRAY, Gl.GL_TEXTURE_COORD_ARRAY, Gl.GL_COLOR_ARRAY }) |array| gl("glEnableClientState").?(array);
        defer gl("glBindTexture").?(Gl.GL_TEXTURE_2D, 0);

        const stride = @sizeOf(root.Vertex);
        for (f.lists) |l| {
            // Draws each list from its own offset, as indices can't be offset
            const one: root.Frame = .{ .lists = &.{l}, .origin = f.origin, .scale = f.scale, .width = f.width, .height = f.height };
            var draws = one.draws();
            while (draws.next()) |cmd| {
                gl("glScissor").?(cmd.cut[0], h - cmd.cut[3], cmd.cut[2] - cmd.cut[0], cmd.cut[3] - cmd.cut[1]);
                gl("glBindTexture").?(Gl.GL_TEXTURE_2D, @intCast(cmd.texture));
                var smaller: i32 = undefined;
                if (cmd.sharp) {
                    gl("glGetTexParameteriv").?(Gl.GL_TEXTURE_2D, Gl.GL_TEXTURE_MIN_FILTER, @ptrCast(&smaller));
                    filter(Gl.GL_NEAREST, Gl.GL_NEAREST);
                }
                // It's the texture's, so it's put back for what else draws it
                defer if (cmd.sharp) filter(smaller, Gl.GL_LINEAR);
                const first: *root.Vertex = @constCast(&l.vertices[cmd.vertex]);
                gl("glVertexPointer").?(2, Gl.GL_FLOAT, stride, &first.x);
                gl("glTexCoordPointer").?(2, Gl.GL_FLOAT, stride, &first.u);
                gl("glColorPointer").?(4, Gl.GL_UNSIGNED_BYTE, stride, &first.color);
                gl("glDrawElements").?(Gl.GL_TRIANGLES, @intCast(cmd.count), Gl.GL_UNSIGNED_INT, @constCast(&l.indices[cmd.first]));
            }
        }
        return check();
    }
};

/// See `root.capture`.
pub fn capture(a: std.mem.Allocator, handles: anytype, size: [2]u32) root.CaptureError!root.Captured {
    var g: Guest = try .init(a, handles);
    defer g.deinit();
    const pitch = @as(usize, size[0]) * 4;
    const up = try a.alloc(u8, pitch * size[1]);
    defer a.free(up);
    {
        const before: Guest.Current = try .take(&g);
        defer before.restore();
        gl("glReadBuffer").?(Gl.GL_BACK);
        gl("glPixelStorei").?(Gl.GL_PACK_ALIGNMENT, 1);
        gl("glReadPixels").?(0, 0, @intCast(size[0]), @intCast(size[1]), Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, up.ptr);
        try Guest.check();
    }
    return .copy(a, up.ptr, pitch, size[0], size[1], .DXGI_FORMAT_R8G8B8A8_UNORM, true);
}

/// See `root.read`. In the game's context, which is current as it presents, as a texture name means nothing in ours. Puts back
/// what it changes. Compressed ones as they are, float ones as halves and the rest as 8 bits.
pub fn readTexture(a: std.mem.Allocator, texture: root.Texture2D) root.CaptureError!root.Read {
    if (sys.opt(gl("wglGetCurrentContext").?()) == null) return error.Failed;
    const name: u32 = @intCast(texture.handle);
    // Only ours count after this
    for (0..16) |_| if (gl("glGetError").?() == 0) break;
    if (name == 0 or gl("glIsTexture").?(name) == 0) return error.Unsupported;
    const saved: Saved = .take();
    defer saved.restore();
    gl("glBindTexture").?(Gl.GL_TEXTURE_2D, name);
    // Made for another target
    if (gl("glGetError").?() != 0) return error.Unsupported;
    const width = Saved.parameter(0, Gl.GL_TEXTURE_WIDTH);
    const height = Saved.parameter(0, Gl.GL_TEXTURE_HEIGHT);
    const internal = Saved.parameter(0, GL_TEXTURE_INTERNAL_FORMAT);
    if (gl("glGetError").?() != 0 or width == 0 or height == 0) return error.Unsupported;
    // OpenGL 1.3's, so Windows' own 1.1 says it's a bad enum
    const compressed = Saved.parameter(0, GL_TEXTURE_COMPRESSED) != 0 and gl("glGetError").?() == 0;
    for (0..16) |_| if (gl("glGetError").?() == 0) break;
    const as: ReadAs = if (compressed) .{ .format = compressedOf(internal) orelse return error.Unsupported } else .of(internal);
    const get_compressed = extension(GetCompressedTexImage, "glGetCompressedTexImage");
    if (compressed and get_compressed == null) return error.Unsupported;
    // Each half the last, for as long as it has them
    var count: u32 = 1;
    while (count < 32 and Saved.parameter(count, Gl.GL_TEXTURE_WIDTH) == @max(width >> @intCast(count), 1)) count += 1;
    _ = gl("glGetError").?();
    var levels: root.Levels = try .init(a, as.format, width, height, count);
    errdefer levels.deinit(a);
    for (0..count) |l| {
        const room = levels.place(@intCast(l));
        if (compressed) get_compressed.?(Gl.GL_TEXTURE_2D, @intCast(l), room.ptr) else gl("glGetTexImage").?(Gl.GL_TEXTURE_2D, @intCast(l), Gl.GL_RGBA, as.pixel, room.ptr);
    }
    if (gl("glGetError").?() != 0) return error.Failed;
    return levels.read;
}

const GetCompressedTexImage = *const fn (target: u32, level: i32, pixels: *anyopaque) callconv(.winapi) void;
const BindBuffer = *const fn (target: u32, buffer: u32) callconv(.winapi) void;
const GL_TEXTURE_INTERNAL_FORMAT = 0x1003;
const GL_TEXTURE_COMPRESSED = 0x86A1;
const GL_HALF_FLOAT = 0x140B;
const GL_PIXEL_PACK_BUFFER = 0x88EB;
const GL_PIXEL_PACK_BUFFER_BINDING = 0x88ED;
const GL_PACK_ROW_LENGTH = 0x0D02;
const GL_PACK_SKIP_ROWS = 0x0D03;
const GL_PACK_SKIP_PIXELS = 0x0D04;
const GL_PACK_ALIGNMENT = 0x0D05;
const GL_TEXTURE_BINDING_2D = 0x8069;

/// The game's state a read touches, set for reading packed rows into memory.
const Saved = struct {
    texture: i32,
    pack: [4]i32,

    /// 0 if there's no pixel buffer, before OpenGL 2.1.
    pack_buffer: i32 = 0,

    const packing = [_]u32{ GL_PACK_ROW_LENGTH, GL_PACK_SKIP_ROWS, GL_PACK_SKIP_PIXELS, GL_PACK_ALIGNMENT };

    fn integer(name: u32) i32 {
        var out: i32 = 0;
        gl("glGetIntegerv").?(name, &out);
        return out;
    }

    /// Of the bound texture's level `l`, 0 if it has none.
    fn parameter(l: u32, name: u32) u32 {
        var out: i32 = 0;
        gl("glGetTexLevelParameteriv").?(Gl.GL_TEXTURE_2D, @intCast(l), name, &out);
        return @bitCast(out);
    }

    fn take() Saved {
        var s: Saved = .{ .texture = integer(GL_TEXTURE_BINDING_2D), .pack = undefined };
        for (packing, &s.pack) |name, *value| value.* = integer(name);
        for (packing) |name| gl("glPixelStorei").?(name, if (name == GL_PACK_ALIGNMENT) 1 else 0);
        if (extension(BindBuffer, "glBindBuffer")) |bind| {
            s.pack_buffer = integer(GL_PIXEL_PACK_BUFFER_BINDING);
            bind(GL_PIXEL_PACK_BUFFER, 0);
        }
        return s;
    }

    fn restore(s: Saved) void {
        gl("glBindTexture").?(Gl.GL_TEXTURE_2D, @bitCast(s.texture));
        for (packing, s.pack) |name, value| gl("glPixelStorei").?(name, value);
        if (extension(BindBuffer, "glBindBuffer")) |bind| bind(GL_PIXEL_PACK_BUFFER, @bitCast(s.pack_buffer));
    }
};

/// What an uncompressed texture's read as.
const ReadAs = struct {
    format: root.Format,

    /// What each channel's read as.
    pixel: u32 = Gl.GL_UNSIGNED_BYTE,

    fn of(internal: u32) ReadAs {
        return switch (internal) {
            // RGBA, RGB, R and RG of 16 and 32 bit floats, R11G11B10 and RGB9E5
            0x881A, 0x881B, 0x8814, 0x8815, 0x822D, 0x822E, 0x822F, 0x8230, 0x8C3A, 0x8C3D => .{ .format = .DXGI_FORMAT_R16G16B16A16_FLOAT, .pixel = GL_HALF_FLOAT },
            0x8C41, 0x8C43 => .{ .format = .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB },
            else => .{ .format = .DXGI_FORMAT_R8G8B8A8_UNORM },
        };
    }
};

/// A compressed internal format as DXGI has it, of those read back.
fn compressedOf(internal: u32) ?root.Format {
    return switch (internal) {
        0x83F0, 0x83F1 => .DXGI_FORMAT_BC1_UNORM,
        0x8C4C, 0x8C4D => .DXGI_FORMAT_BC1_UNORM_SRGB,
        0x83F2 => .DXGI_FORMAT_BC2_UNORM,
        0x83F3 => .DXGI_FORMAT_BC3_UNORM,
        0x8C4F => .DXGI_FORMAT_BC3_UNORM_SRGB,
        0x8DBB => .DXGI_FORMAT_BC4_UNORM,
        0x8DBD => .DXGI_FORMAT_BC5_UNORM,
        0x8E8F => .DXGI_FORMAT_BC6H_UF16,
        0x8E8C => .DXGI_FORMAT_BC7_UNORM,
        0x8E8D => .DXGI_FORMAT_BC7_UNORM_SRGB,
        else => null,
    };
}

/// The game's frames in textures our device can open. OpenGL can't share its own, so frames are drawn to a D3D11 texture through `WGL_NV_DX_interop2`.
pub const Shared = struct {
    /// Ours, which shares a pixel format with the game's window.
    guest: Guest,
    on: d3d11.Device,
    does: Does,

    /// `on`, as OpenGL knows it.
    dx: HANDLE,

    /// The target to draw on. A multisampled frame is resolved first, which can't flip it.
    target: u32 = 0,
    resolved: u32 = 0,
    timer: ?Timer,

    window: window.Handle,
    desc: D.D3D11_TEXTURE2D_DESC = .{},
    sized: ?Sized = null,

    /// Things made for one size.
    const Sized = struct {
        texture: *D.ID3D11Texture2D,

        /// The texture as a renderbuffer, and its lock.
        buffer: u32,
        object: HANDLE,

        /// What a multisampled frame's resolved into, or 0.
        plain: u32,
        shared: d3d11.Shared,
    };

    const GL_READ_FRAMEBUFFER = 0x8CA8;
    const GL_DRAW_FRAMEBUFFER = 0x8CA9;
    const GL_RENDERBUFFER = 0x8D41;
    const GL_COLOR_ATTACHMENT0 = 0x8CE0;
    const GL_SAMPLE_BUFFERS = 0x80A8;
    const WGL_ACCESS_WRITE_DISCARD_NV = 2;

    /// What drivers have past OpenGL 1.1, named as they name them.
    const Does = struct {
        wglDXOpenDeviceNV: *const fn (device: *anyopaque) callconv(.winapi) ?*anyopaque,
        wglDXCloseDeviceNV: *const fn (dx: HANDLE) callconv(.winapi) i32,
        wglDXRegisterObjectNV: *const fn (dx: HANDLE, object: *anyopaque, name: u32, kind: u32, access: u32) callconv(.winapi) ?*anyopaque,
        wglDXUnregisterObjectNV: *const fn (dx: HANDLE, object: HANDLE) callconv(.winapi) i32,
        wglDXLockObjectsNV: *const fn (dx: HANDLE, count: i32, objects: *const HANDLE) callconv(.winapi) i32,
        wglDXUnlockObjectsNV: *const fn (dx: HANDLE, count: i32, objects: *const HANDLE) callconv(.winapi) i32,
        glGenFramebuffers: *const fn (count: i32, names: *u32) callconv(.winapi) void,
        glBindFramebuffer: *const fn (target: u32, name: u32) callconv(.winapi) void,
        glFramebufferRenderbuffer: *const fn (target: u32, attachment: u32, kind: u32, name: u32) callconv(.winapi) void,
        glBlitFramebuffer: *const fn (x0: i32, y0: i32, x1: i32, y1: i32, to_x0: i32, to_y0: i32, to_x1: i32, to_y1: i32, mask: u32, filter: u32) callconv(.winapi) void,
        glGenRenderbuffers: *const fn (count: i32, names: *u32) callconv(.winapi) void,
        glDeleteRenderbuffers: *const fn (count: i32, names: *const u32) callconv(.winapi) void,
        glBindRenderbuffer: *const fn (target: u32, name: u32) callconv(.winapi) void,
        glRenderbufferStorage: *const fn (target: u32, format: u32, width: i32, height: i32) callconv(.winapi) void,

        /// Null if any are missing.
        fn load() ?Does {
            var d: Does = undefined;
            const info = @typeInfo(Does).@"struct";
            inline for (info.field_names, info.field_types) |name, T| @field(d, name) = extension(T, name) orelse return null;
            return d;
        }
    };

    /// Whether the driver can, while a context's current.
    pub fn available() bool {
        return Does.load() != null;
    }

    /// The frame about to be shown.
    pub const Back = struct {
        handles: struct { dc: usize },
        window: window.Handle,
        size: math.Size,

        pub fn of(handles: anytype) Error!Back {
            const dc: HDC = @fromBackingInt(@bitCast(handles.dc));
            const w = sys.opt(sys.Win32.Graphics.Gdi.WindowFromDC(dc)) orelse return error.Failed;
            return .{ .handles = .{ .dc = handles.dc }, .window = w, .size = window.clientSize(w) };
        }

        pub fn release(_: *const Back) void {}
    };

    pub fn init(back: *const Back) Error!Shared {
        var guest: Guest = try .init(undefined, back.handles);
        errdefer guest.deinit();
        const before: Guest.Current = try .take(&guest);
        defer before.restore();
        const does = Does.load() orelse return error.Failed;
        // Nothing but copies is asked of it
        const on = d3d11.Device.createQuiet() catch return error.Failed;
        errdefer on.release();
        const dx: HANDLE = handleOf(does.wglDXOpenDeviceNV(on.device)) orelse return error.Failed;
        errdefer _ = does.wglDXCloseDeviceNV(dx);
        var s: Shared = .{ .guest = guest, .on = on, .does = does, .dx = dx, .timer = Timer.init(), .window = back.window };
        does.glGenFramebuffers(1, &s.target);
        does.glGenFramebuffers(1, &s.resolved);
        try s.size(back);
        return s;
    }

    fn handleOf(p: ?*anyopaque) ?HANDLE {
        return @fromBackingInt(@bitCast(@intFromPtr(p orelse return null)));
    }

    /// With our context current.
    fn size(s: *Shared, back: *const Back) Error!void {
        // Minimized
        if (back.size.width == 0 or back.size.height == 0) return error.DeviceLost;
        const d = &s.does;
        const texture = try s.on.texture(back.size.width, back.size.height, 1, .DXGI_FORMAT_R8G8B8A8_UNORM, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true }, .{});
        errdefer com.release(texture);
        texture.GetDesc(&s.desc);
        var buffers: [2]u32 = .{ 0, 0 };
        errdefer for (buffers) |b| if (b != 0) d.glDeleteRenderbuffers(1, &b);
        d.glGenRenderbuffers(1, &buffers[0]);
        const object = handleOf(d.wglDXRegisterObjectNV(s.dx, texture, buffers[0], GL_RENDERBUFFER, WGL_ACCESS_WRITE_DISCARD_NV)) orelse return error.Failed;
        errdefer _ = d.wglDXUnregisterObjectNV(s.dx, object);
        var samples: i32 = 0;
        gl("glGetIntegerv").?(GL_SAMPLE_BUFFERS, &samples);
        if (samples > 0) {
            d.glGenRenderbuffers(1, &buffers[1]);
            d.glBindRenderbuffer(GL_RENDERBUFFER, buffers[1]);
            d.glRenderbufferStorage(GL_RENDERBUFFER, Gl.GL_RGBA8, @intCast(s.desc.Width), @intCast(s.desc.Height));
            for ([_]u32{ GL_READ_FRAMEBUFFER, GL_DRAW_FRAMEBUFFER }) |target| {
                d.glBindFramebuffer(target, s.resolved);
                d.glFramebufferRenderbuffer(target, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, buffers[1]);
                d.glBindFramebuffer(target, 0);
            }
            try Guest.check();
        }
        const shared: d3d11.Shared = try .init(&.{ .on = s.on, .texture = texture, .desc = s.desc });
        s.sized = .{ .texture = texture, .buffer = buffers[0], .object = object, .plain = buffers[1], .shared = shared };
    }

    /// With our context current, unless its window's gone.
    fn unsize(s: *Shared, current: bool) void {
        const z = if (s.sized) |*x| x else return;
        z.shared.deinit();
        if (current) {
            _ = s.does.wglDXUnregisterObjectNV(s.dx, z.object);
            for ([_]u32{ z.buffer, z.plain }) |b| if (b != 0) s.does.glDeleteRenderbuffers(1, &b);
        }
        com.release(z.texture);
        s.sized = null;
    }

    pub fn deinit(s: *Shared) void {
        const before: ?Guest.Current = Guest.Current.take(&s.guest) catch null;
        s.unsize(before != null);
        if (before) |b| {
            _ = s.does.wglDXCloseDeviceNV(s.dx);
            b.restore();
        }
        // The rest of OpenGL's objects go with it
        s.guest.deinit();
        s.on.release();
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        return s.sized != null and s.window == back.window and s.desc.Width == back.size.width and s.desc.Height == back.size.height;
    }

    /// Switches to frames like `back` on the same device, as making a new one is slow. False if it can't.
    pub fn refit(s: *Shared, back: *const Back) Error!bool {
        if (s.window != back.window) return false;
        s.guest.dc = @fromBackingInt(@bitCast(back.handles.dc));
        const before: Guest.Current = try .take(&s.guest);
        defer before.restore();
        s.unsize(true);
        try s.size(back);
        return true;
    }

    /// False if there's no free texture to copy to.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        const z = &s.sized.?;
        {
            // One window can have another DC each frame
            s.guest.dc = @fromBackingInt(@bitCast(back.handles.dc));
            const before: Guest.Current = try .take(&s.guest);
            defer before.restore();
            const d = &s.does;
            if (d.wglDXLockObjectsNV(s.dx, 1, &z.object) == 0) return error.Failed;
            defer _ = d.wglDXUnlockObjectsNV(s.dx, 1, &z.object);
            const w: i32 = @intCast(s.desc.Width);
            const h: i32 = @intCast(s.desc.Height);
            const timed = if (s.timer) |*t| t.begin() else false;
            if (z.plain != 0) {
                d.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, s.resolved);
                d.glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, Gl.GL_COLOR_BUFFER_BIT, Gl.GL_NEAREST);
                d.glBindFramebuffer(GL_READ_FRAMEBUFFER, s.resolved);
            }
            d.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, s.target);
            d.glFramebufferRenderbuffer(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, z.buffer);
            // Its rows go up
            d.glBlitFramebuffer(0, 0, w, h, 0, h, w, 0, Gl.GL_COLOR_BUFFER_BIT, Gl.GL_NEAREST);
            for ([_]u32{ GL_READ_FRAMEBUFFER, GL_DRAW_FRAMEBUFFER }) |target| d.glBindFramebuffer(target, 0);
            if (timed) s.timer.?.end();
            try Guest.check();
        }
        // Nothing's shown with it, which would send it off
        defer s.on.context.Flush();
        return z.shared.copy(&.{ .on = s.on, .texture = z.texture, .desc = s.desc }, sent, reading);
    }

    pub fn arrived(s: *Shared) Error!?Live.Arrived {
        return s.sized.?.shared.arrived();
    }

    pub fn given(s: *const Shared) Live.Given {
        return s.sized.?.shared.given();
    }

    /// GPU time for drawing the last frame, in nanoseconds, returned once per result. Doesn't include the copy after it.
    pub fn took(s: *Shared) ?u64 {
        const t = if (s.timer) |*x| x else return null;
        if (!t.waiting) return null;
        const before = Guest.Current.take(&s.guest) catch return null;
        defer before.restore();
        return t.read();
    }
};

/// Measures GPU time on our context, one piece of work at a time. Our context must be current.
const Timer = struct {
    does: Does,
    names: [2]u32 = undefined,
    waiting: bool = false,

    const GL_TIMESTAMP = 0x8E28;
    const GL_QUERY_RESULT = 0x8866;
    const GL_QUERY_RESULT_AVAILABLE = 0x8867;

    const Does = struct {
        glGenQueries: *const fn (count: i32, names: *u32) callconv(.winapi) void,
        glQueryCounter: *const fn (name: u32, kind: u32) callconv(.winapi) void,
        glGetQueryObjectiv: *const fn (name: u32, what: u32, out: *i32) callconv(.winapi) void,
        glGetQueryObjectui64v: *const fn (name: u32, what: u32, out: *u64) callconv(.winapi) void,
    };

    /// Null if the driver can't.
    fn init() ?Timer {
        var t: Timer = .{ .does = undefined };
        const info = @typeInfo(Does).@"struct";
        inline for (info.field_names, info.field_types) |name, T| @field(t.does, name) = extension(T, name) orelse return null;
        t.does.glGenQueries(t.names.len, &t.names[0]);
        return t;
    }

    /// False if the last isn't known yet.
    fn begin(t: *Timer) bool {
        if (t.waiting) return false;
        t.does.glQueryCounter(t.names[0], GL_TIMESTAMP);
        return true;
    }

    fn end(t: *Timer) void {
        t.does.glQueryCounter(t.names[1], GL_TIMESTAMP);
        t.waiting = true;
    }

    fn read(t: *Timer) ?u64 {
        var there: i32 = 0;
        t.does.glGetQueryObjectiv(t.names[1], GL_QUERY_RESULT_AVAILABLE, &there);
        if (there == 0) return null;
        t.waiting = false;
        var times: [2]u64 = .{ 0, 0 };
        for (t.names, &times) |name, *out| t.does.glGetQueryObjectui64v(name, GL_QUERY_RESULT, out);
        return times[1] -| times[0];
    }
};
