//! The marks the debugger puts on an instruction, thread or breakpoint.

const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

pub const Sign = enum {
    none,
    breakpoint,

    off,

    /// The selected thread, or where it is.
    here,

    other,
};

pub const wide = 14;

/// Draws it from `x`, centered on `y`.
pub fn draw(d: Ui.Draw, x: f32, y: f32, sign: Sign) void {
    const at: Vec2f = .{ .x = x + wide / 2 - 1, .y = y };
    switch (sign) {
        .none => {},
        .breakpoint => d.circle(at, 3.5, d.colors().dangerLight, 0),
        .off => d.circle(at, 3, d.colors().dangerLight, 1),
        .here, .other => {
            const points = [_]Vec2f{ .{ .x = at.x - 5, .y = at.y - 4.5 }, .{ .x = at.x + 6, .y = at.y }, .{ .x = at.x - 5, .y = at.y + 4.5 } };
            d.shape(&points, if (sign == .here) d.colors().warn else d.colors().dim);
        },
    }
}
