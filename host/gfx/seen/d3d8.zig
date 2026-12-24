//! What a game's D3D8 device makes and draws with. Its shaders are numbers, not objects.

const std = @import("std");
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const Resources = @import("Resources.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D8;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.IDirect3DDevice8;
const Recorder = @This();
const old = @import("old.zig").Textures(Recorder, D, "8");

seen: *Resources,

/// The device last looked at.
known: ?*IDevice = null,

makes: Makes = .{},
uses: Uses = .{},

const Makes = Group(*Recorder, .{
    .CreateTexture = Of(IDevice, "CreateTexture", old.madeFlat),
    .CreateVolumeTexture = Of(IDevice, "CreateVolumeTexture", old.madeVolume),
    .CreateCubeTexture = Of(IDevice, "CreateCubeTexture", old.madeCube),
    .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeVertexShader),
    .CreatePixelShader = Of(IDevice, "CreatePixelShader", madePixelShader),
    .DeleteVertexShader = Of(IDevice, "DeleteVertexShader", goneShader(.vertex)),
    .DeletePixelShader = Of(IDevice, "DeletePixelShader", goneShader(.pixel)),
});

const Uses = Group(*Recorder, .{
    .SetTexture = Of(IDevice, "SetTexture", setTexture),
    .SetVertexShader = Of(IDevice, "SetVertexShader", setShader(.vertex)),
    .SetPixelShader = Of(IDevice, "SetPixelShader", setShader(.pixel)),
    .UpdateTexture = Of(IDevice, "UpdateTexture", updated),
    .CopyRects = Of(IDevice, "CopyRects", copied),
    .UnlockTexture = Of(D.IDirect3DTexture8, "UnlockRect", old.unlocked),
    .UnlockVolume = Of(D.IDirect3DVolumeTexture8, "UnlockBox", old.unlocked),
    .UnlockCube = Of(D.IDirect3DCubeTexture8, "UnlockRect", old.unlocked),
    .UnlockSurface = Of(D.IDirect3DSurface8, "UnlockRect", old.unlockedSurface),
    .DrawPrimitive = Of(IDevice, "DrawPrimitive", drew),
    .DrawIndexedPrimitive = Of(IDevice, "DrawIndexedPrimitive", drew),
    .DrawPrimitiveUP = Of(IDevice, "DrawPrimitiveUP", drew),
    .DrawIndexedPrimitiveUP = Of(IDevice, "DrawIndexedPrimitiveUP", drew),
});

const making = .{ "CreateTexture", "CreateVolumeTexture", "CreateCubeTexture", "CreateVertexShader", "CreatePixelShader", "DeleteVertexShader", "DeletePixelShader" };
const using = .{ "SetTexture", "SetVertexShader", "SetPixelShader", "UpdateTexture", "CopyRects", "DrawPrimitive", "DrawIndexedPrimitive", "DrawPrimitiveUP", "DrawIndexedPrimitiveUP" };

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

fn setTexture(r: *Recorder, a: anytype, _: HRESULT) void {
    const t = a[2] orelse return;
    if (!Resources.isOurs()) old.used(r, t);
}

fn updated(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) if (a[2]) |t| r.seen.wroteTexture(@intFromPtr(t));
}

fn copied(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) if (a[4]) |surface| old.wroteSurface(r, surface);
}

fn madeVertexShader(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr) and !Resources.isOurs()) if (a[3]) |handle| r.describeShader(a[0], .vertex, handle.*);
}

fn madePixelShader(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr) and !Resources.isOurs()) if (a[2]) |handle| r.describeShader(a[0], .pixel, handle.*);
}

fn describeShader(r: *Recorder, device: anytype, comptime stage: W.ShaderStage, handle: u32) void {
    r.withCode(device, stage, handle, Resources.madeShader);
}

fn saveCode(seen: *Resources, _: u64, _: ?W.ShaderStage, code: []const u8) void {
    _ = seen.hashed(code);
}

/// The device gives its code back. A vertex shader with none is only a layout.
fn withCode(r: *Recorder, device: anytype, comptime stage: W.ShaderStage, handle: u32, comptime use: anytype) void {
    const get = if (stage == .vertex) device.vtbl.GetVertexShaderFunction else device.vtbl.GetPixelShaderFunction;
    var size: u32 = 0;
    if (!com.ok(get(device, handle, null, &size)) or size == 0) return;
    const code = r.seen.a.alignedAlloc(u8, .of(u32), size) catch return;
    defer r.seen.a.free(code);
    if (com.ok(get(device, handle, code.ptr, &size))) use(r.seen, handle, stage, code[0..size]);
}

fn goneShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr)) r.seen.goneShader(a[1], stage);
        }
    }.heard;
}

fn setShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: HRESULT) void {
            // An even vertex shader is a vertex format, with none
            if (a[1] == 0 or (stage == .vertex and a[1] & 1 == 0)) return;
            if (Resources.isOurs()) return;
            if (r.seen.usedShader(a[1], stage)) {
                if (r.seen.lacksCode(a[1], stage)) r.withCode(a[0], stage, a[1], saveCode);
                return;
            }
            r.describeShader(a[0], stage, a[1]);
            _ = r.seen.usedShader(a[1], stage);
        }
    }.heard;
}

fn drew(r: *Recorder, _: anytype, _: HRESULT) void {
    r.seen.drew();
}
