//! What a game's D3D10 device makes and draws with.

const std = @import("std");
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const freed = @import("freed.zig");
const Resources = @import("Resources.zig");
const resource = @import("resource.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D10;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.ID3D10Device;
const Recorder = @This();

seen: *Resources,

/// The device last looked at.
known: ?*IDevice = null,

makes: Makes = .{},
uses: Uses = .{},

const Makes = Group(*Recorder, .{
    .CreateTexture1D = Of(IDevice, "CreateTexture1D", made),
    .CreateTexture2D = Of(IDevice, "CreateTexture2D", made),
    .CreateTexture3D = Of(IDevice, "CreateTexture3D", made),
    .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex)),
    .CreateGeometryShader = Of(IDevice, "CreateGeometryShader", madeShader(.geometry)),
    .CreateGeometryShaderWithStreamOutput = Of(IDevice, "CreateGeometryShaderWithStreamOutput", madeShader(.geometry)),
    .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel)),
});

const Uses = Group(*Recorder, .{
    .VSSetShader = Of(IDevice, "VSSetShader", setShader(.vertex)),
    .GSSetShader = Of(IDevice, "GSSetShader", setShader(.geometry)),
    .PSSetShader = Of(IDevice, "PSSetShader", setShader(.pixel)),
    .VSSetShaderResources = Of(IDevice, "VSSetShaderResources", setViews),
    .GSSetShaderResources = Of(IDevice, "GSSetShaderResources", setViews),
    .PSSetShaderResources = Of(IDevice, "PSSetShaderResources", setViews),
    .UpdateSubresource = Of(IDevice, "UpdateSubresource", wrote),
    .CopyResource = Of(IDevice, "CopyResource", wrote),
    .CopySubresourceRegion = Of(IDevice, "CopySubresourceRegion", wrote),
    .Draw = Of(IDevice, "Draw", drew),
    .DrawIndexed = Of(IDevice, "DrawIndexed", drew),
    .DrawInstanced = Of(IDevice, "DrawInstanced", drew),
    .DrawIndexedInstanced = Of(IDevice, "DrawIndexedInstanced", drew),
    .DrawAuto = Of(IDevice, "DrawAuto", drew),
    .Map1D = Of(D.ID3D10Texture1D, "Map", mapped),
    .Map2D = Of(D.ID3D10Texture2D, "Map", mapped),
    .Map3D = Of(D.ID3D10Texture3D, "Map", mapped),
});

const making = .{ "CreateTexture1D", "CreateTexture2D", "CreateTexture3D", "CreateVertexShader", "CreateGeometryShader", "CreateGeometryShaderWithStreamOutput", "CreatePixelShader" };
const using = .{ "VSSetShader", "GSSetShader", "PSSetShader", "VSSetShaderResources", "GSSetShaderResources", "PSSetShaderResources", "UpdateSubresource", "CopyResource", "CopySubresourceRegion", "Draw", "DrawIndexed", "DrawInstanced", "DrawIndexedInstanced", "DrawAuto" };

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return Heard(@typeName(I) ++ name, *Recorder, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(r: *Recorder, device: *IDevice) void {
    inline for (making) |name| r.makes.find(r, name, @intFromPtr(@field(device.vtbl, name)));
    r.makes.enter(r);
}

/// Each frame of `device`'s.
pub fn step(r: *Recorder, device: *IDevice) void {
    if (r.known != device) r.watch(device);
    r.known = device;
    if (!Resources.counting.load(.monotonic)) {
        _ = r.uses.leave();
        return;
    }
    inline for (using) |name| r.uses.find(r, name, @intFromPtr(@field(device.vtbl, name)));
    r.uses.enter(r);
}

/// False if a call never left.
pub fn close(r: *Recorder) bool {
    const uses = r.uses.close();
    return r.makes.close() and uses and r.seen.unwatch();
}

fn made(r: *Recorder, a: anytype, hr: HRESULT) void {
    // Only checks its arguments when there's nowhere to put it
    if (!com.ok(hr) or Resources.isOurs() or @intFromPtr(a[3]) == 0) return;
    const t = a[3].*;
    const name = switch (@TypeOf(t)) {
        *D.ID3D10Texture1D => "Map1D",
        *D.ID3D10Texture2D => "Map2D",
        *D.ID3D10Texture3D => "Map3D",
        else => comptime unreachable,
    };
    r.uses.find(r, name, @intFromPtr(t.vtbl.Map));
    var what = resource.describe(D, "D3D10", @ptrCast(t)) orelse return;
    what.writes = @intFromBool(a[2] != null);
    r.seen.madeTexture(what);
    freed.watch(r.seen, t);
}

fn madeShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or Resources.isOurs()) return;
            const out = a[a.len - 1] orelse return;
            const code = @as([*]const u8, @ptrCast(a[1]))[0..a[2]];
            r.seen.madePipeline(@intFromPtr(out.*), &.{.{ .stage = stage, .code = r.seen.hashed(code) }});
        }
    }.heard;
}

fn setShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            if (Resources.isOurs()) return;
            r.seen.usedOldPipeline(@intFromPtr(a[1] orelse return), stage);
        }
    }.heard;
}

fn setViews(r: *Recorder, a: anytype, _: void) void {
    resource.usedViews(D, "D3D10", r.seen, a[2], a[3]);
}

fn wrote(r: *Recorder, a: anytype, _: void) void {
    r.seen.wroteTexture(@intFromPtr(a[1]));
}

fn mapped(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr) and a[2] != .D3D10_MAP_READ) r.seen.wroteTexture(@intFromPtr(a[0]));
}

fn drew(r: *Recorder, _: anytype, _: void) void {
    r.seen.drew();
}
