//! Leaves gamepads to the game and sets when they vibrate, per the player's settings.

const wraith = @import("wraith");
const Shell = @import("wraith_shell").Wraith.Shell;
const Silence = @import("Silence.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Pads = @This();

api: W.Api,
silence: Silence,
changes: Skry.Owned = .none,

/// Held while the player leaves them to the game.
withheld: Skry.Owned = .none,

pub fn init(api: W.Api) Pads {
    return .{ .api = api, .silence = .{ .api = api, .hold = stopRumble } };
}

fn stopRumble(api: W.Api) Skry.Owned {
    return api.input().stopRumble();
}

pub fn start(p: *Pads) !void {
    const input = p.api.settings().of(Shell.Input);
    const now = input.get();
    try p.silence.start(now.vibrates);
    p.withhold(now.gameKeepsPads);
    p.changes = input.changed(.init(p, follow));
    if (p.changes.table == null) return error.Closing;
}

/// Call in a task.
pub fn stop(p: *Pads) void {
    Silence.end(&p.changes);
    p.silence.stop();
    Silence.end(&p.withheld);
}

fn follow(p: *Pads, to: Shell.Input) void {
    p.silence.follow(to.vibrates);
    p.withhold(to.gameKeepsPads);
}

fn withhold(p: *Pads, on: bool) void {
    if (on == (p.withheld.table != null)) return;
    if (on) p.withheld = p.api.input().withholdPads() else Silence.end(&p.withheld);
}
