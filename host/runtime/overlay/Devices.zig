//! Draws the overlay on the game's frames and in our own windows, with a device for each. On the render thread.

const std = @import("std");
const gpu = @import("lib_gpu");
const kit = @import("lib_ui");

const D3d = gpu.d3d11;

const Devices = @This();

const log = std.log.scoped(.overlay);

a: std.mem.Allocator,

/// While the game has a device.
game: ?gpu.Guest = null,

ours: ?Ours = null,

pub const Ours = struct {
    device: D3d.Device,
    drawer: D3d.Drawer,

    /// Maps its textures to the game's.
    names: kit.Surface.Names = .empty,

    fn add(o: *Ours, a: std.mem.Allocator, name: gpu.Texture, levels: []const gpu.Pixels) !void {
        try o.names.ensureUnusedCapacity(a, 1);
        o.names.putAssumeCapacity(name, try o.drawer.create(levels));
    }
};

/// Ours, with the textures that `s` has already.
pub fn open(d: *Devices, s: *kit.Surface) !*Ours {
    if (d.ours == null) {
        const device: D3d.Device = try .create();
        errdefer device.release();
        // `Viewports` presents with it on a thread apart
        try device.share();
        d.ours = .{ .device = device, .drawer = try .init(device) };
        errdefer d.closeOurs();
        try s.textures(d, share);
    }
    return &d.ours.?;
}

fn share(d: *Devices, name: gpu.Texture, levels: []const gpu.Pixels) !void {
    try d.ours.?.add(d.a, name, levels);
}

/// Call once everything made with its device is gone.
pub fn closeOurs(d: *Devices) void {
    const o = if (d.ours) |*o| o else return;
    var it = o.names.valueIterator();
    while (it.next()) |t| o.drawer.destroy(t.*);
    o.names.deinit(d.a);
    o.drawer.deinit();
    o.device.release();
    d.ours = null;
}

// A `lib_gpu` device, on the game's frames

pub fn create(d: *Devices, levels: []const gpu.Pixels) !gpu.Texture {
    const made = try d.game.?.create(levels);
    if (d.ours) |*o| o.add(d.a, made, levels) catch |err| log.warn("a window skipped a frame: {t}", .{err});
    return made;
}

pub fn update(d: *Devices, texture: gpu.Texture, at: gpu.Region, pixels: [*]const u8, pitch: u32) !void {
    try d.game.?.update(texture, at, pixels, pitch);
    const o = if (d.ours) |*o| o else return;
    const drawn = o.names.get(texture) orelse return;
    o.drawer.update(drawn, at, pixels, pitch) catch |err| log.warn("a window has an old frame: {t}", .{err});
}

pub fn destroy(d: *Devices, texture: gpu.Texture) void {
    d.game.?.destroy(texture);
    if (d.ours) |*o| if (o.names.fetchRemove(texture)) |drawn| o.drawer.destroy(drawn.value);
}

pub fn draw(d: *Devices, on: anytype, f: gpu.Frame) !void {
    try d.game.?.draw(on, f);
}
