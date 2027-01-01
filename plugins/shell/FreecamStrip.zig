//! Freecam's strip along the bottom of the game: the camera's numbers, and what can be done with it.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Freecam = @import("Freecam.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const FreecamStrip = @This();

const degrees = 180.0 / std.math.pi;

freecam: *Freecam,
panel: W.Panel = .none,

pub fn open(s: *FreecamStrip) !void {
    s.panel = s.freecam.api.panels().strip(.{ .key = .from("freecam"), .width = 860, .open = false }, .init(s, build));
    if (s.panel.table == null) return error.Closing;
}

/// In a task.
pub fn close(s: *FreecamStrip) void {
    s.panel.drop();
    s.panel = .none;
}

fn build(s: *FreecamStrip, ui: Ui.View) void {
    ui.live(1, .init(s, contents));
}

fn contents(s: *FreecamStrip, ui: Ui.View) void {
    const f = s.freecam;
    const row = ui.with(.{ .spacing = 12 }).row();
    if (f.viewNow()) |view| {
        if (view.fov.get()) |fov| cell(row, "fov", "Field of view").number("", tenths(fov * degrees), .{ .min = 5, .max = 150, .step = 1, .unit = .from("°") }, .init(s, setFov));
        cell(row, "roll", "Roll").number("", tenths(view.angles.z * degrees), .{ .min = -180, .max = 180, .step = 0.5, .unit = .from("°") }, .init(s, setRoll));
    }
    cell(row, "speed", "Speed").number("", f.flying.get().speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(s, setSpeed));
    row.with(.{ .key = .from("rest"), .grow = 1 }).gap();
    const does = row.with(.{ .key = .from("does"), .spacing = 6 }).row();
    const is_paused = f.isPausing();
    const can_pause = f.canPause();
    does.with(.{ .key = .from("pause"), .icon = .from(if (is_paused) "play" else "pause"), .on = is_paused, .enabled = can_pause, .tip = .from(if (can_pause) "" else "No plugin can pause this game") }).button(if (is_paused) "Resume" else "Pause", .init(f, Freecam.togglePause));
    const is_parked = f.isParked();
    does.with(.{ .key = .from("park"), .icon = .from(if (is_parked) "send" else "square-parking"), .tip = .from(if (is_parked) "Moves the camera again" else "Leaves the camera here and lets you play") }).button(if (is_parked) "Fly" else "Park", .init(f, Freecam.togglePark));
    does.with(.{ .key = .from("studio"), .icon = .from("clapperboard"), .tip = .from("Opens Studio") }).button("Studio", .init(s, openStudio));
    does.with(.{ .key = .from("close"), .icon = .from("x"), .tip = .from("Turns Freecam off and puts everything back") }).button("", .init(f, Freecam.turnOff));
}

/// One value, under its label.
fn cell(row: Ui.View, key: []const u8, label: []const u8) Ui.View {
    const in = row.with(.{ .key = .from(key), .spacing = 2, .width = 108 }).column();
    in.with(.{ .tone = .soft, .size = .small }).text(label);
    return in.with(.{ .key = .from("value") });
}

fn tenths(x: f64) f64 {
    return @round(x * 10) / 10;
}

fn setFov(s: *FreecamStrip, to: f64) void {
    var view = s.freecam.viewNow() orelse return;
    view.fov = .from(to / degrees);
    s.freecam.setView(view);
}

fn setRoll(s: *FreecamStrip, to: f64) void {
    var view = s.freecam.viewNow() orelse return;
    view.angles.z = to / degrees;
    s.freecam.setView(view);
}

fn setSpeed(s: *FreecamStrip, to: f64) void {
    var feel = s.freecam.flying.get();
    feel.speed = to;
    s.freecam.flying.set(feel);
}

fn openStudio(s: *FreecamStrip) void {
    const api = s.freecam.api;
    api.tools().focus("wraith.studio", "studio") catch |err| {
        _ = api.toasts().push(.{ .kind = .info, .title = .from("Studio can't be opened"), .text = .from(if (err == error.Withheld) rt.explanation(api.runtime(), err) else "Turn it on in Plugins.") });
    };
}
