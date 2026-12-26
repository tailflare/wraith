//! Draws on D3D11 frames by the game's own context, whose state is put back after.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const d3d11 = @import("root.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;
const Failure = root.Failure;
const State = @import("State.zig");
const Painter = @This();

drawer: d3d11.drawing.Drawer,
state: State,

back: ?Back = null,

/// Of the swap chain at `chain`.
const Back = struct { chain: usize, target: *d3d11.drawing.Target };

/// `on` has the game's handles.
pub fn init(_: std.mem.Allocator, on: anytype) Failure!Painter {
    const pair: d3d11.drawing.On = .{ .device = @ptrFromInt(on.device), .context = @ptrFromInt(on.context) };
    const state: State = try .init(pair.device, pair.context);
    errdefer state.deinit();
    return .{ .drawer = try .init(pair), .state = state };
}

/// After its textures are destroyed.
pub fn deinit(p: *Painter) void {
    p.letGo();
    p.drawer.deinit();
    p.state.deinit();
}

/// Of the game's buffer, before it's resized.
pub fn letGo(p: *Painter) void {
    if (p.back) |b| com.release(b.target);
    p.back = null;
}

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    const theirs = p.state.enter();
    defer p.state.leave(theirs);
    return p.drawer.create(levels);
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(p: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const theirs = p.state.enter();
    defer p.state.leave(theirs);
    return p.drawer.update(texture, at, pixels, pitch);
}

pub fn destroy(p: *Painter, texture: drawing.Texture) void {
    p.drawer.destroy(texture);
}

/// Over the frame about to be shown.
pub fn draw(p: *Painter, on: anytype, f: drawing.Frame) Failure!void {
    const target = try p.targetOf(on.swapChain);
    const theirs = p.state.enter();
    defer p.state.leave(theirs);
    return p.drawer.draw(target, f);
}

fn targetOf(p: *Painter, chain: usize) Failure!*d3d11.drawing.Target {
    if (p.back) |b| if (b.chain == chain) return b.target;
    p.letGo();
    const texture = try d3d11.backOf(@ptrFromInt(chain));
    defer com.release(texture);
    p.back = .{ .chain = chain, .target = try p.drawer.on.view(texture) };
    return p.back.?.target;
}
