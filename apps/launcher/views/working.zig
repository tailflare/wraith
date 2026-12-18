//! What's being done to plugins, over everything until the list shows it.

const std = @import("std");
const kit = @import("lib_ui");
const Plugins = @import("../model/Plugins.zig");
const Page = @import("Page.zig");

pub fn show(p: Page, ui: kit.Ui.View, w: Plugins.Shown) !void {
    const verb = switch (w.doing) {
        .nothing, .checking => "CHECKING",
        .installing => "INSTALLING",
        .updating => "UPDATING",
        .uninstalling => "UNINSTALLING",
        _ => "CHANGING",
    };
    const name = if (w.title.len > 0) w.title else if (p.m.plugins.listingOf(w.id)) |l| l.manifest.plugin.title.slice() else w.id;
    const title = if (w.id.len == 0)
        try p.print("{s} PLUGINS", .{verb})
    else
        try p.print("{s} {s}", .{ verb, try std.ascii.allocUpperString(p.a, name) });
    const d = ui.with(.{ .width = 480, .spacing = 16 }).dialog(title, .none);
    if (w.total > 0) {
        d.text(.from(try p.print("{d}% of {d:.1} MB", .{ w.done * 100 / w.total, @as(f64, @floatFromInt(w.total)) / 1e6 })));
        d.bar(.from(@as(f32, @floatFromInt(w.done)) / @as(f32, @floatFromInt(w.total))));
    } else {
        d.text(.from("The list updates once it's done."));
        d.bar(.none);
    }
}
