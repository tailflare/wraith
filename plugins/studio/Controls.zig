//! What does what while the camera flies, listed over the game as the player has the keys.

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2 = @import("wraith_math").Wraith.Math.Vec2;
const Studio = @import("wraith_studio").Wraith.Studio;
const W = wraith.Wraith;

const Controls = @This();

const Row = struct {
    label: []const u8,

    /// The keys' settings, by name. None for the mouse's.
    keys: []const []const u8 = &.{},
    mouse: enum { none, look, wheel } = .none,

    /// What it does while orbiting, if that's different.
    orbiting: ?[]const u8 = null,
};

const rows = [_]Row{
    .{ .label = "Look", .mouse = .look },
    .{ .label = "Move", .keys = &.{ "forward", "left", "back", "right" } },
    .{ .label = "Up, down", .keys = &.{ "up", "down" } },
    .{ .label = "Faster, slower", .keys = &.{ "faster", "slower" } },
    .{ .label = "Speed", .mouse = .wheel, .orbiting = "Closer, further" },
    .{ .label = "Turn", .keys = &.{ "turnLeft", "turnRight", "lookUp", "lookDown" } },
    .{ .label = "Roll", .keys = &.{ "rollLeft", "rollRight" } },
    .{ .label = "Zoom", .keys = &.{ "zoomIn", "zoomOut" } },
    .{ .label = "Level", .keys = &.{"level"} },
    .{ .label = "Orbit", .keys = &.{"orbit"}, .orbiting = "Fly" },
    .{ .label = "Previous view", .keys = &.{"previous"} },
    .{ .label = "Park", .keys = &.{"fly"} },
    .{ .label = "Give back", .keys = &.{"giveBack"} },
    .{ .label = "Hide controls", .keys = &.{"controls"} },
};

const most = 4;

/// The first of each row's.
chords: [rows.len][most]?Ui.Chord = @splat(@splat(null)),

const at: Vec2 = .{ .x = 16, .y = 64 };
const pad = 10;
const row_h = 18;
const keys_at = 110;
const wide = 300;

pub fn follow(x: *Controls, keys: Studio.CameraKeys) void {
    inline for (rows, &x.chords) |row, *chords| inline for (row.keys, 0..) |name, i| {
        const all = @field(keys, name).slice();
        chords[i] = if (all.len > 0) all[0] else null;
    };
}

pub fn draw(x: *const Controls, api: W.Api, d: Ui.Draw, look: Studio.LookWith, orbits: bool) void {
    const colors = d.colors();
    d.rect(at, .{ .x = wide, .y = rows.len * row_h + 2 * pad }, (colors.bg & 0xFFFFFF00) | 0xB0, 4, 0);
    const label: Ui.TextStyle = .{ .size = 13, .color = colors.dim };
    const key: Ui.TextStyle = .{ .font = .code, .size = 12, .color = colors.text };
    for (&rows, &x.chords, 0..) |*row, *chords, i| {
        const y = at.y + pad + @as(f32, @floatFromInt(i)) * row_h;
        _ = d.text(.{ .x = at.x + pad, .y = y }, .from(if (orbits) row.orbiting orelse row.label else row.label), label);
        var along = at.x + pad + keys_at;
        switch (row.mouse) {
            .look => _ = d.text(.{ .x = along, .y = y }, .from(lookedWith(look)), key),
            .wheel => _ = d.text(.{ .x = along, .y = y }, .from("Mouse wheel"), key),
            .none => for (chords) |chord| if (chord) |one| {
                along += d.text(.{ .x = along, .y = y }, api.input().chordText(one), key).x + 8;
            },
        }
    }
}

pub fn lookedWith(look: Studio.LookWith) []const u8 {
    return switch (look) {
        .middle => "Hold the middle button",
        .left => "Hold the left button",
        .always => "Mouse",
        else => "Hold the right button",
    };
}
