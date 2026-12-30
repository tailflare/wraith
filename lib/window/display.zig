//! A window's display: whether it's in HDR, and its SDR white level.

const std = @import("std");
const os = @import("lib_os");
const window = @import("root.zig");

const sys = os.sys;
const D = sys.Win32.Devices.Display;
const Gdi = sys.Win32.Graphics.Gdi;

pub const Display = struct {
    hdr: bool = false,

    /// In nits.
    sdr_white: f32 = default_sdr_white,
};

/// When Windows can't say.
pub const default_sdr_white: f32 = 200;

/// The one `w` is mostly on.
pub fn of(w: window.Handle) Display {
    return on(Gdi.MonitorFromWindow(w, .MONITOR_DEFAULTTONEAREST));
}

pub fn on(monitor: Gdi.HMONITOR) Display {
    var out: Display = .{};
    const target = targetOf(monitor) orelse return out;
    var color: D.DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO = .{};
    if (target.ask(&color, .DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO)) {
        const enabled = 2;
        out.hdr = color.Anonymous.value & enabled != 0;
    }
    var white: D.DISPLAYCONFIG_SDR_WHITE_LEVEL = .{};
    // In thousandths of 80 nits
    if (target.ask(&white, .DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL) and white.SDRWhiteLevel != 0) {
        out.sdr_white = @as(f32, @floatFromInt(white.SDRWhiteLevel)) / 1000 * 80;
    }
    return out;
}

/// The display to ask about.
const Target = struct {
    adapter: sys.Win32.Foundation.LUID,
    id: u32,

    /// Fills in `packet`.
    fn ask(t: Target, packet: anytype, kind: D.DISPLAYCONFIG_DEVICE_INFO_TYPE) bool {
        packet.header = .{ .type = kind, .size = @sizeOf(@TypeOf(packet.*)), .adapterId = t.adapter, .id = t.id };
        return D.DisplayConfigGetDeviceInfo(&packet.header) == 0;
    }
};

fn targetOf(monitor: Gdi.HMONITOR) ?Target {
    var info: Gdi.MONITORINFOEXW = .{ .monitorInfo = .{ .cbSize = @sizeOf(Gdi.MONITORINFOEXW) } };
    if (!sys.ok(Gdi.GetMonitorInfoW(monitor, &info.monitorInfo))) return null;
    const device = std.mem.sliceTo(&info.szDevice, 0);

    var paths: [32]D.DISPLAYCONFIG_PATH_INFO = undefined;
    var modes: [64]D.DISPLAYCONFIG_MODE_INFO = undefined;
    var path_count: u32 = paths.len;
    var mode_count: u32 = modes.len;
    if (@backingInt(D.QueryDisplayConfig(.{ .QDC_ONLY_ACTIVE_PATHS = true }, &path_count, &paths[0], &mode_count, &modes[0], null)) != 0) return null;
    for (paths[0..path_count]) |p| {
        const source: Target = .{ .adapter = p.sourceInfo.adapterId, .id = p.sourceInfo.id };
        var name: D.DISPLAYCONFIG_SOURCE_DEVICE_NAME = .{};
        if (!source.ask(&name, .DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME)) continue;
        if (std.mem.eql(u16, std.mem.sliceTo(&name.viewGdiDeviceName, 0), device)) return .{ .adapter = p.targetInfo.adapterId, .id = p.targetInfo.id };
    }
    return null;
}

const tests = struct {
    test "a window's display" {
        const w = try window.createHidden();
        defer window.destroy(w);
        try std.testing.expect(of(w).sdr_white >= 80);
    }
};

test {
    _ = tests;
}
