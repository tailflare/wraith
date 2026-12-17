//! Whether to go into a game that has anti-cheat.

const std = @import("std");
const kit = @import("lib_ui");
const Play = @import("../model/Play.zig");
const Page = @import("Page.zig");

pub fn show(p: Page, ui: kit.Ui.View, g: *const Play.Guarded) !void {
    const play = &p.m.play;
    var title: std.ArrayList(u8) = .empty;
    try title.appendSlice(p.a, "ANTI-CHEAT");
    for (g.found) |one| try title.print(p.a, " · {s}", .{try std.ascii.allocUpperString(p.a, one.label)});
    const d = ui.with(.{ .tone = .danger, .icon = .from("triangle-alert"), .width = 560, .spacing = 16 }).dialog(.from(title.items), .init(play, Play.close));
    d.with(.{ .size = .big }).heading(try p.print("{s} has anti-cheat", .{g.name}));
    d.text(.from("Wraith doesn't attach to games with anti-cheat. Doing it anyway can get your account banned, and online play may stop working."));
    const files = d.with(.{ .spacing = 4 }).card();
    for (g.found) |one| files.with(.{ .size = .small }).text(try p.print("found  {s}", .{one.file}));
    const ends = d.row();
    ends.gap();
    ends.button(.from("CANCEL"), .init(play, Play.close));
    ends.with(.{ .tone = .danger }).button(.from("ATTACH ANYWAY"), .init(play, Play.goAnyway));
}
