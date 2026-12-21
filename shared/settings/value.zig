//! Controls for changing a setting or tweak value, except keys and entities.

const std = @import("std");
const handlers = @import("lib_view").handlers;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

/// Calls `set` with `args` and the new value. `a` must last as long as the panel.
pub fn describe(a: std.mem.Allocator, ui: Ui.View, label: skry.String, v: *const W.SettingInfo, comptime set: anytype, args: anytype) !void {
    const To = struct {
        fn toggled(with: @TypeOf(args), on: bool) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .toggle = on })});
        }

        fn picked(with: @TypeOf(args), n: u32) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .choice = n })});
        }

        fn typed(with: @TypeOf(args), text: []const u8) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .text = .from(text) })});
        }

        fn numbered(with: @TypeOf(args), to: f64) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .number = to })});
        }
    };
    switch (v.value.get() orelse return) {
        .toggle => |on| ui.toggle(label.slice(), on, try handlers.toggled(a, To.toggled, .{args})),
        .choice => |n| ui.choice(label.slice(), v.choices.slice(), n, try handlers.picked(a, To.picked, .{args})),
        .text => |t| ui.field(label.slice(), t.slice(), try handlers.typed(a, To.typed, .{args}), .none, .none),
        .number => |n| {
            var range: Ui.Range = .{ .step = v.step.get() orelse if (v.whole) 1 else 0, .unit = v.unit };
            if (v.min.get()) |min| if (v.max.get()) |max| {
                range.min = min;
                range.max = max;
                return ui.slider(label.slice(), n, range, try handlers.slid(a, To.numbered, .{args}));
            };
            ui.number(label.slice(), n, range, try handlers.numbered(a, To.numbered, .{args}));
        },
        .keys, .entity => {},
    }
}
