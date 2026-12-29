//! Whether to let Wraith add its proxy to a folder only administrators can.

const std = @import("std");
const kit = @import("lib_ui");
const Play = @import("../model/Play.zig");
const Page = @import("Page.zig");

pub fn show(p: Page, ui: kit.Ui.View, b: *const Play.Blocked) !void {
    const play = &p.m.play;
    const d = ui.with(.{ .icon = .from("shield"), .width = 560, .spacing = 16 }).dialog("WINDOWS NEEDS YOUR OK", .init(play, Play.close));
    d.with(.{ .size = .big }).heading(try p.print("Wraith can't add files to {s}", .{b.name}));
    d.text("Wraith puts a DLL beside this game so it can load as the game starts. Only administrators can add files to its folder.");
    const box = d.with(.{ .spacing = 4 }).card();
    box.with(.{ .size = .small }).text(std.fs.path.dirname(b.exe) orelse b.exe);
    d.text("If you allow it, Windows asks you once. Any program you run can then add files to this folder, as with Steam's games.");
    const ends = d.row();
    ends.gap();
    ends.with(.{ .enabled = !b.allowing }).button("CANCEL", .init(play, Play.close));
    if (b.then == .play) ends.with(.{ .enabled = !b.allowing, .tip = .from("Wraith may load late. Turns this game's proxy DLL off") }).button("PLAY WITHOUT IT", .init(play, Play.playWithoutProxy));
    ends.with(.{ .tone = .main, .enabled = !b.allowing }).button(if (b.allowing) "ASKING…" else "ALLOW", .init(play, Play.allow));
}
