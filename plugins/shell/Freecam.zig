//! Freecam, a mode its tweak turns on: the player flies the game's camera, or parks it to play. Off, everything's as it was.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const FreecamKeys = @import("FreecamKeys.zig");
const FreecamStrip = @import("FreecamStrip.zig");
const Saved = @import("wraith_shell").Wraith.Shell;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Freecam = @This();

const io = @import("shared_builtin").io;
const title = "Freecam";
const tweak_id = "wraith.shell:freecam.skry/Wraith/Shell/Freecam";
const group = "Wraith.Shell.FreecamSettings.";

api: W.Api,
settings: W.Setting(Saved.FreecamSettings) = .none,
bound: W.Setting(W.FlyingKeys) = .none,
flying: W.Setting(W.Flying) = .none,
strip: FreecamStrip = undefined,
attached: Skry.Owned = .none,
layer: Skry.Owned = .none,
follows: [3]Skry.Owned = @splat(.none),

/// While it's on.
keys: W.InputContext = .none,

/// While it flies.
flying_keys: W.InputContext = .none,

/// For what follows.
lock: std.Io.Mutex = .init,

control: W.CameraControl = .none,

/// None while it's parked.
flight: W.CameraFlight = .none,

pausing: W.Drive(W.Speed) = .none,

/// The strip and the keys, till it's off.
is_hidden: bool = false,

shows_keys: bool = true,
look: W.LookWith = .right,
list: FreecamKeys = .{},

pub fn attach(f: *Freecam) !void {
    const api = f.api;
    f.settings = api.settings().of(Saved.FreecamSettings);
    f.bound = api.settings().of(W.FlyingKeys);
    f.flying = api.settings().of(W.Flying);
    f.follow(f.settings.get());
    f.followKeys(f.bound.get());
    f.followFlying(f.flying.get());
    f.follows = .{ f.settings.changed(.init(f, follow)), f.bound.changed(.init(f, followKeys)), f.flying.changed(.init(f, followFlying)) };
    for (f.follows) |x| if (x.table == null) return error.Closing;
    f.strip = .{ .freecam = f };
    try f.strip.open();
    f.keys = api.input().context(false);
    f.flying_keys = api.input().context(false);
    if (f.keys.table == null or f.flying_keys.table == null) return error.Closing;
    _ = try f.keys.bindKey(group ++ "park", .{ .inTools = false }, .init(f, whenPressed(togglePark)));
    _ = try f.flying_keys.bindKey(group ++ "hide", .{ .inTools = false }, .init(f, whenPressed(toggleHidden)));
    f.layer = api.overlay().add(.under, .init(f, draw));
    f.attached = api.tweaks().of(Saved.Freecam).attach(.from(f));
    if (f.layer.table == null or f.attached.table == null) return error.Closing;
}

/// In a task.
pub fn detach(f: *Freecam) void {
    if (f.attached.table != null) f.attached.drop();
    f.attached = .none;
    f.stop();
    inline for (.{ &f.layer, &f.keys, &f.flying_keys, &f.follows[0], &f.follows[1], &f.follows[2] }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    f.strip.close();
}

// The tweak's

pub fn start(f: *Freecam, _: Saved.Freecam) W.TweakError.Error!void {
    const cameras = f.api.cameras();
    const why = if (cameras.active() == null) "the game has no camera right now" else if (!cameras.canMove()) "no plugin can move this game's camera" else "";
    if (why.len > 0) return rt.explain(f.api.runtime(), error.Failed, "{s}", .{why});
    const control = cameras.control(title);
    if (control.table == null) return error.Failed;
    {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        f.control = control;
        f.is_hidden = false;
    }
    f.keys.enable(true);
    f.fly();
}

pub fn stop(f: *Freecam) void {
    if (f.keys.table != null) f.keys.enable(false);
    if (f.flying_keys.table != null) f.flying_keys.enable(false);
    f.lock.lockUncancelable(io);
    const control = f.control;
    const flight = f.flight;
    const pausing = f.pausing;
    f.control = .none;
    f.flight = .none;
    f.pausing = .none;
    f.lock.unlock(io);
    inline for (.{ flight, control, pausing }) |x| if (x.table != null) x.drop();
    f.showStrip();
}

/// Turns the tweak off, from the strip.
pub fn turnOff(f: *Freecam) void {
    f.api.tweaks().setOn(tweak_id, false) catch |err| std.log.warn("can't turn Freecam off: {t}", .{err});
}

// Any thread

pub fn isParked(f: *Freecam) bool {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    return f.control.table != null and f.flight.table == null;
}

pub fn togglePark(f: *Freecam) void {
    if (f.isParked()) f.fly() else f.park();
}

fn fly(f: *Freecam) void {
    {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        if (f.control.table == null or f.flight.table != null) return;
        f.flight = f.control.fly(.game);
        if (f.flight.table == null) return;
    }
    f.flying_keys.enable(true);
    f.showStrip();
}

fn park(f: *Freecam) void {
    f.flying_keys.enable(false);
    f.lock.lockUncancelable(io);
    const flight = f.flight;
    f.flight = .none;
    f.lock.unlock(io);
    if (flight.table != null) flight.drop();
}

fn toggleHidden(f: *Freecam) void {
    {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        f.is_hidden = !f.is_hidden;
    }
    f.showStrip();
}

fn showStrip(f: *Freecam) void {
    const shows = shows: {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        break :shows f.control.table != null and !f.is_hidden;
    };
    if (f.strip.panel.table != null) f.strip.panel.setOpen(shows);
}

/// Where the camera's going, or is while it's parked.
pub fn viewNow(f: *Freecam) ?W.CameraView {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    if (f.control.table == null) return null;
    if (f.flight.table != null) if (f.flight.target()) |x| return x;
    return f.control.view();
}

pub fn setView(f: *Freecam, to: W.CameraView) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    if (f.flight.table != null) f.flight.goTo(to) else if (f.control.table != null) f.control.set(to);
}

pub fn canPause(f: *Freecam) bool {
    if (f.api.scene().components(W.Speed).applied() != .yes) return false;
    const v = f.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    return if (f.api.scene().components(W.SpeedRange).read(v, W.game_entity)) |x| x.pauses else false;
}

pub fn isPausing(f: *Freecam) bool {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    return f.pausing.table != null;
}

/// Pauses the game, or drops its own pause.
pub fn togglePause(f: *Freecam) void {
    const made: W.Drive(W.Speed) = if (f.isPausing()) .none else f.api.scene().components(W.Speed).drive(W.game_entity, title);
    if (made.table != null) made.set(W.Speed{ .paused = true });
    f.lock.lockUncancelable(io);
    const is_on = f.control.table != null;
    const last = f.pausing;
    f.pausing = if (is_on) made else .none;
    f.lock.unlock(io);
    if (last.table != null) last.drop();
    if (!is_on and made.table != null) made.drop();
}

fn follow(f: *Freecam, to: Saved.FreecamSettings) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.shows_keys = to.controls;
    f.list.followOurs(to);
}

fn followKeys(f: *Freecam, to: W.FlyingKeys) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.list.follow(to);
}

fn followFlying(f: *Freecam, to: W.Flying) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.look = to.look;
}

fn whenPressed(comptime function: fn (*Freecam) void) fn (*Freecam, W.InputEvent) void {
    return struct {
        fn heard(f: *Freecam, e: W.InputEvent) void {
            if (e.what.get()) |what| if (what == .press) function(f);
        }
    }.heard;
}

/// Its keys, while it flies.
fn draw(f: *Freecam, d: Ui.Draw) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    if (f.flight.table == null or f.is_hidden or !f.shows_keys or !f.control.isActive()) return;
    f.list.draw(f.api, d, f.look);
}
