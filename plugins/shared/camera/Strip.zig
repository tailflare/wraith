//! A view camera's controls, in a line under its picture and in Details.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Flight = @import("Flight.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

pub const pin_tip = "Pinned stays where it is. Unpinned follows the game from there";
pub const reset_tip = "Reset to how the game has it";

/// Always the same height. `frame_keys` frame the selection. Its text is in `a`.
pub fn build(x: *Flight, a: std.mem.Allocator, ui: Ui.View, frame_keys: []const Ui.Chord) void {
    const active = x.camera();
    const can = x.isPossible();
    ui.with(.{ .key = .from("who"), .width = 92, .icon = .from("video"), .cut = true, .tone = if (x.state() == .game) .soft else .warning }).text(if (!can) "Can't move" else said(x));
    fly(x, ui, can);
    modes(x, ui, can);
    const has_picks = x.of.hasPicks();
    const tip = if (has_picks) tipOf(a, frame_keys) catch "" else "Select something to frame first";
    ui.with(.{ .key = .from("frame"), .enabled = can and has_picks, .icon = .from("focus"), .marked = true, .tip = .from(tip) }).button("Frame selected", .init(x, frame));
    ui.with(.{ .key = .from("bring"), .enabled = has_picks, .icon = .from("import"), .tip = .from(if (has_picks) "Move the selection to the camera" else "Select something to move to the camera first") }).button("", .init(x, Flight.bring));
    const entity = active orelse return;
    const pinned = x.of.pinned(&.{entity});
    ui.with(.{ .key = .from("pin"), .icon = .from("pin"), .on = pinned orelse false, .enabled = pinned != null, .tip = .from(pin_tip) }).button("", .init(x, togglePin));
    ui.with(.{ .key = .from("reset"), .icon = .from("rotate-ccw"), .enabled = x.of.canReset(&.{entity}), .tip = .from(reset_tip) }).button("", .init(x, reset));
    const fast = ui.with(.{ .key = .from("speed"), .spacing = 6 }).row();
    fast.with(.{ .tone = .soft }).text("Speed");
    speed(x, fast.with(.{ .key = .from("value"), .width = 92, .tip = .from("How fast it flies. Hold the right button and scroll to change it") }));
    ui.with(.{ .key = .from("more"), .icon = .from("sliders-horizontal"), .tip = .from("Select the camera to see more in Details") }).button("", .init(x, select));
}

/// Changes with everything `build` shows.
pub fn hash(x: *Flight, h: *std.hash.Wyhash) void {
    const entity = x.camera();
    std.hash.autoHash(h, .{ entity, x.isPossible(), x.state(), x.flies(), x.orbits(), x.isGames(), x.of.hasPicks() });
    if (entity) |one| std.hash.autoHash(h, .{ x.of.pinned(&.{one}), x.of.canReset(&.{one}) });
    std.hash.autoHash(h, @as(u64, @bitCast(x.of.api.settings().of(W.Flying).get().speed)));
}

pub fn said(x: *const Flight) []const u8 {
    return switch (x.state()) {
        .game => if (x.isGames()) "Game" else "Not moved",
        .moving => if (x.orbits()) "Orbiting" else "Flying",
        .parked => "Parked",
    };
}

pub fn fly(x: *Flight, ui: Ui.View, can: bool) void {
    if (x.flies()) return ui.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .icon = .from("square-parking"), .tip = .from("Keeps the camera where it is and gives the controls back to the game") }).button("Park", .init(x, Flight.park));
    ui.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .enabled = can, .icon = .from("send"), .tip = .from("Fly with the game's keyboard, mouse or controller. You can also hold the right button on the picture") }).button("Fly", .init(x, Flight.fly));
}

pub fn modes(x: *Flight, ui: Ui.View, can: bool) void {
    const orbits = x.orbits();
    const can_orbit = orbits or x.of.hasPicks();
    const joined = ui.with(.{ .key = .from("way"), .spacing = 0 }).row();
    joined.with(.{ .key = .from("free"), .on = !orbits, .enabled = can, .tip = .from("Fly anywhere. Scroll to move forward and back") }).button("Free", .init(x, Flight.goFree));
    joined.with(.{ .key = .from("orbit"), .on = orbits, .enabled = can and can_orbit, .tip = .from(if (can_orbit) "Circle the selection. Scroll to move closer or further" else "Select something to orbit first") }).button("Orbit", .init(x, Flight.goAround));
}

/// For every camera.
pub fn speed(x: *Flight, ui: Ui.View) void {
    ui.number("", x.of.api.settings().of(W.Flying).get().speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(x, setSpeed));
}

fn setSpeed(x: *Flight, to: f64) void {
    const setting = x.of.api.settings().of(W.Flying);
    var feel = setting.get();
    feel.speed = to;
    setting.set(feel);
}

fn togglePin(x: *Flight) void {
    x.of.togglePin(&.{x.camera() orelse return});
}

pub fn reset(x: *Flight) void {
    x.of.reset(&.{x.camera() orelse return});
    x.of.steps.did("Reset camera");
}

fn tipOf(a: std.mem.Allocator, frame_keys: []const Ui.Chord) error{OutOfMemory}![]const u8 {
    const frames = try lib_view.keys.tipped(a, "Turn and move to see the whole selection", frame_keys);
    return std.fmt.allocPrint(a, "{s}. Hold [[key:Ctrl]] to only turn", .{frames});
}

fn frame(x: *Flight) void {
    if (x.of.api.input().mods().ctrl) x.face() else x.frame();
}

fn select(x: *Flight) void {
    if (x.camera()) |camera| x.of.selection.set(&[_]W.Pick{.{ .entity = camera }});
}
