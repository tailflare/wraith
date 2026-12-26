//! Our own game on any of the graphics APIs, with back buffers the size of its window's client area.

const std = @import("std");
const builtin = @import("builtin");
const window = @import("lib_window");
const d3d8 = @import("d3d8.zig");
const d3d9 = @import("d3d9.zig");
const d3d10 = @import("d3d10.zig");
const d3d11 = @import("d3d11.zig");
const d3d12 = @import("d3d12.zig");
const opengl = @import("opengl.zig");
const vulkan = @import("vulkan.zig");

const Game = @This();
const x86 = builtin.cpu.arch == .x86;

pub const Api = enum { d3d8, d3d9, d3d10, d3d11, d3d12, opengl, vulkan };

/// What `gpu.read` and `render.Painter` take, named as they name them.
pub const Handles = union(Api) {
    /// Windows only has it for x86
    d3d8: if (x86) Of(d3d8.Device) else noreturn,

    d3d9: Of(d3d9.Device),
    d3d10: Of(d3d10.SwapChain),
    d3d11: Of(d3d11.SwapChain),
    d3d12: Of(d3d12.SwapChain),
    opengl: Of(opengl.Context),
    vulkan: Of(vulkan.Game),

    fn Of(comptime T: type) type {
        return @typeInfo(@TypeOf(T.handles)).@"fn".return_type.?;
    }
};

on: union(Api) {
    d3d8: if (x86) d3d8.Device else noreturn,
    d3d9: d3d9.Device,
    d3d10: d3d10.SwapChain,
    d3d11: d3d11.SwapChain,
    d3d12: d3d12.SwapChain,
    opengl: opengl.Context,
    vulkan: vulkan.Game,
},

/// In its own hidden window.
pub fn create(api: Api) !Game {
    var g: Game = .{ .on = switch (api) {
        .d3d8 => if (x86) .{ .d3d8 = try .create(null) } else return error.NoD3D8,
        .d3d9 => .{ .d3d9 = try .create(.{}) },
        .vulkan => .{ .vulkan = try .create(vulkan.Game.srgb) },
        inline else => |t| @unionInit(@FieldType(Game, "on"), @tagName(t), try .create()),
    } };
    errdefer g.destroy();
    try g.fit();
    return g;
}

/// Skips the test on a machine without Vulkan.
pub fn createOrSkip(api: Api) !Game {
    return create(api) catch |err| if (err == error.NoVulkan or err == error.NoVulkanDevice) error.SkipZigTest else err;
}

pub fn destroy(g: *Game) void {
    switch (g.on) {
        inline else => |*device| device.destroy(),
    }
}

pub fn handle(g: *const Game) window.Handle {
    return switch (g.on) {
        inline else => |device| device.window,
    };
}

pub fn handles(g: *Game) Handles {
    return switch (g.on) {
        inline else => |*device, api| @unionInit(Handles, @tagName(api), device.handles()),
    };
}

/// Resizes its back buffers to its window.
pub fn fit(g: *Game) !void {
    const to = window.clientSize(g.handle());
    const done = switch (g.on) {
        .opengl => true,
        .vulkan => |*device| return device.makeSwapchain(),
        inline .d3d8, .d3d9 => |device| device.reset(to.width, to.height),
        inline .d3d10, .d3d11, .d3d12 => |device| device.resize(to.width, to.height),
    };
    if (!done) return error.NotResized;
}

/// Its next frame begun, every pixel `color`.
pub fn paint(g: *Game, color: [4]f32) !void {
    switch (g.on) {
        .vulkan => |*device| {
            device.color = color;
            while (try device.begin() == .VK_ERROR_OUT_OF_DATE_KHR) {}
        },
        inline else => |device| try device.paint(color),
    }
}

/// The current frame, RGBA from the top left with no gaps.
pub fn read(g: *Game, a: std.mem.Allocator) ![]u8 {
    return switch (g.on) {
        inline else => |*device| device.read(a),
    };
}

/// Shows the frame `paint` began.
pub fn present(g: *Game) !void {
    switch (g.on) {
        // Its device is lost, like when the display changes, until it can be reset
        inline .d3d8, .d3d9 => |device| if (!device.present()) g.fit() catch {},
        .opengl => |device| if (!device.swap()) return error.NotShown,
        .vulkan => |*device| _ = try device.show(),
        inline else => |device| device.present(),
    }
}

/// The current frame as `T`, which is `render.Shown`. Good until the next.
pub fn shown(g: *Game, comptime T: type) T {
    const size = window.clientSize(g.handle());
    return .{ .size = .{ size.width, size.height }, .waits = if (g.on == .vulkan) g.on.vulkan.waited() else &.{} };
}
