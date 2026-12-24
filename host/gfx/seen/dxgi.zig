//! What games on DXGI make and draw with: D3D10, D3D11 and D3D12, whose devices are known as they're made.

const std = @import("std");
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const Resources = @import("Resources.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const G = os.sys.Win32.Graphics;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const Recorders = @This();

d3d10: @import("d3d10.zig"),
d3d11: @import("d3d11.zig"),
d3d12: @import("d3d12.zig"),
devices: Devices = .{},

const Devices = Group(*Recorders, .{
    .D3D10CreateDevice = Export("D3D10CreateDevice", G.Direct3D10.D3D10CreateDevice_fn, .d3d10, 5),
    .D3D10CreateDeviceAndSwapChain = Export("D3D10CreateDeviceAndSwapChain", G.Direct3D10.D3D10CreateDeviceAndSwapChain_fn, .d3d10, 7),
    .D3D10CreateDevice1 = Export("D3D10CreateDevice1", G.Direct3D10.D3D10CreateDevice1_fn, .d3d10, 6),
    .D3D10CreateDeviceAndSwapChain1 = Export("D3D10CreateDeviceAndSwapChain1", G.Direct3D10.D3D10CreateDeviceAndSwapChain1_fn, .d3d10, 8),
    .D3D11CreateDevice = Export("D3D11CreateDevice", G.Direct3D11.D3D11CreateDevice_fn, .d3d11, 7),
    .D3D11CreateDeviceAndSwapChain = Export("D3D11CreateDeviceAndSwapChain", G.Direct3D11.D3D11CreateDeviceAndSwapChain_fn, .d3d11, 9),
    .D3D12CreateDevice = Export("D3D12CreateDevice", G.Direct3D12.D3D12CreateDevice_fn, .d3d12, 3),
});

/// The DLLs that make devices, and what they export for it.
const exports = .{
    .{ "d3d10.dll", .{ "D3D10CreateDevice", "D3D10CreateDeviceAndSwapChain" } },
    .{ "d3d10_1.dll", .{ "D3D10CreateDevice1", "D3D10CreateDeviceAndSwapChain1" } },
    .{ "d3d11.dll", .{ "D3D11CreateDevice", "D3D11CreateDeviceAndSwapChain" } },
    .{ "d3d12.dll", .{"D3D12CreateDevice"} },
};

/// What to call `findExports` for once it's loaded.
pub const dlls = [_][]const u8{ exports[0][0], exports[1][0], exports[2][0], exports[3][0] };

/// Its device is its `out`th argument.
fn Export(comptime name: []const u8, comptime F: type, comptime api: W.GraphicsApi, comptime out: usize) type {
    return Heard(name, *Recorders, @typeInfo(F).pointer.child, struct {
        fn heard(r: *Recorders, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or Resources.isOurs()) return;
            const made = a[out] orelse return;
            if (@intFromPtr(made.*) == 0) return;
            _ = Resources.ours.enter();
            defer _ = Resources.ours.leave();
            switch (api) {
                .d3d10 => r.d3d10.watch(@ptrCast(made.*)),
                .d3d11 => r.d3d11.watch(made.*),
                .d3d12 => r.d3d12.watch(@ptrCast(@alignCast(made.*))),
                else => comptime unreachable,
            }
        }
    }.heard);
}

pub fn init(seen: *Resources) Recorders {
    return .{ .d3d10 = .{ .seen = seen }, .d3d11 = .{ .seen = seen }, .d3d12 = .{ .seen = seen } };
}

/// Where devices are made, in the DLLs that have loaded.
pub fn findExports(r: *Recorders) void {
    inline for (exports) |one| if (os.module.findBase(one[0])) |dll| {
        inline for (one[1]) |name| if (os.module.findExport(dll, name)) |at| r.devices.find(r, name, at);
    };
    r.devices.enter(r);
}

/// Each frame of `device`'s.
pub fn step(r: *Recorders, device: W.Device) void {
    switch (device.get() orelse return) {
        .d3d10 => |d| r.d3d10.step(@ptrFromInt(d.device)),
        .d3d11 => |d| r.d3d11.step(@ptrFromInt(d.device), @ptrFromInt(d.context)),
        .d3d12 => |d| r.d3d12.step(@ptrFromInt(d.device)),
        else => {},
    }
}

/// False if a call never left.
pub fn close(r: *Recorders) bool {
    var clear = r.devices.close();
    inline for (.{ &r.d3d10, &r.d3d11, &r.d3d12 }) |one| {
        if (!one.close()) clear = false;
    }
    return clear;
}
