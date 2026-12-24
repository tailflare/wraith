//! Times hook and heap calls while a panel showing them is open, or while `keep` is on. Tool thread only.

const W = @import("wraith").Wraith;

const Calls = @This();

api: W.Api,

/// Ticked by the player: when nothing that shows them is seen too.
keep: bool = false,

wanted: bool = false,
on: bool = false,

/// Set by its panel when it's drawn.
pub fn want(x: *Calls) void {
    x.wanted = true;
}

/// Once a frame's panels are drawn, and as the window's closed.
pub fn settle(x: *Calls) void {
    x.set(x.wanted or x.keep);
    x.wanted = false;
}

pub fn stop(x: *Calls) void {
    x.set(false);
}

fn set(x: *Calls, on: bool) void {
    if (x.on == on) return;
    x.on = on;
    x.api.usage().timeCalls(on).drop();
}
