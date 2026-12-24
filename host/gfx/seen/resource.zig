//! What a D3D10, D3D11 or D3D12 texture is, asked of it.

const std = @import("std");
const os = @import("lib_os");
const gfx = @import("../root.zig");
const freed = @import("freed.zig");
const Resources = @import("Resources.zig");
const W = @import("wraith").Wraith;

const D3D12 = os.sys.Win32.Graphics.Direct3D12;
const FORMAT = os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;

const bind_target = 0x20 | 0x40;
const misc_cube = 0x4;

pub fn formatOf(format: FORMAT) @FieldType(W.SeenTexture, "format") {
    return gfx.nameOf(format, "DXGI_FORMAT_");
}

/// A resource of `D`, whose names start with `v`. Null for a buffer.
pub fn describe(comptime D: type, comptime v: []const u8, resource: *@field(D, "I" ++ v ++ "Resource")) ?W.SeenTexture {
    var kind = std.mem.zeroes(@field(D, v ++ "_RESOURCE_DIMENSION"));
    resource.GetType(&kind);
    const handle = @intFromPtr(resource);
    switch (@backingInt(kind)) {
        2 => {
            const d = descOf(D, v, "1D", resource);
            return .{ .handle = handle, .shape = .line, .size = .{ .width = d.Width, .height = 1 }, .layers = d.ArraySize, .levels = d.MipLevels, .format = formatOf(d.Format), .target = isTarget(d.BindFlags) };
        },
        3 => {
            const d = descOf(D, v, "2D", resource);
            const cube = @as(u32, @bitCast(d.MiscFlags)) & misc_cube != 0;
            return .{ .handle = handle, .shape = if (cube) .cube else .flat, .size = .{ .width = d.Width, .height = d.Height }, .layers = d.ArraySize, .levels = d.MipLevels, .format = formatOf(d.Format), .target = isTarget(d.BindFlags) };
        },
        4 => {
            const d = descOf(D, v, "3D", resource);
            return .{ .handle = handle, .shape = .volume, .size = .{ .width = d.Width, .height = d.Height }, .depth = d.Depth, .levels = d.MipLevels, .format = formatOf(d.Format), .target = isTarget(d.BindFlags) };
        },
        else => return null,
    }
}

fn descOf(comptime D: type, comptime v: []const u8, comptime n: []const u8, resource: anytype) @field(D, v ++ "_TEXTURE" ++ n ++ "_DESC") {
    const t: *@field(D, "I" ++ v ++ "Texture" ++ n) = @ptrCast(resource);
    var desc: @field(D, v ++ "_TEXTURE" ++ n ++ "_DESC") = .{};
    t.GetDesc(&desc);
    return desc;
}

fn isTarget(flags: anytype) bool {
    return @as(u32, @bitCast(flags)) & bind_target != 0;
}

/// D3D12's. Null for a buffer.
pub fn describe12(resource: *D3D12.ID3D12Resource) ?W.SeenTexture {
    const d = resource.GetDesc();
    const volume = d.Dimension == .D3D12_RESOURCE_DIMENSION_TEXTURE3D;
    return .{
        .handle = @intFromPtr(resource),
        .shape = switch (d.Dimension) {
            .D3D12_RESOURCE_DIMENSION_TEXTURE1D => .line,
            .D3D12_RESOURCE_DIMENSION_TEXTURE2D => .flat,
            .D3D12_RESOURCE_DIMENSION_TEXTURE3D => .volume,
            else => return null,
        },
        .size = .{ .width = @truncate(d.Width), .height = d.Height },
        .depth = if (volume) d.DepthOrArraySize else 1,
        .layers = if (volume) 1 else d.DepthOrArraySize,
        .levels = d.MipLevels,
        .format = formatOf(d.Format),
        .target = d.Flags.D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET or d.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL,
    };
}

/// Every texture among `count` views at `views`, which start with `v`, was bound.
pub fn usedViews(comptime D: type, comptime v: []const u8, seen: *Resources, count: u32, views: anytype) void {
    if (Resources.isOurs()) return;
    const all = views orelse return;
    const View = @field(D, "I" ++ v ++ "ShaderResourceView");
    for (@as([*]const ?*View, @ptrCast(all))[0..count]) |one| {
        const view = one orelse continue;
        var resource: *@field(D, "I" ++ v ++ "Resource") = undefined;
        view.GetResource(&resource);
        defer _ = resource.Release();
        const handle = @intFromPtr(resource);
        if (seen.usedTexture(handle)) continue;
        // One that was made before Wraith came
        seen.madeTexture(describe(D, v, resource) orelse continue);
        freed.watch(seen, resource);
        _ = seen.usedTexture(handle);
    }
}
