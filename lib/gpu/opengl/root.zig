//! `Device` for OpenGL. It reads and times in the game's context, and copies in one of ours. On the thread the game presents on.

const std = @import("std");
const os = @import("lib_os");
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");
const pending = @import("../pending.zig");
const Sharing = @import("Sharing.zig");

const Error = root.Error;
const Failure = root.Failure;
const gl = calls.gl;
const integer = calls.integer;

pub const calls = @import("calls.zig");
pub const format = @import("format.zig");
pub const Painter = @import("Painter.zig");

/// The driver's, null without.
const Calls = struct {
    glBeginQuery: ?calls.FnOf("glBeginQuery") = null,
    glBindBuffer: ?calls.FnOf("glBindBuffer") = null,
    glBufferData: ?calls.FnOf("glBufferData") = null,
    glClientWaitSync: ?calls.FnOf("glClientWaitSync") = null,
    glDeleteBuffers: ?calls.FnOf("glDeleteBuffers") = null,
    glDeleteQueries: ?calls.FnOf("glDeleteQueries") = null,
    glDeleteSync: ?calls.FnOf("glDeleteSync") = null,
    glEndQuery: ?calls.FnOf("glEndQuery") = null,
    glFenceSync: ?calls.FnOf("glFenceSync") = null,
    glGenBuffers: ?calls.FnOf("glGenBuffers") = null,
    glGenQueries: ?calls.FnOf("glGenQueries") = null,
    glGetBufferSubData: ?calls.FnOf("glGetBufferSubData") = null,
    glGetCompressedTexImage: ?calls.FnOf("glGetCompressedTexImage") = null,
    glGetQueryObjectiv: ?calls.FnOf("glGetQueryObjectiv") = null,
    glGetQueryObjectui64v: ?calls.FnOf("glGetQueryObjectui64v") = null,
    glGetQueryiv: ?calls.FnOf("glGetQueryiv") = null,
    glQueryCounter: ?calls.FnOf("glQueryCounter") = null,
};

/// Whether the current context's driver can do what `Sharing` needs. Windows' own OpenGL can't.
pub const canShare = Sharing.isAvailable;

pub const Spots = @import("Spots.zig");

pub const Device = struct {
    a: std.mem.Allocator,
    shares: Sharing.Shares = .{},

    /// Made for the first that's shared.
    sharing: ?Sharing = null,

    /// Tests share through memory without it.
    is_direct: bool = true,

    /// The game's.
    context: usize,

    calls: Calls,

    /// Major times 10 and minor, like 45.
    version: u32,

    /// Those that aren't dropped.
    timings: std.ArrayList(*Times) = .empty,

    /// With the game's context current.
    pub fn create(a: std.mem.Allocator, context: usize) Failure!*Device {
        if (context == 0 or calls.current() != context) return error.Failed;
        const d = try a.create(Device);
        d.* = .{ .a = a, .context = context, .calls = calls.load(Calls), .version = calls.version() };
        return d;
    }

    /// Fine once the game's context is gone, as what's in it went too.
    pub fn release(d: *Device) void {
        pending.closeAll(d.a, &d.timings);
        if (d.sharing) |*s| s.deinit(&d.shares);
        d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, context: usize) bool {
        return d.context == context;
    }

    /// Frees queries, which are gone already with the game's context.
    pub fn isCurrent(d: *const Device) bool {
        return calls.current() == d.context;
    }

    fn sharer(d: *Device) Failure!*Sharing {
        if (!d.isCurrent()) return error.Failed;
        if (d.sharing == null) d.sharing = try .init(d.a, d.context, d.is_direct);
        return &d.sharing.?;
    }

    pub fn send(d: *Device) Failure!u64 {
        return (try d.sharer()).send();
    }

    /// Copies `part` of a texture, whose first row is taken for its top one.
    pub fn share(d: *Device, texture: root.Texture, part: Shared.Part, why: *root.Unsupported) Error!*Shared {
        const name = std.math.cast(u32, texture.handle) orelse return error.Failed;
        return (try d.sharer()).copyTexture(&d.shares, name, part, false, why);
    }

    /// As `share`, of what the game draws on, whose rows go up.
    pub fn shareTarget(d: *Device, from: Target, why: *root.Unsupported) Error!*Shared {
        return (try d.sharer()).copyTarget(&d.shares, from, why);
    }

    /// See `Sharing`.
    pub fn markDiffering(d: *Device, into: u32, channel: usize, depths: [2]u32, size: [2]u32, samples: u32) Failure!void {
        return (try d.sharer()).markDiffering(into, channel, depths, size, samples);
    }

    pub fn shareFrame(d: *Device, size: [2]u32, why: *root.Unsupported) Error!*Shared {
        return d.shareTarget(.{ .back = .{ .size = size, .is_depth = false } }, why);
    }

    /// Lets what the GPU's done with be got, and frees what was dropped.
    pub fn step(d: *Device) Failure!void {
        if (!d.isCurrent()) return;
        pending.step(&d.timings);
        if (d.shares.all.items.len == 0) return;
        const s = try d.sharer();
        const before = try s.enter();
        defer before.restore();
        try d.shares.step(s);
    }

    /// Asking whether one's done does.
    pub fn sendOff(_: *Device) void {}
};

/// What a game draws on.
pub const Target = union(enum) {
    /// The window's.
    back: struct { size: [2]u32, is_depth: bool },

    /// A renderbuffer.
    buffer: struct { name: u32, size: [2]u32, format: u32 },

    texture: struct { name: u32, level: u32, layer: u32 = 0 },
};

/// Of level `l` of what's bound to `target`, 0 if it has none.
pub fn levelOf(target: u32, l: u32, name: u32) u32 {
    var out: i32 = 0;
    gl("glGetTexLevelParameteriv")(target, @intCast(l), name, &out);
    return @bitCast(out);
}

/// How many what's bound to `target` has, each half the last.
pub fn countLevels(target: u32, width: u32, height: u32) u32 {
    var count: u32 = 1;
    while (count < 32 and @max(width, height) >> @intCast(count) != 0 and levelOf(target, count, Gl.GL_TEXTURE_WIDTH) == @max(width >> @intCast(count), 1)) count += 1;
    return count;
}

/// From OpenGL 3.3.
const timed = @import("../timing.zig").Timing(Device, struct {
    pub const Query = u32;
    pub const On = void;

    pub fn isSupported(d: *const Device) bool {
        const c = &d.calls;
        return d.version >= 33 and c.glQueryCounter != null and c.glGenQueries != null and c.glDeleteQueries != null and c.glGetQueryObjectiv != null and c.glGetQueryObjectui64v != null;
    }

    pub fn make(d: *Device) Failure!u32 {
        if (!d.isCurrent()) return error.Failed;
        var name: u32 = 0;
        d.calls.glGenQueries.?(1, &name);
        return if (name == 0) error.Failed else name;
    }

    pub fn mark(q: u32, d: *Device, _: void) void {
        d.calls.glQueryCounter.?(q, Gl.GL_TIMESTAMP);
    }

    pub fn told(q: u32, d: *Device) Failure!?u64 {
        if (!d.isCurrent()) return null;
        var is_there: i32 = 0;
        d.calls.glGetQueryObjectiv.?(q, Gl.GL_QUERY_RESULT_AVAILABLE, &is_there);
        if (is_there == 0) return null;
        var nanos: u64 = 0;
        d.calls.glGetQueryObjectui64v.?(q, Gl.GL_QUERY_RESULT, &nanos);
        return nanos;
    }

    pub fn drop(d: *Device, queries: []const u32) void {
        if (queries.len != 0 and d.isCurrent()) d.calls.glDeleteQueries.?(@intCast(queries.len), @constCast(&queries[0]));
    }

    /// They're in nanoseconds.
    pub const Speed = struct {
        pub fn begin(_: *Device) Failure!Speed {
            return .{};
        }

        pub fn end(_: *const Speed, _: *Device) void {}

        pub fn get(_: *const Speed, _: *Device) Failure!?u64 {
            return std.time.ns_per_s;
        }

        pub fn drop(_: *const Speed) void {}
    };
});

pub const Clock = timed.Clock;
pub const Times = timed.Times;

test {
    _ = calls;
    _ = format;
    _ = Painter;
    _ = @import("tests.zig");
}
