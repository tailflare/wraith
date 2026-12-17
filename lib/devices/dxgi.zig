//! What our D3D10 and D3D11 swap chains have in common.

const os = @import("lib_os");
const window = @import("lib_window");

const sys = os.sys;
const Dxgi = sys.Win32.Graphics.Dxgi;

/// A little windowed one for `w`.
pub fn descFor(w: window.Handle) Dxgi.DXGI_SWAP_CHAIN_DESC {
    return .{
        .BufferDesc = .{ .Width = 64, .Height = 64, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM },
        .SampleDesc = .{ .Count = 1 },
        .BufferUsage = .{ .DXGI_USAGE_RENDER_TARGET_OUTPUT = true },
        .BufferCount = 1,
        .OutputWindow = w,
        .Windowed = sys.of(true),
    };
}
