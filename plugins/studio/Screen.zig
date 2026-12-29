//! A live picture of a camera or of the game's frame, and the list to pick which from.

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;
const skry = wraith.skry;

const Screen = @This();

a: std.mem.Allocator,
api: W.Api,

/// None until something shows it.
live: W.LivePicture = .none,

/// The cameras in the list, after the game's.
listed: std.ArrayList(W.EntityId) = .empty,

/// Width over height, where it isn't the game's frame.
const shape = 16.0 / 9.0;

/// Once nothing's drawn any more.
pub fn close(s: *Screen) void {
    s.live.drop();
    s.live = .none;
    s.listed.deinit(s.a);
}

/// True the first time. What's shown over it is saved by `key`.
pub fn open(s: *Screen, key: []const u8) bool {
    if (s.live.table != null) return false;
    s.live = s.api.graphics().live(key);
    return s.live.table != null;
}

/// Lists the game's own camera as "Game", then the others, then `last`.
pub fn list(s: *Screen, ui: Ui.View, picked: ?W.EntityId, last: ?[]const u8, ctx: anytype, comptime chosen: fn (@TypeOf(ctx), u32) void) !void {
    const scene = s.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const active = s.api.cameras().active();
    s.listed.clearRetainingCapacity();
    var names: std.ArrayList(skry.String) = .empty;
    defer names.deinit(s.a);
    try names.append(s.a, .from("Game"));
    var at: u32 = 0;
    for (v.having(W.Camera)) |x| {
        if (x == active and x != picked) continue;
        try s.listed.append(s.a, x);
        try names.append(s.a, if (scene.components(W.Name).read(v, x)) |name| name.text else .from("Camera"));
        if (x == picked) at = @intCast(s.listed.items.len);
    }
    if (last) |label| try names.append(s.a, .from(label));
    ui.choice("", names.items, at, .init(ctx, chosen));
}

pub const Choice = union(enum) { game, camera: W.EntityId, last };

/// The one at `at` in the list.
pub fn choiceAt(s: *const Screen, at: u32) Choice {
    if (at == 0) return .game;
    if (at > s.listed.items.len) return .last;
    return .{ .camera = s.listed.items[at - 1] };
}

pub const Drawn = struct { at: Vec2f, size: Vec2f };

/// As big as fits in `room`. Null, with why drawn, until there's a picture.
pub fn draw(s: *Screen, d: Ui.Draw, room: Vec2f, picked: ?W.EntityId) ?Drawn {
    if (s.live.table == null or room.x < 8 or room.y < 8) return null;
    const wide = @min(room.x, room.y * shape) * d.pixelScale();
    // The game's own picture is the same as one from the camera it's drawn from
    s.live.setCamera(if (picked == s.api.cameras().active()) null else picked, .{ .width = @trunc(wide), .height = @trunc(wide / shape) });
    const known = s.live.size();
    // Ask for it here, as the game is only copied while something draws it
    const size: Vec2f = if (known) |x| .{ .x = @floatFromInt(x.width), .y = @floatFromInt(x.height) } else room;
    const shown = size.scale(@min(room.x / size.x, room.y / size.y));
    const at = room.sub(shown).scale(0.5);
    s.live.draw(d, at, shown);
    if (known != null) return .{ .at = at, .size = shown };
    const why = s.live.stats().problem;
    const said: skry.String = if (why.len > 0) why else .from("Waiting for the game to draw.");
    _ = d.text(.{ .x = 16, .y = room.y / 2 - 10 }, said.slice(), .{ .color = d.colors().soft, .room = room.x - 32, .@"align" = .center, .fit = .wrap });
    return null;
}
