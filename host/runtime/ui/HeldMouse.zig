//! `Wraith.HeldMouse`: hides the cursor over our windows and puts it back after each read.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const lib = @import("host_input");
const window = @import("lib_window");
const Things = @import("../Things.zig");
const Windows = @import("Windows.zig");
const W = @import("wraith").Wraith;

const HeldMouse = @This();

const sys = os.sys;
const M = sys.Win32.UI.WindowsAndMessaging;

/// How far to keep it from a monitor's edges, where it would stop.
const margin = 100;

thing: Things.Thing,
windows: *Windows,

/// Where it was, and where it's held, on the screen.
from: math.Point,
at: math.Point,

pub fn create(s: *Windows, things: *Things, monitors: []const W.Monitor) !*HeldMouse {
    const h = try s.a.create(HeldMouse);
    errdefer s.a.destroy(h);
    const from = where() orelse return error.Unknown;
    h.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .windows = s, .from = from, .at = inside(from, monitors) };
    if (s.held.cmpxchgStrong(null, h, .acq_rel, .monotonic) != null) return error.Held;
    errdefer s.held.store(null, .release);
    try things.add(&h.thing);
    put(h.at);
    refresh();
    return h;
}

fn end(t: *Things.Thing) void {
    const h = t.as(HeldMouse);
    h.windows.held.store(null, .release);
    put(h.from);
    refresh();
}

fn destroy(t: *Things.Thing) void {
    const h = t.as(HeldMouse);
    h.windows.a.destroy(h);
}

// `Wraith.HeldMouse`

pub fn moved(h: *HeldMouse) math.Point {
    if (h.windows.held.load(.acquire) != h) return .{};
    const now = where() orelse return .{};
    const by: math.Point = .{ .x = now.x - h.at.x, .y = now.y - h.at.y };
    if (by.x != 0 or by.y != 0) put(h.at);
    return by;
}

pub fn drop(h: *HeldMouse) void {
    h.thing.drop();
}

fn where() ?math.Point {
    lib.bypass.begin();
    defer lib.bypass.end();
    var p: sys.Win32.Foundation.POINT = .{};
    return if (sys.ok(M.GetCursorPos(&p))) .{ .x = p.x, .y = p.y } else null;
}

fn put(at: math.Point) void {
    lib.bypass.begin();
    defer lib.bypass.end();
    _ = M.SetCursorPos(at.x, at.y);
}

/// The window there sets its cursor now, rather than as the mouse next moves.
fn refresh() void {
    const h = Windows.underCursor() orelse return;
    _ = window.post(h, M.WM_SETCURSOR, @bitCast(@backingInt(h)), M.HTCLIENT);
}

fn inside(at: math.Point, monitors: []const W.Monitor) math.Point {
    for (monitors) |m| {
        const r = m.area;
        const right = r.x + @as(i32, @intCast(r.width));
        const bottom = r.y + @as(i32, @intCast(r.height));
        if (at.x < r.x or at.y < r.y or at.x >= right or at.y >= bottom) continue;
        if (r.width <= 2 * margin or r.height <= 2 * margin) return at;
        return .{ .x = std.math.clamp(at.x, r.x + margin, right - margin), .y = std.math.clamp(at.y, r.y + margin, bottom - margin) };
    }
    return at;
}

const tests = struct {
    const testing = std.testing;

    test "it's held away from its monitor's edges" {
        const monitors = [_]W.Monitor{.{ .area = .{ .x = -1000, .y = 0, .width = 1000, .height = 800 }, .work = .{}, .dpiScale = 1, .primary = false, .hdr = false, .handle = 0 }};
        try testing.expectEqual(math.Point{ .x = -100, .y = 100 }, inside(.{ .x = -1, .y = 5 }, &monitors));
        try testing.expectEqual(math.Point{ .x = -500, .y = 400 }, inside(.{ .x = -500, .y = 400 }, &monitors));
        try testing.expectEqual(math.Point{ .x = 5, .y = 5 }, inside(.{ .x = 5, .y = 5 }, &monitors));
    }
};

test {
    _ = tests;
}
