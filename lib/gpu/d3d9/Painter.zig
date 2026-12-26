//! Draws on D3D9 frames with its fixed functions, by the game's own device. No HDR.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const d3d9 = @import("root.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D9;
const check = d3d9.check;
const n = d3d9.n;
const Failure = root.Failure;
const State = d3d9.State;
const Painter = @This();

device: *D.IDirect3DDevice9,

/// Its default pool survives a reset, and it has no managed one.
is_ex: bool,

state: State = .{},
buffers: d3d9.buffers.Buffers(D, "9", State.Vertex, State.Vertex.format) = .{},

/// `on` has the game's handles.
pub fn init(_: std.mem.Allocator, on: anytype) Failure!Painter {
    const device: *D.IDirect3DDevice9 = @ptrFromInt(on.device);
    const ex = com.query(D.IDirect3DDevice9Ex, device);
    if (ex) |d| com.release(d);
    return .{ .device = device, .is_ex = ex != null };
}

/// After its textures are destroyed.
pub fn deinit(p: *Painter) void {
    p.letGo();
}

/// Of all in its default pool, which a reset fails with any of.
pub fn letGo(p: *Painter) void {
    p.state.letGo();
    p.buffers.letGo();
}

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    var texture: *D.IDirect3DTexture9 = undefined;
    try check(p.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), if (p.is_ex) n(D.D3DUSAGE_DYNAMIC) else 0, .D3DFMT_A8R8G8B8, if (p.is_ex) .D3DPOOL_DEFAULT else .D3DPOOL_MANAGED, &texture, null));
    errdefer com.release(texture);
    for (levels, 0..) |l, i| try d3d9.buffers.fill(D, texture, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
    return @intFromPtr(texture);
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(_: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    return d3d9.buffers.fill(D, textureOf(texture), 0, at, pixels, pitch);
}

pub fn destroy(_: *Painter, texture: drawing.Texture) void {
    com.release(textureOf(texture));
}

fn textureOf(texture: drawing.Texture) *D.IDirect3DTexture9 {
    return @ptrFromInt(@as(usize, @intCast(texture)));
}

/// Over the frame about to be shown.
pub fn draw(p: *Painter, on: anytype, f: drawing.Frame) Failure!void {
    const d = p.device;
    // Lost until the game resets it
    if (!com.ok(d.TestCooperativeLevel())) return;
    const target = try d3d9.backOf(@ptrFromInt(on.swapChain));
    defer com.release(target);
    try p.buffers.upload(d, &f);
    const theirs = try p.state.enter(d, target, f.width, f.height);
    defer p.state.leave(d, &theirs);
    _ = d.SetStreamSource(0, p.buffers.vertices, 0, @sizeOf(State.Vertex));
    _ = d.SetIndices(p.buffers.indices);
    _ = d.SetRenderState(.D3DRS_SCISSORTESTENABLE, 1);

    const began = com.ok(d.BeginScene());
    defer if (began) {
        _ = d.EndScene();
    };
    var draws = f.draws();
    while (draws.next()) |one| {
        var rect: os.sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
        _ = d.SetScissorRect(&rect);
        _ = d.SetTexture(0, @ptrCast(textureOf(one.texture)));
        p.filter(one.sharp);
        _ = d.DrawIndexedPrimitive(.D3DPT_TRIANGLELIST, @intCast(one.vertex), 0, one.vertices, one.first, one.count / 3);
    }
}

/// Shows its biggest level's pixels as squares, or blends between pixels and levels.
fn filter(p: *Painter, sharp: bool) void {
    const at: D.D3DTEXTUREFILTERTYPE = if (sharp) .D3DTEXF_POINT else .D3DTEXF_LINEAR;
    for ([_]struct { D.D3DSAMPLERSTATETYPE, D.D3DTEXTUREFILTERTYPE }{ .{ .D3DSAMP_MINFILTER, at }, .{ .D3DSAMP_MAGFILTER, at }, .{ .D3DSAMP_MIPFILTER, if (sharp) .D3DTEXF_NONE else at } }) |s| _ = p.device.SetSamplerState(0, s[0], n(s[1]));
}
