//! Hides the game's UI, by leaving out the pass that draws it.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Relink = @import("granblue_relink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Hud = @This();

hooks: W.Hooks = .none,
runtime: rt.Runtime = undefined,
draw: Relink.drawUi_fn = undefined,
applied: Skry.Owned = .none,

/// There only while it's hidden.
hook: W.Hook = .none,

/// Without the pass, nothing applies it. Why is in the log.
pub fn start(h: *Hud, given: W.Api) void {
    h.hooks = given.hooks();
    h.runtime = given.runtime();
    h.draw = Relink.drawUi_find() orelse return;
    h.applied = given.scene().components(W.HideHud).apply(.init(h, apply));
}

/// Applied changes are already undone.
pub fn stop(h: *Hud) void {
    if (h.applied.table != null) h.applied.drop();
    if (h.hook.table != null) h.hook.drop();
    h.* = .{};
}

/// The game has one UI, so only its own counts.
fn apply(h: *Hud, entity: W.EntityId, to: skry.Opt(W.HideHud)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    if (to.get() == null) {
        if (h.hook.table != null) h.hook.drop();
        h.hook = .none;
    } else if (h.hook.table == null) {
        h.hook = h.hooks.add(@intFromPtr(h.draw), @intFromPtr(&leftOut), .{ .direct = true }).get() catch |err|
            return rt.explain(h.runtime, error.Failed, "can't hook the game's UI pass: {s}", .{rt.explanation(h.runtime, err)});
    }
}

fn leftOut(_: *u8, _: *u8, _: *u8) callconv(.c) void {}
