//! Records what the game does with its graphics API, from as early as Wraith attaches.

const std = @import("std");
const hook = @import("host_hook");
const os = @import("lib_os");
const W = @import("wraith").Wraith;

pub const presents = @import("presents/root.zig");

pub const Observer = @import("Observer.zig");
pub const D3D8 = @import("d3d9/Recorder.zig").Recorder(.d3d8);
pub const D3D9 = @import("d3d9/Recorder.zig").Recorder(.d3d9);
pub const D3D10 = @import("d3d11/Recorder.zig").Recorder(.d3d10);
pub const D3D11 = @import("d3d11/Recorder.zig").Recorder(.d3d11);
pub const D3D12 = @import("d3d12/D3D12.zig");
pub const OpenGL = @import("opengl/Recorder.zig");
pub const Frame = @import("Frame.zig");
pub const Point = @import("Point.zig");
pub const With = @import("Taking.zig").With;
pub const Shapes = @import("Shapes.zig");
pub const Vulkan = @import("vulkan/Vulkan.zig");
pub const Textures = @import("Textures.zig");
pub const Replaced = @import("Replaced.zig");

/// Our hooks run directly on the game's threads, not as tasks.
pub const hooking: hook.Hook.Options = .{ .by = .{ .name = "Wraith" }, .direct = true };

/// Takes effect at the next frame.
pub var counting: os.atomic.Value(bool) = .init(false);

/// A new number each time texture previews start being shown, 0 while none are.
pub var previewed: os.atomic.Value(u32) = .init(0);

/// What's highlighted or hidden in the game's drawing.
pub const Marked = struct { what: enum { pipeline, texture } = .pipeline, handle: u64, how: W.Mark };

var is_marked: os.atomic.Value(bool) = .init(false);

var marked_lock: os.sync.RwLock = .{};

var marked: ?Marked = null;

pub fn mark(what: ?Marked) void {
    marked_lock.lock();
    defer marked_lock.unlock();
    marked = what;
    is_marked.store(what != null, .monotonic);
}

pub fn getMarked() ?Marked {
    if (!is_marked.load(.monotonic)) return null;
    marked_lock.lockShared();
    defer marked_lock.unlockShared();
    return marked;
}

/// Calls by Wraith or a plugin on this thread, even if it's the game's thread.
pub var ours: os.thread.Count = .{};

pub fn isOurs() bool {
    return os.thread.isOurs() or ours.get() != 0;
}

/// The hooked call came from the graphics driver, like its overlay. Copying its textures can hang the GPU.
pub fn isDrivers(a: std.mem.Allocator) bool {
    const base = os.module.containingBase(hook.getCaller()) orelse return false;
    // On the stack unless it's long, as games make textures constantly
    var stack: [1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&stack, a);
    const in = first.allocator();
    const path = (os.module.pathOf(in, base) catch null) orelse return false;
    defer in.free(path);
    return os.module.isDrivers(path);
}

const tests = struct {
    const gpu = @import("lib_gpu");

    test {
        // First, as one test needs a DLL that isn't loaded yet
        _ = presents;
        _ = @import("States.zig");
        _ = @import("Shaders.zig");
        _ = Point;
        _ = Shapes;
        _ = @import("d3d12/Desc.zig");
        _ = Frame;
        _ = Observer;
        _ = Textures;
        _ = Replaced;
        _ = @import("d3d12/Swaps.zig");
        _ = @import("Program.zig");
        _ = @import("vulkan/Pipelines.zig");
        _ = @import("vulkan/Twin.zig");
        _ = @import("vulkan/Bindings.zig");
        _ = @import("vulkan/Uses.zig");
        _ = @import("Released.zig");
        _ = @import("d3d9/tests.zig");
        if (gpu.has_d3d8) _ = @import("d3d9/tests8.zig");
        _ = @import("d3d9/spots_tests.zig");
        _ = @import("d3d11/tests.zig");
        _ = @import("d3d11/tests10.zig");
        _ = @import("d3d12/tests.zig");
        _ = @import("opengl/Programs.zig");
        _ = @import("opengl/samplers.zig");
        _ = @import("opengl/Uses.zig");
        _ = @import("opengl/tests.zig");
        _ = @import("vulkan/tests.zig");
    }
};

test {
    _ = tests;
}
