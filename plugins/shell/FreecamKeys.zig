//! What does what while Freecam flies, listed over the game as the player has the keys.

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Saved = @import("wraith_shell").Wraith.Shell;
const W = wraith.Wraith;

const FreecamKeys = @This();

const Row = struct {
    label: []const u8,

    /// The keys' settings, by name. None for the mouse's.
    keys: []const []const u8 = &.{},

    mouse: enum { none, look, wheel } = .none,
};

const rows = [_]Row{
    .{ .label = "Look", .mouse = .look },
    .{ .label = "Move", .keys = &.{ "forward", "left", "back", "right" } },
    .{ .label = "Up, down", .keys = &.{ "up", "down" } },
    .{ .label = "Faster, slower", .keys = &.{ "faster", "slower" } },
    .{ .label = "Speed", .mouse = .wheel },
    .{ .label = "Turn", .keys = &.{ "turnLeft", "turnRight", "lookUp", "lookDown" } },
    .{ .label = "Roll", .keys = &.{ "rollLeft", "rollRight" } },
    .{ .label = "Zoom", .keys = &.{ "zoomIn", "zoomOut" } },
    .{ .label = "Level", .keys = &.{"level"} },
    .{ .label = "Park", .keys = &.{"park"} },
    .{ .label = "Hide this", .keys = &.{"hide"} },
};

const most = 4;

/// The first of each row's.
chords: [rows.len][most]?Ui.Chord = @splat(@splat(null)),

const at: Vec2f = .{ .x = 16, .y = 64 };
const pad = 10;
const row_h = 20;
const keys_at = 110;
const wide = 300;

pub fn follow(x: *FreecamKeys, keys: W.FlyingKeys) void {
    x.put(keys);
}

pub fn followOurs(x: *FreecamKeys, keys: Saved.FreecamSettings) void {
    x.put(keys);
}

fn put(x: *FreecamKeys, keys: anytype) void {
    inline for (rows, &x.chords) |row, *chords| inline for (row.keys, 0..) |name, i| if (@hasField(@TypeOf(keys), name)) {
        const all = @field(keys, name).slice();
        chords[i] = if (all.len > 0) all[0] else null;
    };
}

pub fn draw(x: *const FreecamKeys, api: W.Api, d: Ui.Draw, look: W.LookWith) void {
    const colors = d.colors();
    var shown: usize = 0;
    for (&rows, &x.chords) |*row, *chords| shown += @intFromBool(row.mouse != .none or chords[0] != null);
    d.rect(at, .{ .x = wide, .y = @as(f32, @floatFromInt(shown)) * row_h + 2 * pad }, (colors.bg & 0xFFFFFF00) | 0xB0, 4, 0);
    const label: Ui.TextStyle = .{ .size = 13, .color = colors.dim };
    const key: Ui.TextStyle = .{ .size = 13, .color = colors.text, .marked = true };
    var i: usize = 0;
    for (&rows, &x.chords) |*row, *chords| {
        // One with no key has nothing to say
        if (row.mouse == .none and chords[0] == null) continue;
        defer i += 1;
        const y = at.y + pad + @as(f32, @floatFromInt(i)) * row_h;
        _ = d.text(.{ .x = at.x + pad, .y = y }, row.label, label);
        var along = at.x + pad + keys_at;
        switch (row.mouse) {
            .look => _ = d.text(.{ .x = along, .y = y }, lookedWith(look), key),
            .wheel => _ = d.text(.{ .x = along, .y = y }, "[[key:MouseWheelY]]", key),
            .none => for (chords) |chord| if (chord) |one| {
                along += d.text(.{ .x = along, .y = y }, api.input().chordMark(one), key).x + 6;
            },
        }
    }
}

fn lookedWith(look: W.LookWith) []const u8 {
    return switch (look) {
        .middle => "Hold [[key:MouseMiddle]]",
        .left => "Hold [[key:MouseLeft]]",
        .always => "[[icon:mouse-move]]",
        else => "Hold [[key:MouseRight]]",
    };
}
