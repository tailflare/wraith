//! More of the picture, each in its own window with its own camera. The player can dock them.

const std = @import("std");
const wraith = @import("wraith");
const Screen = @import("Screen.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const Views = @This();

a: std.mem.Allocator,
api: W.Api,
tool: W.Tool,

all: std.ArrayList(*One) = .empty,

const One = struct {
    of: *Views,

    /// The first free one when it opened, so its window is where that one was.
    nth: usize,

    screen: Screen,

    /// Null for the game's.
    camera: ?W.EntityId,

    panel: W.DockPanel = .none,

    fn build(one: *One, all: Ui.View) void {
        _ = one.screen.open("view");
        const ui = all.with(.{ .spacing = 0 }).column();
        ui.canvas(0, .init(one, draw));
        const row = ui.with(.{ .key = .from("seen") }).over(.topRight).row();
        one.screen.list(row.with(.{ .key = .from("camera"), .width = 160, .tip = .from("The camera to look through") }), one.camera, null, one, choose) catch std.log.warn("out of memory for the list of cameras", .{});
        if (one.screen.live.table != null) one.screen.live.drawings(row.with(.{ .key = .from("shown"), .icon = .from("eye"), .tip = .from("What to draw in the picture") }).menu("Shown"));
    }

    fn choose(one: *One, at: u32) void {
        one.camera = switch (one.screen.choiceAt(at)) {
            .camera => |x| x,
            .game, .last => null,
        };
        one.panel.changed();
    }

    fn draw(one: *One, d: Ui.Draw, room: Vec2f) void {
        _ = one.screen.draw(d, room, one.camera);
    }

    /// By its x.
    fn closed(one: *One) void {
        const all = &one.of.all;
        _ = all.orderedRemove(std.mem.findScalar(*One, all.items, one).?);
        one.free();
    }

    fn free(one: *One) void {
        one.panel.drop();
        one.screen.close();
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
    one.* = .{ .of = s, .nth = s.free(), .screen = .{ .a = s.a, .api = s.api }, .camera = camera };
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

/// Call when the cameras changed. One whose camera is gone shows the game's.
pub fn changed(s: *Views) void {
    if (s.all.items.len == 0) return;
    const v = s.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    for (s.all.items) |one| {
        if (one.camera) |x| if (!v.exists(x)) {
            one.camera = null;
        };
        one.panel.changed();
    }
}
