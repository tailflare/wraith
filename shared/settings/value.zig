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

        fn slid(with: @TypeOf(args), to: f32) void {
            // As written, not the closest number to it
            numbered(with, @round(@as(f64, to) * 10000) / 10000);
        }

        fn numbered(with: @TypeOf(args), to: f64) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .number = to })});
        }
    };
    switch (v.value.get() orelse return) {
        .toggle => |on| ui.toggle(label, on, try handlers.toggled(a, To.toggled, .{args})),
        .choice => |n| ui.choice(label, .from(v.choices.slice()), n, try handlers.picked(a, To.picked, .{args})),
        .text => |t| ui.field(label, t, try handlers.typed(a, To.typed, .{args}), .none, .none),
        .number => |n| {
            var range: Ui.Range = .{ .step = v.step.get() orelse if (v.whole) 1 else 0, .unit = v.unit };
            if (v.min.get()) |min| if (v.max.get()) |max| {
                range.min = min;
                range.max = max;
                return ui.slider(label, @floatCast(n), range, try handlers.slid(a, To.slid, .{args}));
            };
            ui.number(label, n, range, try handlers.numbered(a, To.numbered, .{args}));
        },
        .keys, .entity => {},
    }
}
