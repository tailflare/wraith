//! More of the picture, each in its own window with its own camera. The player can dock them.

const std = @import("std");
const wraith = @import("wraith");
const Mover = @import("Mover.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const Views = @This();

a: std.mem.Allocator,
api: W.Api,
mover: *Mover,
tool: W.Tool,

all: std.ArrayList(*One) = .empty,

const One = struct {
    of: *Views,

    /// The first free one when it opened, so its window is where that one was.
    nth: usize,

    live: W.LivePicture,
    control: W.CameraControl,
    panel: W.DockPanel = .none,

    fn build(one: *One, all: Ui.View) void {
        const ui = all.with(.{ .spacing = 0 }).column();
        ui.canvas(0, .init(one, draw));
        const row = ui.with(.{ .key = .from("seen") }).over(.topRight).row();
        one.live.cameras(row.with(.{ .key = .from("camera"), .width = 160, .tip = .from("The camera to look through and move") }), .none);
        one.live.drawings(row.with(.{ .key = .from("shown"), .icon = .from("eye"), .tip = .from("What to draw in the picture") }).menu("Shown"));
    }

    fn draw(one: *One, d: Ui.Draw, room: Vec2f) void {
        if (one.live.fit(d, room)) |shown| one.live.fly(shown.mouse);
    }

    /// By its x.
    fn closed(one: *One) void {
        const all = &one.of.all;
        _ = all.orderedRemove(std.mem.findScalar(*One, all.items, one).?);
        one.free();
    }

    fn free(one: *One) void {
        one.panel.drop();
        one.live.drop();
        one.of.mover.remove(one.control);
        one.of.a.destroy(one);
    }
};

/// Once nothing's drawn any more.
pub fn close(s: *Views) void {
    for (s.all.items) |one| one.free();
    s.all.deinit(s.a);
}

/// Opens one that shows `camera`, or the game's for null.
pub fn add(s: *Views, camera: ?W.EntityId) !void {
    try s.all.ensureUnusedCapacity(s.a, 1);
    const one = try s.a.create(One);
    errdefer s.a.destroy(one);
    const control = try s.mover.add(camera);
    errdefer s.mover.remove(control);
    const live = s.api.graphics().live("view");
    if (live.table == null) return error.Closing;
    errdefer live.drop();
    live.setControl(control);
    one.* = .{ .of = s, .nth = s.free(), .live = live, .control = control };
    var key: [32]u8 = undefined;
    var title: [32]u8 = undefined;
    one.panel = s.tool.add(.{
        .key = .from(try std.fmt.bufPrint(&key, "view {d}", .{one.nth})),
        .title = .from(try std.fmt.bufPrint(&title, "View {d}", .{one.nth})),
        .icon = .from("video"),
        .size = .{ .width = 800, .height = 482 },
    }, .init(one, One.build));
    if (one.panel.table == null) return error.Closing;
    one.panel.closing(.init(one, One.closed));
    s.all.appendAssumeCapacity(one);
    one.panel.focus();
}

/// Studio's own picture is the first.
fn free(s: *const Views) usize {
    var n: usize = 2;
    while (for (s.all.items) |one| {
        if (one.nth == n) break true;
    } else false) n += 1;
    return n;
}

/// Call when the cameras changed.
pub fn changed(s: *Views) void {
    for (s.all.items) |one| one.panel.changed();
}
