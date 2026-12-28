//! Actions for what's selected in a panel, shared by the panel's commands and the Inspector.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;

/// `do` does one of them.
pub fn Offers(comptime T: type, comptime Does: type, comptime do: fn (*T, Does) void) type {
    return struct {
        pub const Offer = struct {
            /// Null for a line.
            does: ?Does,

            label: []const u8 = "",
            keys: skry.ConstSlice(Ui.Chord) = .empty,
            tip: []const u8 = "",
            enabled: bool = true,
            on: bool = false,
            danger: bool = false,

            pub const line: Offer = .{ .does = null };
        };

        /// Adds them with their commands in `a`, which lasts until the panel is rebuilt.
        pub fn inView(p: *T, a: std.mem.Allocator, ui: Ui.View, all: []const Offer) !void {
            for (all) |o| {
                const does = o.does orelse {
                    ui.line();
                    continue;
                };
                ui.with(.{ .marked = true, .tip = .from(o.tip), .enabled = o.enabled, .on = o.on, .tone = if (o.danger) .danger else .plain }).command(o.label, o.keys.slice(), try lib_view.handlers.press(a, do, .{ p, does }));
            }
        }
    };
}
