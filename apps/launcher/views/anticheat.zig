//! Whether to go into a game that has anti-cheat, or while some runs on the PC.

const std = @import("std");
const kit = @import("lib_ui");
const Play = @import("../model/Play.zig");
const Page = @import("Page.zig");

const watches = "It may watch every program, so it could notice Wraith in any game while it runs.";

pub fn show(p: Page, ui: kit.Ui.View, g: *const Play.Guarded) !void {
    const play = &p.m.play;
    var title: std.ArrayList(u8) = .empty;
    try title.appendSlice(p.a, "ANTI-CHEAT");
    for (g.found) |one| try title.print(p.a, " · {s}", .{try std.ascii.allocUpperString(p.a, one.label)});
    for (g.running) |one| try title.print(p.a, " · {s}", .{try std.ascii.allocUpperString(p.a, one.label)});
    const d = ui.with(.{ .tone = .danger, .icon = .from("triangle-alert"), .width = 560, .spacing = 16 }).dialog(.from(title.items), .init(play, Play.close));
    if (g.found.len > 0) {
        d.with(.{ .size = .big }).heading(try p.print("{s} has anti-cheat", .{g.name}));
        d.text(.from("Wraith doesn't attach to games with anti-cheat. Doing it anyway can get your account banned, and online play may stop working."));
        try files(p, d, g.found);
    }
    if (g.running.len > 0) {
        if (g.found.len == 0) d.with(.{ .size = .big }).heading(.from("Anti-cheat is running"));
        d.text(try p.print("{s}{s}", .{ if (g.found.len > 0) "Anti-cheat is also running on your PC. " else "", watches }));
        try files(p, d, g.running);
    }
    const ends = d.row();
    ends.gap();
    ends.button(.from("CANCEL"), .init(play, Play.close));
    ends.with(.{ .tone = .danger }).button(.from("ATTACH ANYWAY"), .init(play, Play.goAnyway));
}

fn files(p: Page, ui: kit.Ui.View, found: []const Play.Guarded.Found) !void {
    const box = ui.with(.{ .spacing = 4 }).card();
    for (found) |one| box.with(.{ .size = .small }).text(try p.print("found  {s}", .{one.file}));
}
