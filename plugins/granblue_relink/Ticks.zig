//! When the game does its update.

const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;
const Relink = @import("granblue_relink").GranblueRelink;

const Ticks = @This();

phase: W.ProvidedPhase = .none,
hook: W.Hook = .none,

/// There before the detour's first call.
var provided: W.ProvidedPhase = .none;
var original: usize = 0;

/// Without it, it's all the game does between two frames. Why is in the log.
pub fn start(t: *Ticks, wraith: W.Api) void {
    const update = Relink.update_find() orelse return;
    t.phase = wraith.phases().provide(W.Update);
    if (t.phase.table == null) return;
    provided = t.phase;
    // Direct, as the whole game runs inside it, so it stays on the game's stack
    t.hook = wraith.hooks().add(@intFromPtr(update), @intFromPtr(&updated), .{ .original = &original, .direct = true }).get() catch |err| {
        wraith.log().write(.err, .from("can't hook the game's update"));
        wraith.log().write(.err, .from(rt.explanation(wraith.runtime(), err)));
        return t.stop();
    };
}

/// Waits for the current update.
pub fn stop(t: *Ticks) void {
    if (t.hook.table != null) t.hook.drop();
    if (t.phase.table != null) t.phase.drop();
    t.* = .{};
}

fn updated(loop: *u8) callconv(.c) void {
    provided.begin();
    defer provided.end();
    @as(Relink.update_fn, @ptrFromInt(original))(loop);
}
