//! Which draws of D3D8 and D3D9 games write a pixel.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const devices = @import("lib_devices");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const left = @import("../left.zig");
const Observer = root.Observer;

const testing = std.testing;
const com = os.com;
const sys = os.sys;
const n = gpu.d3d9.n;

fn check(hr: sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.Direct3DFailed;
}

test "which pixels each D3D9 draw writes" {
    try testAll(sys.Win32.Graphics.Direct3D9, "d3d9");
}

test "which pixels each D3D8 draw writes" {
    if (!gpu.has_d3d8) return error.SkipZigTest;
    try testAll(sys.Win32.Graphics.Direct3D8, "d3d8");
}

const Corner = extern struct { x: f32, y: f32, z: f32, w: f32 = 1, color: u32 = 0xFFFFFFFF };

/// Only the depth, then what's behind that, then two in front that are as near.
const draws = [_]struct { right: f32, bottom: f32, z: f32, mask: u32 }{
    .{ .right = 70, .bottom = 2, .z = 0.5, .mask = 0 },
    .{ .right = 40, .bottom = 6, .z = 0.75, .mask = 0xF },
    .{ .right = 70, .bottom = 6, .z = 0.25, .mask = 0xF },
    .{ .right = 70, .bottom = 6, .z = 0.25, .mask = 0xF },
};

fn testAll(comptime D: type, comptime api: []const u8) !void {
    const is_8 = comptime std.mem.eql(u8, api, "d3d8");
    const d: @field(devices, api).Device = try .create(if (is_8) null else .{});
    defer d.destroy();
    const c = d.device;
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
    const its = &@field(observer, api);
    its.step(c);
    const made = try gpu.Device.create(testing.allocator, @unionInit(devices.Game.Handles, api, d.handles()));
    defer made.release();
    const device = @field(made, api);
    const Surface = @field(D, if (is_8) "IDirect3DSurface8" else "IDirect3DSurface9");
    var back: *Surface = undefined;
    try check(if (is_8) c.GetRenderTarget(&back) else c.GetRenderTarget(0, &back));
    defer com.release(back);

    // The game has these set once, past four that aren't drawn
    var vertices: *@field(D, if (is_8) "IDirect3DVertexBuffer8" else "IDirect3DVertexBuffer9") = undefined;
    const vertices_size = 5 * 4 * @sizeOf(Corner);
    try check(@call(.auto, @TypeOf(c.*).CreateVertexBuffer, .{ c, vertices_size, 0, 0, .D3DPOOL_MANAGED, &vertices } ++ (if (is_8) .{} else .{null})));
    defer com.release(vertices);
    var indices: *@field(D, if (is_8) "IDirect3DIndexBuffer8" else "IDirect3DIndexBuffer9") = undefined;
    try check(@call(.auto, @TypeOf(c.*).CreateIndexBuffer, .{ c, 2 * 4 * 4 * 2, 0, .D3DFMT_INDEX16, .D3DPOOL_MANAGED, &indices } ++ (if (is_8) .{} else .{null})));
    defer com.release(indices);
    {
        var at: *anyopaque = undefined;
        try check(vertices.Lock(0, 0, @ptrCast(&at), 0));
        defer _ = vertices.Unlock();
        const to: *[5][4]Corner = @ptrCast(@alignCast(at));
        to[0] = @splat(.{ .x = 0, .y = 0, .z = 0 });
        for (to[1..], draws) |*corners, x| corners.* = .{
            .{ .x = -0.5, .y = -0.5, .z = x.z },
            .{ .x = x.right - 0.5, .y = -0.5, .z = x.z },
            .{ .x = -0.5, .y = x.bottom - 0.5, .z = x.z },
            .{ .x = x.right - 0.5, .y = x.bottom - 0.5, .z = x.z },
        };
        try check(indices.Lock(0, 0, @ptrCast(&at), 0));
        defer _ = indices.Unlock();
        // The second half skips the first 4 corners itself
        for (@as(*[32]u16, @ptrCast(@alignCast(at))), 0..) |*i, k| i.* = @intCast(if (k < 16) k else k - 16 + 4);
    }

    // 70 across takes two tiles
    for ([_]D.D3DMULTISAMPLE_TYPE{ .D3DMULTISAMPLE_NONE, .D3DMULTISAMPLE_4_SAMPLES }) |samples| {
        errdefer std.debug.print("{t}\n", .{samples});
        // The second frame's is 0, which a state block made in the first doesn't notice
        const skipped: u32 = if (samples == .D3DMULTISAMPLE_NONE) 4 else 0;
        const no = sys.of(false);
        var into: *Surface = undefined;
        try check(if (is_8) c.CreateRenderTarget(70, 6, .D3DFMT_X8R8G8B8, samples, no, &into) else c.CreateRenderTarget(70, 6, .D3DFMT_X8R8G8B8, samples, 0, no, &into, null));
        defer com.release(into);
        var depth: *Surface = undefined;
        try check(if (is_8) c.CreateDepthStencilSurface(70, 6, .D3DFMT_D24S8, samples, &depth) else c.CreateDepthStencilSurface(70, 6, .D3DFMT_D24S8, samples, 0, no, &depth, null));
        defer com.release(depth);
        try testing.expect(try its.uses.take(null, device, .{ .pictures = false, .spots = true }));
        while (its.uses.taking.isOn()) {
            if (is_8) try check(c.SetRenderTarget(into, depth)) else {
                try check(c.SetRenderTarget(0, into));
                try check(c.SetDepthStencilSurface(depth));
            }
            try check(c.Clear(0, null, n(D.D3DCLEAR_TARGET) | n(D.D3DCLEAR_ZBUFFER), 0, 1, 0));
            const format = D.D3DFVF_XYZRHW | D.D3DFVF_DIFFUSE;
            _ = if (is_8) c.SetVertexShader(format) else c.SetFVF(format);
            for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
                .{ .D3DRS_CULLMODE, 1 },
                .{ .D3DRS_LIGHTING, 0 },
                .{ .D3DRS_ZENABLE, 1 },
                .{ .D3DRS_ZWRITEENABLE, 1 },
                .{ .D3DRS_ZFUNC, n(D.D3DCMPFUNC.D3DCMP_LESS) },
            }) |x| _ = c.SetRenderState(x[0], x[1]);
            try check(c.BeginScene());
            if (is_8) {
                try check(c.SetStreamSource(0, vertices, @sizeOf(Corner)));
                try check(c.SetIndices(indices, skipped));
            } else {
                try check(c.SetStreamSource(0, vertices, skipped * @sizeOf(Corner), @sizeOf(Corner)));
                try check(c.SetIndices(indices));
            }
            for (draws, 0..) |x, i| {
                _ = c.SetRenderState(.D3DRS_COLORWRITEENABLE, x.mask);
                const lowest: u32 = @intCast(4 * i + 4 - skipped);
                const first: u32 = @intCast(4 * i + (if (skipped == 0) @as(usize, 16) else 0));
                try check(if (is_8) c.DrawIndexedPrimitive(.D3DPT_TRIANGLESTRIP, lowest, 4, first, 2) else c.DrawIndexedPrimitive(.D3DPT_TRIANGLESTRIP, 0, lowest, 4, first, 2));
                var now: u32 = undefined;
                try check(c.GetRenderState(.D3DRS_COLORWRITEENABLE, &now));
                try testing.expectEqual(x.mask, now);
                var bound: *Surface = undefined;
                try check(if (is_8) c.GetRenderTarget(&bound) else c.GetRenderTarget(0, &bound));
                com.release(bound);
                try testing.expectEqual(into, bound);
            }
            try check(c.EndScene());
            if (is_8) try check(c.SetRenderTarget(back, null)) else {
                try check(c.SetRenderTarget(0, back));
                try check(c.SetDepthStencilSurface(null));
            }
            its.step(c);
        }
        const f = its.uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        const lists = its.uses.taking.takeLists() orelse return error.NoLists;
        defer lists.release();
        try left.expectSpots(device, lists, f, .{ 70, 6 }, &left.spots, &left.wrote, 9 + 10 + 2);
    }
}
