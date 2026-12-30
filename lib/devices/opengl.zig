//! Our own OpenGL context, for tests.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");

const sys = os.sys;
const Gl = sys.Win32.Graphics.OpenGL;
const Gdi = sys.Win32.Graphics.Gdi;

/// `opengl32.dll`'s `name`, looked up, as few games load it.
pub fn wgl(comptime name: []const u8) ?@field(Gl, name ++ "_fn") {
    return os.module.lazy("opengl32.dll", name, @field(Gl, name ++ "_fn"));
}

pub const Context = struct {
    window: window.Handle,
    owns_window: bool,
    dc: Gdi.HDC,
    context: Gl.HGLRC,

    pub fn create() !Context {
        const w = try window.createHidden();
        errdefer window.destroy(w);
        var c = try createOn(w);
        c.owns_window = true;
        return c;
    }

    /// For `w`, which it leaves be. Current on this thread since.
    pub fn createOn(w: window.Handle) !Context {
        const make = wgl("wglCreateContext") orelse return error.NoOpenGL;
        const dc = sys.opt(Gdi.GetDC(w)) orelse return error.NoDc;
        errdefer _ = Gdi.ReleaseDC(w, dc);
        try setFormat(dc);
        var c: Context = .{ .window = w, .owns_window = false, .dc = dc, .context = undefined };
        c.context = sys.opt(make(dc)) orelse return error.CreateContextFailed;
        errdefer _ = wgl("wglDeleteContext").?(c.context);
        if (!c.makeCurrent()) return error.MakeCurrentFailed;
        return c;
    }

    pub fn destroy(c: Context) void {
        if (wgl("wglGetCurrentContext").?() == c.context) clearCurrent();
        _ = wgl("wglDeleteContext").?(c.context);
        _ = Gdi.ReleaseDC(c.window, c.dc);
        if (c.owns_window) window.destroy(c.window);
    }

    pub fn makeCurrent(c: Context) bool {
        return sys.ok(wgl("wglMakeCurrent").?(c.dc, c.context));
    }

    /// False on Windows' own OpenGL 1.1, which a PC with no graphics card has.
    pub fn hasDriver(_: Context) bool {
        const version: [*:0]const u8 = @ptrCast(wgl("glGetString").?(Gl.GL_VERSION) orelse return false);
        return !std.mem.startsWith(u8, std.mem.span(version), "1.1");
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(c: Context) struct { context: usize, dc: usize } {
        return .{ .context = @bitCast(@backingInt(c.context)), .dc = @bitCast(@backingInt(c.dc)) };
    }

    /// Every pixel of its next frame `color`.
    pub fn paint(_: Context, color: [4]f32) !void {
        wgl("glClearColor").?(color[0], color[1], color[2], color[3]);
        wgl("glClear").?(Gl.GL_COLOR_BUFFER_BIT);
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(c: Context, a: std.mem.Allocator) ![]u8 {
        const size = window.clientSize(c.window);
        const row = @as(usize, size.width) * 4;
        const up = try a.alloc(u8, row * size.height);
        defer a.free(up);
        wgl("glReadBuffer").?(Gl.GL_BACK);
        wgl("glPixelStorei").?(Gl.GL_PACK_ALIGNMENT, 1);
        wgl("glReadPixels").?(0, 0, @intCast(size.width), @intCast(size.height), Gl.GL_RGBA, Gl.GL_UNSIGNED_BYTE, up.ptr);
        const out = try a.alloc(u8, up.len);
        // Its rows go up
        for (0..size.height) |y| @memcpy(out[y * row ..][0..row], up[(size.height - 1 - y) * row ..][0..row]);
        return out;
    }

    /// Through gdi32's, as most games do.
    pub fn swap(c: Context) bool {
        return sys.ok(Gl.SwapBuffers(c.dc));
    }
};

pub fn clearCurrent() void {
    _ = wgl("wglMakeCurrent").?(sys.none(Gdi.HDC), sys.none(Gl.HGLRC));
}

/// One to draw to a window with. It can only be set once, so one it has already stays.
pub fn setFormat(dc: Gdi.HDC) !void {
    if (Gl.GetPixelFormat(dc) != 0) return;
    var format: Gl.PIXELFORMATDESCRIPTOR = .{
        .nSize = @sizeOf(Gl.PIXELFORMATDESCRIPTOR),
        .nVersion = 1,
        .dwFlags = .{ .PFD_DRAW_TO_WINDOW = true, .PFD_SUPPORT_OPENGL = true, .PFD_DOUBLEBUFFER = true },
        .iPixelType = .PFD_TYPE_RGBA,
        .cColorBits = 32,
        .cAlphaBits = 8,
        .cDepthBits = 24,
        .cStencilBits = 8,
    };
    const index = Gl.ChoosePixelFormat(dc, &format);
    if (index == 0 or !sys.ok(Gl.SetPixelFormat(dc, index, &format))) return error.NoPixelFormat;
}

const tests = struct {
    test "swaps, and a second context on the same window" {
        const c: Context = try .create();
        defer c.destroy();
        try std.testing.expect(c.swap());
        const next: Context = try .createOn(c.window);
        defer next.destroy();
        try std.testing.expect(next.swap());
    }
};

test {
    _ = tests;
}
