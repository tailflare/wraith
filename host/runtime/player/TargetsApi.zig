//! `Wraith.Targets`: a plugin's view of the game's `Targets`.

const std = @import("std");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const Targets = @import("Targets.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

/// A plugin's `Game`, as its targets.
pub const Api = opaque {
    pub fn sets(x: *Api) skry.ConstSlice(W.TargetSet) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.targets().list(a) catch return .empty);
    }

    pub fn current(x: *Api, set: skry.String) skry.String {
        const a = Answers.fresh() catch return .from(null);
        return .from(x.targets().current(a, set.slice()) catch null);
    }

    pub fn pick(x: *Api, set: skry.String, tag: skry.String) void {
        x.targets().pick(set.slice(), tag.optional()) catch x.game().log.write(.err, x.game().owner.id, "out of memory to pick a game");
    }

    pub fn changes(x: *Api) u32 {
        return x.targets().changes.load(.acquire);
    }

    fn game(x: *Api) *Game {
        return @ptrCast(@alignCast(x));
    }

    fn targets(x: *Api) *Targets {
        return &x.game().player.targets;
    }
};

test "a plugin picks which game it is" {
    const testing = std.testing;
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    const x = h.game.targets();
    const before = x.changes();
    try h.game.project().write(.from("a.skry"), .from("targets Trails { Kai, Kuro }")).check();
    try testing.expect(x.changes() != before);
    try testing.expectEqual(null, x.current(.from("Trails")).optional());
    x.pick(.from("Trails"), .from("Kuro"));
    try testing.expectEqualStrings("Kuro", x.current(.from("Trails")).slice());
    const set = x.sets().slice()[0];
    try testing.expectEqual(2, set.tags.len);
    try testing.expectEqual(null, set.found.optional());
}
