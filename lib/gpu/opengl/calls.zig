//! OpenGL's functions. Its 1.1 ones are `opengl32.dll`'s own, and the rest the driver's.

const std = @import("std");
const os = @import("lib_os");
const Gl = @import("opengl").OpenGL;

const Wgl = os.sys.Win32.Graphics.OpenGL;

pub fn FnOf(comptime name: []const u8) type {
    const Pointer = if (isExported(name)) @field(Gl, name ++ "_fn") else @FieldType(Gl.Context, name);
    return switch (@typeInfo(Pointer)) {
        .optional => |o| o.child,
        else => Pointer,
    };
}

/// Whether it's `opengl32.dll`'s.
pub fn isExported(comptime name: []const u8) bool {
    return @hasDecl(Gl, name ++ "_fn");
}

/// One of `opengl32.dll`'s, which are always there.
pub fn gl(comptime name: []const u8) FnOf(name) {
    return @field(Gl, name ++ "_find")().?;
}

/// Null if the game never loaded OpenGL.
pub fn wgl(comptime name: []const u8) ?@field(Wgl, name ++ "_fn") {
    return os.module.lazy("opengl32.dll", name, @field(Wgl, name ++ "_fn"));
}

/// The current context's driver's.
pub fn procOf(comptime name: [:0]const u8) ?FnOf(name) {
    return procAs(FnOf(name), name);
}

pub fn procAs(comptime T: type, name: [:0]const u8) ?T {
    const at = @intFromPtr((wgl("wglGetProcAddress") orelse return null)(@constCast(name.ptr)) orelse return null);
    return if (isMissing(at)) null else @ptrFromInt(at);
}

/// What drivers answer for one they don't have.
pub fn isMissing(at: usize) bool {
    return at <= 3 or at == std.math.maxInt(usize);
}

/// `T`'s fields, each an optional named as its function is.
pub fn load(comptime T: type) T {
    var all: T = .{};
    inline for (@typeInfo(T).@"struct".field_names) |name| @field(all, name) = procOf(name[0.. :0]);
    return all;
}

/// `T`'s fields, each named as its function is. Null if any are missing.
pub fn loadAll(comptime T: type) ?T {
    var all: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| @field(all, name) = procAs(F, name[0.. :0]) orelse return null;
    return all;
}

/// This thread's context, 0 for none.
pub fn current() usize {
    return @bitCast(@backingInt((wgl("wglGetCurrentContext") orelse return 0)()));
}

pub fn integer(name: u32) u32 {
    // Some give as many as four
    var out: [4]i32 = @splat(0);
    gl("glGetIntegerv")(name, &out[0]);
    return @bitCast(out[0]);
}

pub fn isOn(name: u32) bool {
    return gl("glIsEnabled")(name) != 0;
}

pub fn turn(name: u32, on: bool) void {
    if (on) gl("glEnable")(name) else gl("glDisable")(name);
}

/// So only what fails after counts. A lost context never runs out of them.
pub fn clearErrors() void {
    for (0..16) |_| if (gl("glGetError")() == 0) return;
}

pub fn check() error{Failed}!void {
    if (gl("glGetError")() != 0) return error.Failed;
}

/// The current context's, major times 10 and minor, like 45.
pub fn version() u32 {
    return versionOf(gl("glGetString")(Gl.GL_VERSION));
}

/// Like `4.6.0 NVIDIA 560.94`.
fn versionOf(text: ?[*:0]const u8) u32 {
    const v = std.mem.span(text orelse return 11);
    const major = if (v.len > 0) std.fmt.charToDigit(v[0], 10) catch return 11 else return 11;
    const minor = if (v.len > 2) std.fmt.charToDigit(v[2], 10) catch 0 else 0;
    return @as(u32, major) * 10 + minor;
}

const tests = struct {
    test versionOf {
        try std.testing.expectEqual(46, versionOf("4.6.0 NVIDIA 560.94"));
        try std.testing.expectEqual(11, versionOf("1.1.0"));
        try std.testing.expectEqual(11, versionOf(null));
    }
};

test {
    _ = tests;
}
