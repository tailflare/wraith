//! What's being done to plugins, over everything until the list shows it.

const std = @import("std");
const kit = @import("lib_ui");
const Plugins = @import("../model/Plugins.zig");
const Page = @import("Page.zig");

pub fn show(p: Page, ui: kit.Ui.View, w: Plugins.Work) !void {
    const verb = switch (w.kind) {
        .install => "INSTALLING",
        .update => "UPDATING",
        .uninstall => "UNINSTALLING",
    };
    const title = if (w.id.len == 0)
        try p.print("{s} PLUGINS", .{verb})
    else
        try p.print("{s} {s}", .{ verb, try std.ascii.allocUpperString(p.a, if (p.m.plugins.listingOf(w.id)) |l| l.manifest.plugin.title.slice() else w.id) });
    const d = ui.with(.{ .width = 480, .spacing = 16 }).dialog(title, .none);
    d.text(.from("The list updates once it's done."));
    d.bar(.none);
}
