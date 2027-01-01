//! Turns a game's D3D10.0 device into a 10.1 one, as only that can copy a multisampled depth.

const std = @import("std");
const os = @import("lib_os");

const D = os.sys.Win32.Graphics.Direct3D10;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

/// `D3D10_1_SDK_VERSION` in `d3d10_1.h`.
const version = 0x20;

/// Runs `name`, which makes a D3D10 device, with the game's arguments.
pub fn make(comptime name: []const u8, original: anytype, a: anytype) HRESULT {
    if (comptime std.mem.endsWith(u8, name, "1")) {
        var with = a;
        if (with[4] == .D3D10_FEATURE_LEVEL_10_0) with[4] = .D3D10_FEATURE_LEVEL_10_1;
        return @call(.auto, original, with);
    }
    const newer = os.module.lazy("d3d10_1.dll", name ++ "1", @field(D, name ++ "1_fn")) orelse return @call(.auto, original, a);
    const swap_chain = if (a.len > 6) .{ a[5], a[6] } else .{};
    const device: ?**D.ID3D10Device1 = @ptrCast(a[a.len - 1]);
    return @call(.auto, newer, .{ a[0], a[1], a[2], a[3], .D3D10_FEATURE_LEVEL_10_1, version } ++ swap_chain ++ .{device});
}
