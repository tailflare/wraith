//! Draws the overlay on the game's frames and in our own windows, with a device for each. Render thread only.

const std = @import("std");
const gpu = @import("lib_gpu");
const drawing = gpu.drawing;
const kit = @import("lib_ui");
const Unseen = @import("../graphics/Ours.zig");

const D3d = gpu.d3d11.drawing;

const Devices = @This();

const log = std.log.scoped(.overlay);

a: std.mem.Allocator,

game: ?OnGame = null,

ours: ?Ours = null,

/// Draws on the game's frames, hidden from what records them.
pub const OnGame = struct {
    painter: gpu.Painter,

    pub fn init(a: std.mem.Allocator, on: anytype) gpu.Failure!OnGame {
        const ours: Unseen = .enter();
        defer ours.leave();
        return .{ .painter = try .init(a, on) };
    }

    pub fn deinit(g: *OnGame) void {
        const ours: Unseen = .enter();
        defer ours.leave();
        g.painter.deinit();
    }

    pub fn letGo(g: *OnGame) void {
        const ours: Unseen = .enter();
        defer ours.leave();
        g.painter.letGo();
    }

    fn create(g: *OnGame, levels: []const drawing.Pixels) gpu.Failure!drawing.Texture {
        const ours: Unseen = .enter();
        defer ours.leave();
        return g.painter.create(levels);
    }

    fn update(g: *OnGame, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) gpu.Failure!void {
        const ours: Unseen = .enter();
        defer ours.leave();
        try g.painter.update(texture, at, pixels, pitch);
    }

    fn destroy(g: *OnGame, texture: drawing.Texture) void {
        const ours: Unseen = .enter();
        defer ours.leave();
        g.painter.destroy(texture);
    }

    fn draw(g: *OnGame, on: anytype, waits: []const u64, f: drawing.Frame) gpu.Failure!void {
        const ours: Unseen = .enter();
        defer ours.leave();
        try g.painter.draw(on, waits, f);
    }
};

pub const Ours = struct {
    device: D3d.On,
    drawer: D3d.Drawer,

    /// Maps its textures to the game's.
    names: kit.Surface.Names = .empty,

    fn add(o: *Ours, a: std.mem.Allocator, name: drawing.Texture, levels: []const drawing.Pixels) !void {
        try o.names.ensureUnusedCapacity(a, 1);
        o.names.putAssumeCapacity(name, try o.drawer.create(levels));
    }
};

/// Our device, with the textures `s` already has.
pub fn open(d: *Devices, s: *kit.Surface) !*Ours {
    if (d.ours == null) {
        const device: D3d.On = try .create();
        errdefer device.release();
        // `Viewports` presents with it on another thread
        try device.share();
        d.ours = .{ .device = device, .drawer = try .init(device) };
        errdefer d.closeOurs();
        try s.textures(d, share);
    }
    return &d.ours.?;
}

fn share(d: *Devices, name: drawing.Texture, levels: []const drawing.Pixels) !void {
    try d.ours.?.add(d.a, name, levels);
}

/// Call once everything made with the device is gone.
pub fn closeOurs(d: *Devices) void {
    const o = if (d.ours) |*o| o else return;
    var it = o.names.valueIterator();
    while (it.next()) |t| o.drawer.destroy(t.*);
    o.names.deinit(d.a);
    o.drawer.deinit();
    o.device.release();
    d.ours = null;
}

// A device of ours, on the game's frames

pub fn create(d: *Devices, levels: []const drawing.Pixels) !drawing.Texture {
    const made = try d.game.?.create(levels);
    if (d.ours) |*o| o.add(d.a, made, levels) catch |err| log.warn("a window skipped a frame: {t}", .{err});
    return made;
}

pub fn update(d: *Devices, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) !void {
    try d.game.?.update(texture, at, pixels, pitch);
    const o = if (d.ours) |*o| o else return;
    const drawn = o.names.get(texture) orelse return;
    o.drawer.update(drawn, at, pixels, pitch) catch |err| log.warn("a window has an old frame: {t}", .{err});
}

pub fn destroy(d: *Devices, texture: drawing.Texture) void {
    d.game.?.destroy(texture);
    if (d.ours) |*o| if (o.names.fetchRemove(texture)) |drawn| o.drawer.destroy(drawn.value);
}

/// `to.on` is the game's device, and its present waits on `to.waits`.
pub fn draw(d: *Devices, to: anytype, f: drawing.Frame) !void {
    try d.game.?.draw(to.on, to.waits, f);
}
