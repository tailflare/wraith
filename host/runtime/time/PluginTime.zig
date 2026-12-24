//! A plugin's `Wraith.Time`: time for everyone, and the game's frames.

const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const PluginScene = @import("../scene/PluginScene.zig");
const Pacing = @import("Pacing.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

/// A plugin's `PluginScene`, as its `Wraith.Time`.
pub const PluginTime = opaque {
    fn of(t: *PluginTime) *PluginScene {
        return @ptrCast(@alignCast(t));
    }

    pub fn real(t: *PluginTime) f64 {
        return t.of().scene.time.real();
    }

    pub fn ofDay(t: *PluginTime) f64 {
        return t.of().scene.time.ofDay();
    }

    pub fn date(t: *PluginTime) W.Date {
        return t.of().scene.time.date();
    }

    pub fn simulation(t: *PluginTime, entity: W.EntityId) f64 {
        return t.of().scene.time.simulation(entity);
    }

    pub fn now(t: *PluginTime, entity: W.EntityId, source: W.TimeSource) f64 {
        return t.of().scene.time.secondsBy(entity, source);
    }

    pub fn speed(t: *PluginTime, entity: W.EntityId) f64 {
        return t.of().scene.time.speed(entity);
    }

    pub fn frames(t: *PluginTime) W.Frames {
        return .from(&t.of().things.display.graphics.loop);
    }

    pub fn pacing(t: *PluginTime) W.Pacing {
        return .from(@as(*Pacing.PluginPacing, @ptrCast(t.of().things)));
    }

    pub fn loops(t: *PluginTime) skry.ConstSlice(W.FrameLoop) {
        const a = Answers.fresh() catch return .empty;
        const d = t.of().things.display;
        const g = &d.graphics;
        return .from(d.windows.loops.list(a, g.loop.info(g.messages())) catch return .empty);
    }

    pub fn clocks(t: *PluginTime) skry.ConstSlice(W.ClockInfo) {
        const c = t.of().scene.time.clocks orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(c.infos(a) catch return .empty);
    }
};
