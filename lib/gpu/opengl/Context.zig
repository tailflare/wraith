//! A context of ours on the game's window, so drawing never touches the game's state.

const os = @import("lib_os");
const root = @import("../root.zig");
const calls = @import("calls.zig");

const sys = os.sys;
const Wgl = sys.Win32.Graphics.OpenGL;
const HDC = sys.Win32.Graphics.Gdi.HDC;
const wgl = calls.wgl;
const Context = @This();

/// One window can have another each frame.
dc: HDC,

context: Wgl.HGLRC,

/// For the window `handles` has.
pub fn create(handles: anytype) root.Failure!Context {
    const make = wgl("wglCreateContext") orelse return error.Failed;
    const dc: HDC = @fromBackingInt(@bitCast(handles.dc));
    return .{ .dc = dc, .context = sys.opt(make(dc)) orelse return error.Failed };
}

/// As `create`, sharing the textures of the game's context, which is current.
pub fn createSharing(handles: anytype) root.Failure!Context {
    const share = wgl("wglShareLists") orelse return error.Failed;
    const c: Context = try .create(handles);
    errdefer c.destroy();
    const theirs: Wgl.HGLRC = @fromBackingInt(@bitCast(handles.context));
    if (sys.ok(share(theirs, c.context))) return c;
    // Some drivers only do while neither is in use
    const before: Before = .current();
    defer before.restore();
    _ = wgl("wglMakeCurrent").?(before.dc, sys.none(Wgl.HGLRC));
    if (!sys.ok(share(theirs, c.context))) return error.Failed;
    return c;
}

/// What's made in it goes too, but for what's shared.
pub fn destroy(c: *const Context) void {
    _ = wgl("wglDeleteContext").?(c.context);
}

/// Draws where `handles` says from now on.
pub fn aim(c: *Context, handles: anytype) void {
    c.dc = @fromBackingInt(@bitCast(handles.dc));
}

/// Makes it current, until what's returned is put back.
pub fn enter(c: *const Context) root.Failure!Before {
    const before: Before = .current();
    if (!sys.ok(wgl("wglMakeCurrent").?(c.dc, c.context))) return error.Failed;
    calls.clearErrors();
    return before;
}

/// The game's.
pub const Before = struct {
    dc: HDC,
    context: Wgl.HGLRC,

    fn current() Before {
        return .{ .dc = wgl("wglGetCurrentDC").?(), .context = wgl("wglGetCurrentContext").?() };
    }

    pub fn restore(b: Before) void {
        _ = wgl("wglMakeCurrent").?(b.dc, b.context);
    }
};
