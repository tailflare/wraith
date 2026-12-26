//! A picture of a UI without a window, to see how it looks or compare it.

const std = @import("std");
const math = @import("lib_math");
const drawing = @import("lib_gpu").d3d11.drawing;
const Shown = @import("Shown.zig");
const Surface = @import("Surface.zig");

pub const Options = struct {
    /// Before `scale`.
    width: u32,
    height: u32,
    scale: f32 = 1,
    surface: Surface.Options,
    draw: Shown.Draw,

    /// How many are drawn first, a sixtieth of a second apart.
    frames: u32 = 120,

    /// Where the mouse is for the last `hovered` frames, and what it presses.
    mouse: ?math.Vec2f = null,
    hovered: u32 = 40,
    press: ?Surface.Button = null,

    /// Held down and dragged to here instead.
    drag: ?math.Vec2f = null,
};

/// Into `path`, as a BMP.
pub fn shoot(a: std.mem.Allocator, io: std.Io, path: []const u8, o: Options) !void {
    const w: u32 = @intFromFloat(@as(f32, @floatFromInt(o.width)) * o.scale);
    const h: u32 = @intFromFloat(@as(f32, @floatFromInt(o.height)) * o.scale);
    const device: drawing.On = try .create();
    defer device.release();
    var drawer: drawing.Drawer = try .init(device);
    defer drawer.deinit();
    var picture: drawing.Picture = try .init(device, w, h);
    defer picture.deinit();
    var surface: Surface = try .init(a, o.surface);
    defer surface.deinit();
    defer surface.release(&drawer);
    surface.scale = o.scale;
    for (0..o.frames) |i| {
        if (o.mouse) |at| if (i + o.hovered >= o.frames) surface.mouse(at.scale(o.scale));
        if (o.drag) |to| if (i + o.hovered >= o.frames + 10) {
            const from = o.mouse orelse math.Vec2f{};
            const part = @min(@as(f32, @floatFromInt(i + o.hovered - o.frames - 10)) / 10, 1);
            surface.mouse(from.lerp(to, part).scale(o.scale));
            surface.button(.left, true);
        };
        if (o.press) |b| for ([_]usize{ 10, 12 }, [_]bool{ true, false }) |after, down| if (i + o.hovered == o.frames + after) surface.button(b, down);
        surface.begin(w, h, o.scale, 1.0 / 60.0);
        o.draw.func(o.draw.ctx, &surface);
        surface.end();
        drawer.clear(picture.target, .{ 0, 0, 0, 1 });
        try surface.draw(&drawer, picture.target);
    }
    const pixels = try picture.read(a);
    defer a.free(pixels);
    try writeBmp(io, path, w, h, pixels);
}

/// `pixels` BGRA, from the top left.
fn writeBmp(io: std.Io, path: []const u8, w: u32, h: u32, pixels: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var out = file.writer(io, &buf);
    const head = 14 + 40;
    try out.interface.writeAll("BM");
    for ([_]u32{ @intCast(head + pixels.len), 0, head, 40, w, -%h, 1 | (32 << 16), 0, 0, 0, 0, 0, 0 }) |n| try out.interface.writeInt(u32, n, .little);
    try out.interface.writeAll(pixels);
    try out.interface.flush();
}
