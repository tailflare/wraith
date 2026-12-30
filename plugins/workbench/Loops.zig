//! Frame loops, the game's and each tool's, and which one Frames shows.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Loops = @This();

api: W.Api,

/// The `timing` of the selected one. 0 is the game's, which always exists.
picked: u32 = 0,

/// All there are, the game's first. Good for a call or two.
pub fn all(l: *const Loops) []const W.FrameLoop {
    return l.api.time().loops();
}

/// The selected one, or the game's if that's gone.
pub fn now(l: *const Loops) ?W.FrameLoop {
    const each = l.all();
    for (each) |x| if (x.timing == l.picked) return x;
    return if (each.len > 0) each[0] else null;
}

/// The game, or a tool by its title.
pub fn name(x: W.FrameLoop) []const u8 {
    return if (x.owner.len == 0) "Game" else x.title.slice();
}

/// Where it's described, with memory that lasts as long as that.
pub fn choose(l: *Loops, a: std.mem.Allocator, ui: Ui.View) !void {
    const each = try a.dupe(W.FrameLoop, l.all());
    if (each.len == 0) return;
    const names = try a.alloc(skry.String, each.len);
    var at: u32 = 0;
    for (names, each, 0..) |*to, x, i| {
        to.* = .from(try a.dupe(u8, name(x)));
        if (x.timing == l.picked) at = @intCast(i);
    }
    ui.with(.{ .key = .from("whose"), .width = 112 }).choice("", @as([]const skry.String, names), at, .init(l, pickNth));
}

fn pickNth(l: *Loops, i: u32) void {
    const each = l.all();
    if (i < each.len) l.picked = each[i].timing;
}
