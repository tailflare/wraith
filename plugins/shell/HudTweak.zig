//! The Hide HUD tweak, listed while a plugin can hide this game's.

const wraith = @import("wraith");
const Saved = @import("wraith_shell").Wraith.Shell;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const HudTweak = @This();

api: W.Api,
attached: Skry.Owned = .none,
hiding: W.Drive(W.HideHud) = .none,

pub fn attach(h: *HudTweak) !void {
    h.attached = h.api.tweaks().of(Saved.HideHud).attach(.from(h));
    if (h.attached.table == null) return error.Closing;
}

/// In a task.
pub fn detach(h: *HudTweak) void {
    if (h.attached.table != null) h.attached.drop();
    h.attached = .none;
    h.stop();
}

pub fn start(h: *HudTweak, _: Saved.HideHud) W.TweakError.Error!void {
    // Driven, so it's no step to undo
    h.hiding = h.api.scene().components(W.HideHud).drive(W.game_entity, "Hide HUD");
    if (h.hiding.table == null) return error.Failed;
    h.hiding.set(W.HideHud{});
}

pub fn stop(h: *HudTweak) void {
    if (h.hiding.table != null) h.hiding.drop();
    h.hiding = .none;
}
