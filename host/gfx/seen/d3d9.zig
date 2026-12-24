//! What a game's D3D9 device makes and draws with.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const Resources = @import("Resources.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D9;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.IDirect3DDevice9;
const Recorder = @This();
const old = @import("old.zig").Textures(Recorder, D, "9");

/// 16 for the pixel shader, then a vertex shader's 4.
const slots = 20;

seen: *Resources,

/// The device last looked at.
known: ?*IDevice = null,

makes: Makes = .{},
uses: Uses = .{},

// What the device has bound, on its thread
textures: [slots]u64 = @splat(0),
vertex: u64 = 0,
pixel: u64 = 0,
flat: Flat = .{},

const Makes = Group(*Recorder, .{
    .CreateTexture = Of(IDevice, "CreateTexture", old.madeFlat),
    .CreateVolumeTexture = Of(IDevice, "CreateVolumeTexture", old.madeVolume),
    .CreateCubeTexture = Of(IDevice, "CreateCubeTexture", old.madeCube),
    .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex)),
    .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel)),
});

const Uses = Group(*Recorder, .{
    .SetTexture = Of(IDevice, "SetTexture", setTexture),
    .SetVertexShader = Of(IDevice, "SetVertexShader", setShader(.vertex)),
    .SetPixelShader = Of(IDevice, "SetPixelShader", setShader(.pixel)),
    .UpdateTexture = Of(IDevice, "UpdateTexture", updated),
    .UpdateSurface = Of(IDevice, "UpdateSurface", updatedSurface),
    .StretchRect = Of(IDevice, "StretchRect", updatedSurface),
    .UnlockTexture = Of(D.IDirect3DTexture9, "UnlockRect", old.unlocked),
    .UnlockVolume = Of(D.IDirect3DVolumeTexture9, "UnlockBox", old.unlocked),
    .UnlockCube = Of(D.IDirect3DCubeTexture9, "UnlockRect", old.unlocked),
    .UnlockSurface = Of(D.IDirect3DSurface9, "UnlockRect", old.unlockedSurface),
    .DrawPrimitive = Drawn("DrawPrimitive"),
    .DrawIndexedPrimitive = Drawn("DrawIndexedPrimitive"),
    .DrawPrimitiveUP = Drawn("DrawPrimitiveUP"),
    .DrawIndexedPrimitiveUP = Drawn("DrawIndexedPrimitiveUP"),
});

const on_device = .{ "SetTexture", "SetVertexShader", "SetPixelShader", "UpdateTexture", "UpdateSurface", "StretchRect", "DrawPrimitive", "DrawIndexedPrimitive", "DrawPrimitiveUP", "DrawIndexedPrimitiveUP" };

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard(@typeName(I) ++ name, *Recorder, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
}

fn Drawn(comptime name: []const u8) type {
    return hook.Around(@typeName(IDevice) ++ name, *Recorder, @typeInfo(@FieldType(IDevice.VTable, name)).pointer.child, draw);
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(r: *Recorder, device: *IDevice) void {
    inline for (.{ "CreateTexture", "CreateVolumeTexture", "CreateCubeTexture", "CreateVertexShader", "CreatePixelShader" }) |name| r.makes.find(r, name, @intFromPtr(@field(device.vtbl, name)));
    r.makes.enter(r);
}

/// Each frame of `device`'s.
pub fn step(r: *Recorder, device: *IDevice) void {
    if (r.known != device) {
        r.watch(device);
        r.flat.drop();
        r.look(device);
    }
    r.known = device;
    r.seen.tells_draws.store(true, .monotonic);
    if (Resources.getMarked() == null) r.flat.drop();
    if (!Resources.isFollowing()) {
        _ = r.uses.leave();
        return;
    }
    if (!r.uses.in) r.look(device);
    inline for (on_device) |name| r.uses.find(r, name, @intFromPtr(@field(device.vtbl, name)));
    r.uses.enter(r);
}

/// False if a call never left.
pub fn close(r: *Recorder) bool {
    const uses = r.uses.close();
    r.flat.drop();
    return r.makes.close() and uses and r.seen.unwatch();
}

/// What's bound already, which a pure device doesn't say.
fn look(r: *Recorder, device: *IDevice) void {
    r.textures = @splat(0);
    for (&r.textures, 0..) |*to, i| {
        var t: ?*D.IDirect3DBaseTexture9 = null;
        if (com.ok(device.GetTexture(stageAt(i), @ptrCast(&t)))) if (t) |x| {
            to.* = @intFromPtr(x);
            _ = x.Release();
        };
    }
    r.vertex = 0;
    r.pixel = 0;
    var vs: ?*D.IDirect3DVertexShader9 = null;
    if (com.ok(device.GetVertexShader(@ptrCast(&vs)))) if (vs) |x| {
        r.vertex = @intFromPtr(x);
        _ = x.Release();
    };
    var ps: ?*D.IDirect3DPixelShader9 = null;
    if (com.ok(device.GetPixelShader(@ptrCast(&ps)))) if (ps) |x| {
        r.pixel = @intFromPtr(x);
        _ = x.Release();
    };
}

/// The D3D9 stage of slot `i`, and back.
fn stageAt(i: usize) u32 {
    return @intCast(if (i < 16) i else i - 16 + D.D3DVERTEXTEXTURESAMPLER0);
}

fn slotOf(stage: u32) ?usize {
    if (stage < 16) return stage;
    const i = stage -% D.D3DVERTEXTEXTURESAMPLER0;
    return if (i < slots - 16) i + 16 else null;
}

fn setTexture(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (Resources.isOurs()) return;
    if (com.ok(hr)) if (slotOf(a[1])) |i| {
        r.textures[i] = if (a[2]) |t| @intFromPtr(t) else 0;
    };
    if (a[2]) |t| old.used(r, t);
}

fn updated(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) r.seen.wroteTexture(@intFromPtr(a[2]));
}

/// `UpdateSurface` and `StretchRect`, whose third is where it goes.
fn updatedSurface(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) old.wroteSurface(r, a[3]);
}

fn madeShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr) and !Resources.isOurs()) r.describeShader(stage, a[2].*);
        }
    }.heard;
}

fn describeShader(r: *Recorder, stage: W.ShaderStage, shader: anytype) void {
    const code = r.codeOf(shader) orelse return;
    defer r.seen.a.free(code);
    r.seen.madePipeline(@intFromPtr(shader), &.{.{ .stage = stage, .code = r.seen.hashed(code) }});
}

/// The device gives it back. Free it with the allocator of `seen`.
fn codeOf(r: *Recorder, shader: anytype) ?[]align(4) u8 {
    var size: u32 = 0;
    if (!com.ok(shader.GetFunction(null, &size)) or size == 0) return null;
    const code = r.seen.a.alignedAlloc(u8, .of(u32), size) catch return null;
    if (com.ok(shader.GetFunction(code.ptr, &size))) return code;
    r.seen.a.free(code);
    return null;
}

fn setShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (Resources.isOurs()) return;
            if (com.ok(hr)) @field(r, @tagName(stage)) = if (a[1]) |x| @intFromPtr(x) else 0;
            const shader = a[1] orelse return;
            if (r.seen.usedShader(@intFromPtr(shader), stage)) {
                if (r.seen.lacksCode(@intFromPtr(shader), stage)) if (r.codeOf(shader)) |code| {
                    _ = r.seen.hashed(code);
                    r.seen.a.free(code);
                };
                return;
            }
            r.describeShader(stage, shader);
            _ = r.seen.usedShader(@intFromPtr(shader), stage);
        }
    }.heard;
}

fn draw(r: *Recorder, original: anytype, a: anytype) HRESULT {
    if (Resources.isOurs()) return @call(.auto, original, a);
    r.seen.drew();
    r.seen.drewWith(&r.textures, &.{ .{ .stage = .vertex, .handle = r.vertex }, .{ .stage = .pixel, .handle = r.pixel } });
    const m = Resources.getMarked() orelse return @call(.auto, original, a);
    const is_there = switch (m.what) {
        .texture => |t| std.mem.findScalar(u64, &r.textures, t) != null,
        .shader => m.isShader(.vertex, r.vertex) or m.isShader(.pixel, r.pixel),
    };
    if (!is_there) return @call(.auto, original, a);
    if (m.how == .hide) return @fromBackingInt(0);
    _ = Resources.ours.enter();
    defer _ = Resources.ours.leave();
    const device: *IDevice = @ptrCast(a[0]);
    return if (m.what == .texture) r.drawFlatTexture(device, m.what.texture, original, a) else r.drawFlat(device, original, a);
}

/// With one flat texture in the place of `marked`. Only a 2D one has it.
fn drawFlatTexture(r: *Recorder, device: *IDevice, marked: u64, original: anytype, a: anytype) HRESULT {
    const theirs: *D.IDirect3DBaseTexture9 = @ptrFromInt(@as(usize, @intCast(marked)));
    // A state block can have changed it since
    var now: ?*D.IDirect3DBaseTexture9 = null;
    const i = std.mem.findScalar(u64, &r.textures, marked).?;
    if (com.ok(device.GetTexture(stageAt(i), @ptrCast(&now)))) {
        if (now) |x| _ = x.Release();
        if (now != theirs) return @call(.auto, original, a);
    }
    const flat = (if (theirs.GetType() == .D3DRTYPE_TEXTURE) r.flat.textureOn(device) else null) orelse return @call(.auto, original, a);
    // The device may have the last reference to it
    _ = theirs.AddRef();
    defer _ = theirs.Release();
    for (r.textures, 0..) |t, slot| if (t == marked) {
        _ = device.SetTexture(stageAt(slot), @ptrCast(flat));
    };
    defer for (r.textures, 0..) |t, slot| if (t == marked) {
        _ = device.SetTexture(stageAt(slot), theirs);
    };
    return @call(.auto, original, a);
}

/// With a flat pixel shader.
fn drawFlat(r: *Recorder, device: *IDevice, original: anytype, a: anytype) HRESULT {
    var vs: ?*D.IDirect3DVertexShader9 = null;
    _ = device.GetVertexShader(@ptrCast(&vs));
    defer if (vs) |x| {
        _ = x.Release();
    };
    const flat = r.flat.shaderOn(device, r.isNewer(vs)) orelse return @call(.auto, original, a);
    var ps: ?*D.IDirect3DPixelShader9 = null;
    if (!com.ok(device.GetPixelShader(@ptrCast(&ps)))) return @call(.auto, original, a);
    defer if (ps) |x| {
        _ = x.Release();
    };
    _ = device.SetPixelShader(flat);
    defer _ = device.SetPixelShader(ps);
    return @call(.auto, original, a);
}

/// Shader model 3's only go with each other.
fn isNewer(r: *Recorder, vs: ?*D.IDirect3DVertexShader9) bool {
    const code = r.codeOf(vs orelse return false) orelse return false;
    defer r.seen.a.free(code);
    return std.mem.readInt(u32, code[0..4], .little) & 0xFFFF >= 0x0300;
}

/// What marked things are drawn with, made once it's needed.
const Flat = struct {
    texture: ?*D.IDirect3DTexture9 = null,

    /// For shader model 2, then 3.
    shaders: [2]?*D.IDirect3DPixelShader9 = @splat(null),

    fn drop(f: *Flat) void {
        if (f.texture) |t| _ = t.Release();
        for (f.shaders) |s| if (s) |x| {
            _ = x.Release();
        };
        f.* = .{};
    }

    fn textureOn(f: *Flat, device: *IDevice) ?*D.IDirect3DTexture9 {
        if (f.texture) |t| return t;
        var t: *D.IDirect3DTexture9 = undefined;
        // An Ex device has no managed pool, and its default one survives a reset
        if (!com.ok(device.CreateTexture(1, 1, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &t, null)) and
            !com.ok(device.CreateTexture(1, 1, 1, @bitCast(D.D3DUSAGE_DYNAMIC), .D3DFMT_A8R8G8B8, .D3DPOOL_DEFAULT, &t, null))) return null;
        var locked: D.D3DLOCKED_RECT = .{};
        if (!com.ok(t.LockRect(0, &locked, null, 0))) {
            _ = t.Release();
            return null;
        }
        @as(*align(1) u32, @ptrCast(locked.pBits.?)).* = 0xFFFF00FF;
        _ = t.UnlockRect(0);
        f.texture = t;
        return t;
    }

    fn shaderOn(f: *Flat, device: *IDevice, newer: bool) ?*D.IDirect3DPixelShader9 {
        const to = &f.shaders[@intFromBool(newer)];
        if (to.*) |s| return s;
        const one: u32 = @bitCast(@as(f32, 1));
        // def c0, 1, 0, 1, 1 and mov oC0, c0
        var tokens = [_]u32{ if (newer) 0xFFFF0300 else 0xFFFF0200, 0x05000051, 0xA00F0000, one, 0, one, one, 0x02000001, 0x800F0800, 0xA0E40000, 0x0000FFFF };
        var s: *D.IDirect3DPixelShader9 = undefined;
        if (!com.ok(device.CreatePixelShader(&tokens[0], &s))) return null;
        to.* = s;
        return s;
    }
};
