//! What Wraith hears the player do, given to a surface.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

/// A key or mouse button going down or up.
pub fn control(s: *kit.Surface, input: W.Input, of: Ui.Control, down: bool) void {
    switch (of.get() orelse return) {
        .key => |key| {
            const mods = input.mods();
            s.mods(.{ .ctrl = mods.ctrl, .shift = mods.shift, .alt = mods.alt, .super = mods.super });
            s.key(kit.keyOf(key), down);
        },
        .mouseButton => |button| s.button(@fromBackingInt(@intCast(@backingInt(button))), down),
        else => {},
    }
}

/// The wheel.
pub fn axis(s: *kit.Surface, a: W.AxisInput) void {
    switch (a.control.get() orelse return) {
        .mouseAxis => |which| switch (which) {
            .wheelY => s.wheel(0, a.value),
            .wheelX => s.wheel(a.value, 0),
            else => {},
        },
        else => {},
    }
}

comptime {
    for (@typeInfo(kit.Surface.Button).@"enum".field_names) |name| std.debug.assert(@backingInt(@field(kit.Surface.Button, name)) == @backingInt(@field(Ui.MouseButton, name)));
}
