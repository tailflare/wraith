//! Lets D3D11's code handle D3D10, which Windows runs on D3D11.

const os = @import("lib_os");
const root = @import("../root.zig");

pub const Spots = @import("Spots.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;

/// The game's handles, as D3D11's.
pub const Handles = struct { device: usize, context: usize, swapChain: usize };

/// `on` has D3D10's. Holds no references, so it's valid as long as the device.
pub fn under(on: anytype) root.Failure!Handles {
    const device = com.query(D.ID3D11Device, @ptrFromInt(on.device)) orelse return error.Failed;
    defer com.release(device);
    var context: *D.ID3D11DeviceContext = undefined;
    device.GetImmediateContext(&context);
    defer com.release(context);
    return .{ .device = @intFromPtr(device), .context = @intFromPtr(context), .swapChain = on.swapChain };
}
