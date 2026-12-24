//! Hooks the game's presents in every graphics API, one path each, with `Paths` over them.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const hook = @import("host_hook");
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

pub const dxgi = @import("dxgi.zig");
pub const d3d8 = @import("d3d8.zig");
pub const d3d9 = @import("d3d9.zig");
pub const opengl = @import("opengl.zig");
pub const vulkan = @import("vulkan.zig");
pub const borderless = @import("borderless.zig");
pub const Tracker = @import("tracker.zig").Tracker;
pub const Paths = @import("Paths.zig");
pub const dlls = @import("dlls.zig");
pub const Resources = @import("seen/Resources.zig");

pub const Api = W.GraphicsApi;
pub const Device = W.Device;
pub const ColorSpace = W.ColorSpace;

/// A frame about to be shown. The path holds references to its objects.
pub const Frame = W.Frame;

/// How our hooks go in. They run straight on the game's threads, not as tasks, as drivers do too.
pub const hooking: hook.Hook.Options = .{ .by = .{ .name = "Wraith" }, .direct = true };

/// What an API calls `value`, without the `prefix` they all have. Empty for one it has no name for.
pub fn nameOf(value: anytype, comptime prefix: []const u8) skry.String {
    @setEvalBranchQuota(100_000);
    inline for (comptime std.enums.values(@TypeOf(value))) |one| if (value == one) {
        const name = @tagName(one);
        return .from(if (comptime std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name);
    };
    return .empty;
}

/// How many refreshes a D3D8 or D3D9 present waits for, by its `D3DPRESENT_INTERVAL_*`.
pub fn intervalOf(flags: u32) u32 {
    return switch (flags) {
        0x8000_0000 => 0,
        2 => 2,
        4 => 3,
        8 => 4,
        else => 1,
    };
}

pub fn windowOf(f: *const Frame) window.Handle {
    return @fromBackingInt(@bitCast(f.window));
}

/// Our windows presenting through game APIs, which paths never attach to. Any thread.
pub const our_windows = struct {
    var lock: os.sync.RwLock = .{};
    var all: std.ArrayList(window.Handle) = .empty;

    pub fn add(a: std.mem.Allocator, w: window.Handle) error{OutOfMemory}!void {
        lock.lock();
        defer lock.unlock();
        try all.append(a, w);
    }

    /// With `add`'s allocator.
    pub fn remove(a: std.mem.Allocator, w: window.Handle) void {
        lock.lock();
        defer lock.unlock();
        _ = all.swapRemove(std.mem.indexOfScalar(window.Handle, all.items, w) orelse return);
        if (all.items.len == 0) all.clearAndFree(a);
    }

    pub fn contains(w: window.Handle) bool {
        lock.lockShared();
        defer lock.unlockShared();
        return std.mem.indexOfScalar(window.Handle, all.items, w) != null;
    }
};

/// The color space according to a plugin, for when the swap chain doesn't say. What the game sets still wins. Any thread.
pub const color_space_hint = struct {
    const nothing = -1;
    var value: os.atomic.Value(i32) = .init(nothing);

    /// Null forgets it.
    pub fn set(space: ?ColorSpace) void {
        value.store(if (space) |s| @backingInt(s) else nothing, .release);
    }

    pub fn get() ?ColorSpace {
        const v = value.load(.acquire);
        return if (v == nothing) null else @fromBackingInt(v);
    }
};

/// How to handle the game's exclusive fullscreen. Any thread.
pub const fullscreen = struct {
    const Bits = bitpack struct(u32) { borderless: bool, _: u31 = 0 };
    var bits: os.atomic.Value(u32) = .init(@bitCast(bitsOf(.{})));

    fn bitsOf(how: W.Fullscreen) Bits {
        return .{ .borderless = how.borderless };
    }

    pub fn set(how: W.Fullscreen) void {
        bits.store(@bitCast(bitsOf(how)), .release);
    }

    pub fn get() W.Fullscreen {
        const b: Bits = @bitCast(bits.load(.acquire));
        return .{ .borderless = b.borderless };
    }
};

/// Hears from a path, on the render thread. Release what you hold on `resize` and `detach`, which a destroyed path doesn't call.
pub const Listener = struct {
    ctx: *anyopaque,
    attach: *const fn (ctx: *anyopaque, frame: *const Frame) void,
    frame: *const fn (ctx: *anyopaque, frame: *const Frame) void,

    /// Once a frame `frame` had has gone out.
    shown: *const fn (ctx: *anyopaque, frame: *const Frame) void,

    resize: *const fn (ctx: *anyopaque, frame: *const Frame) void,
    detach: *const fn (ctx: *anyopaque, frame: *const Frame) void,

    /// Any present, whatever's reported.
    presented: ?*const fn (ctx: *anyopaque) void = null,

    /// Where the path records what the game makes. Outlives the path.
    resources: ?*Resources = null,

    /// Calls `T`'s `onAttach`, `onFrame`, `onShown`, `onResize` and `onDetach`, and `onPresented` if it has one.
    pub fn of(comptime T: type, ctx: *T) Listener {
        const Thunk = struct {
            fn of(comptime function: fn (*T, *const Frame) void) *const fn (*anyopaque, *const Frame) void {
                return &struct {
                    fn call(c: *anyopaque, f: *const Frame) void {
                        function(@ptrCast(@alignCast(c)), f);
                    }
                }.call;
            }

            fn presented(c: *anyopaque) void {
                T.onPresented(@ptrCast(@alignCast(c)));
            }
        };
        return .{
            .ctx = ctx,
            .attach = Thunk.of(T.onAttach),
            .frame = Thunk.of(T.onFrame),
            .shown = Thunk.of(T.onShown),
            .resize = Thunk.of(T.onResize),
            .detach = Thunk.of(T.onDetach),
            .presented = if (@hasDecl(T, "onPresented")) Thunk.presented else null,
        };
    }
};

/// For tests: counts reports.
pub const Recorder = struct {
    attaches: u32 = 0,
    frames: u32 = 0,
    shown: u32 = 0,
    resizes: u32 = 0,
    detaches: u32 = 0,

    /// Each was shown after its own frame.
    in_order: bool = true,

    last: ?Frame = null,

    pub fn onAttach(r: *Recorder, f: *const Frame) void {
        r.attaches += 1;
        r.last = f.*;
    }

    pub fn onFrame(r: *Recorder, f: *const Frame) void {
        r.frames += 1;
        r.last = f.*;
    }

    pub fn onShown(r: *Recorder, _: *const Frame) void {
        r.shown += 1;
        if (r.shown != r.frames) r.in_order = false;
    }

    pub fn onResize(r: *Recorder, _: *const Frame) void {
        r.resizes += 1;
    }

    pub fn onDetach(r: *Recorder, _: *const Frame) void {
        r.detaches += 1;
    }
};

test {
    // Before what loads Vulkan, for its test of a DLL loading later
    _ = Paths;
    _ = dxgi;
    _ = d3d8;
    _ = d3d9;
    _ = opengl;
    _ = vulkan;
    _ = borderless;
    _ = @import("handed.zig");
    _ = dlls;
    _ = Resources;
    _ = @import("seen/tests.zig");
}
