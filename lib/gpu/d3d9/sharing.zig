//! Makes D3D9 targets that other devices can open.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const d3d9 = @import("root.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D9;
const check = d3d9.check;
const Failure = root.Failure;

/// A target other devices can open by `handle`. Only Ex devices may, so that check is patched out during the call.
pub fn create(device: *D.IDirect3DDevice9, width: u32, height: u32, format: D.D3DFORMAT, handle: *usize) Failure!*D.IDirect3DTexture9 {
    return shareAsIs(device, width, height, format, handle) catch |err| {
        const found = ExCheck.find(os.module.systemLoaded("d3d9.dll") orelse return err) orelse return err;
        found.set(false) catch return err;
        defer found.set(true) catch {};
        return shareAsIs(device, width, height, format, handle);
    };
}

fn shareAsIs(device: *D.IDirect3DDevice9, width: u32, height: u32, format: D.D3DFORMAT, handle: *usize) Failure!*D.IDirect3DTexture9 {
    var out: sys.Win32.Foundation.HANDLE = @fromBackingInt(0);
    // If one exists already, share that
    var made: ?*D.IDirect3DTexture9 = null;
    try check(device.CreateTexture(width, height, 1, d3d9.n(D.D3DUSAGE_RENDERTARGET), format, .D3DPOOL_DEFAULT, @ptrCast(&made), &out));
    const texture = made orelse return error.Failed;
    handle.* = @bitCast(@backingInt(out));
    if (handle.* != 0) return texture;
    com.release(texture);
    return error.Failed;
}

/// The branch in `CreateTexture` that refuses shared handles on non-Ex devices. Only calls with a handle reach it, so it's safe to patch while running.
const ExCheck = struct {
    at: usize,

    const is64 = @sizeOf(usize) == 8;

    // mov rax, [rcx + direct3d]; cmp [rax + isEx], ebx; je refuse; jmp on
    // cmp [esi + caps2], 0; jge refuse; mov eax, [esi + direct3d]; cmp [eax + isEx], 0; jne on; push 0x30
    const any = null;
    const sig: []const ?u8 = if (is64)
        &.{ 0x48, 0x8B, 0x81, any, any, any, any, 0x39, 0x98, any, any, any, any, 0x0F, 0x84, any, any, any, any, 0xE9 }
    else
        &.{ 0x83, 0xBE, any, any, any, any, 0x00, 0x7D, 0x0F, 0x8B, 0x86, any, any, any, any, 0x83, 0xB8, any, any, any, any, 0x00, 0x75, 0x0C, 0x6A, 0x30 };
    const offset = if (is64) 14 else 22;

    /// Never taken after a compare with 0 as `jo`, or always as `jmp`.
    const off: u8 = if (is64) 0x80 else 0xEB;

    /// Null if it isn't found exactly once.
    fn find(dll: usize) ?ExCheck {
        const text = (os.module.section(dll, ".text") catch return null) orelse return null;
        const code = @as([*]const u8, @ptrFromInt(text.start))[0..text.len];
        var found: ?usize = null;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, code, i, sig[0].?)) |at| : (i = at + 1) {
            if (at + sig.len > code.len) break;
            const same = for (sig, code[at..][0..sig.len]) |want, got| {
                if (want) |w| if (w != got) break false;
            } else true;
            if (!same) continue;
            if (found != null) return null;
            found = at;
        }
        return .{ .at = text.start + (found orelse return null) + offset };
    }

    fn set(c: ExCheck, on: bool) error{ProtectFailed}!void {
        return os.memory.writeCode(c.at, &.{if (on) sig[offset].? else off});
    }
};
