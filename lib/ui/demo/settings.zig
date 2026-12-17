//! The overlay demo's settings, as a panel: where its bar and toasts are, and toasts to see.

const std = @import("std");
const kit = @import("lib_ui");
const overlay = @import("overlay.zig");
const Ui = kit.Ui;

pub var bar: kit.Bar.Place = .bottom;

/// Null for none.
pub var developer: ?Ui.DevBarPlace = null;

pub var toasts: Ui.ToastPlace = .bottomRight;

var panel: *kit.Panel = undefined;

pub fn open(a: std.mem.Allocator) !void {
    panel = try .create(.{ .a = a, .build = .from(build), .wake = .{ .ctx = undefined, .func = struct {
        fn nothing(_: *anyopaque) void {}
    }.nothing } });
}

pub fn close() void {
    panel.destroy();
}

/// Both its sides are this thread's here.
pub fn show(w: *kit.Widgets, r: kit.paint.Rect) void {
    panel.run();
    panel.show(w, r.inset(18));
}

fn build(ui: Ui.View) void {
    const places = ui.section(.from("Places"));
    places.choice(.from("Bar"), .from(&[_]kit.String{ .from("Bottom"), .from("Left"), .from("Right") }), @intCast(@backingInt(bar)), .from(setBar));
    places.choice(.from("Developer bar"), .from(&[_]kit.String{ .from("Off"), .from("Top"), .from("Bottom") }), if (developer) |d| @as(u32, @intCast(@backingInt(d))) + 1 else 0, .from(setDeveloper));
    places.choice(.from("Toasts"), .from(&[_]kit.String{ .from("Bottom right"), .from("Bottom middle"), .from("Bottom left"), .from("Top right"), .from("Top middle"), .from("Top left") }), @intCast(@backingInt(toasts)), .from(setToasts));
    const some = ui.section(.from("Toasts"));
    const kinds = some.flow();
    kinds.button(.from("Info"), .from(info));
    kinds.button(.from("Warning"), .from(warning));
    kinds.button(.from("Failure"), .from(failure));
    kinds.button(.from("Long"), .from(long));
    const going = some.flow();
    going.button(.from("Progress"), .from(overlay.save));
    going.button(.from("Kept up"), .from(keepUp));
}

fn setBar(to: u32) void {
    bar = @fromBackingInt(@intCast(to));
}

fn setDeveloper(to: u32) void {
    developer = if (to == 0) null else @fromBackingInt(@intCast(to - 1));
}

fn setToasts(to: u32) void {
    toasts = @fromBackingInt(@intCast(to));
}

fn info() void {
    _ = overlay.push(.{ .title = .from("Wraith 0.2 is out"), .text = .from("It goes in as you next start a game.") });
}

fn warning() void {
    _ = overlay.push(.{ .kind = .warning, .title = .from("Key on two things"), .text = .from("F8 opens Studio and drops a marker.") });
}

fn failure() void {
    _ = overlay.push(.{ .kind = .failure, .title = .from("Drift Trainer stopped"), .text = .from("main.lua:14: no such function"), .seconds = 8 });
}

fn long() void {
    _ = overlay.push(.{ .text = .from("Studio made this pose with 1.5, and you have 1.4. What it doesn't know is kept as it was, so nothing's lost if you save it again here.") });
}

fn keepUp() void {
    _ = overlay.push(.{ .title = .from("Finding signatures"), .text = .from("3 of 11 moved since the last update. Click it away."), .seconds = 0 });
}
