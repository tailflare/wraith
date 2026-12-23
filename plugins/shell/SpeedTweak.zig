//! The Game speed tweak, listed while a plugin can change this game's.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Saved = @import("wraith_shell").Wraith.Shell;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const SpeedTweak = @This();

api: W.Api,
attached: Skry.Owned = .none,
driving: W.Drive(W.Speed) = .none,

pub fn attach(s: *SpeedTweak) !void {
    s.attached = s.api.tweaks().of(Saved.GameSpeed).attach(.from(s));
    if (s.attached.table == null) return error.Closing;
}

/// In a task.
pub fn detach(s: *SpeedTweak) void {
    if (s.attached.table != null) s.attached.drop();
    s.attached = .none;
    s.stop();
}

pub fn start(s: *SpeedTweak, values: Saved.GameSpeed) W.TweakError.Error!void {
    if (values.paused and !s.canPause()) return rt.explain(s.api.runtime(), error.Failed, "this game can't be paused", .{});
    if (s.driving.table == null) s.driving = s.api.scene().components(W.Speed).drive(W.game_entity, "Game speed");
    if (s.driving.table == null) return error.Failed;
    s.driving.set(W.Speed{ .simulation = values.speed, .paused = values.paused });
}

pub fn changed(s: *SpeedTweak, values: Saved.GameSpeed) W.TweakError.Error!void {
    return s.start(values);
}

pub fn stop(s: *SpeedTweak) void {
    if (s.driving.table != null) s.driving.drop();
    s.driving = .none;
}

fn canPause(s: *const SpeedTweak) bool {
    const v = s.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    return if (s.api.scene().components(W.SpeedRange).read(v, W.game_entity)) |x| x.pauses else true;
}
