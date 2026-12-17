//! Which exe in a game's folder is the game.

const std = @import("std");
const kit = @import("lib_ui");
const Play = @import("../model/Play.zig");
const words = @import("../model/words.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, ui: Ui.View, e: *const Play.Exes) !void {
    const play = &p.m.play;
    const g = p.m.gameOf(e.id) orelse return;
    const count = e.list.items.len;
    const name = try std.ascii.allocUpperString(p.a, words.nameOf(g));
    const d = ui.with(.{ .width = 680, .spacing = 16 }).dialog(if (e.list.heard) try p.print("{s} · {d} {s} IN THE FOLDER", .{ name, count, if (count == 1) "EXE" else "EXES" }) else try p.print("{s} · LOOKING…", .{name}), .init(play, Play.close));
    d.with(.{ .size = .big }).heading(.from("Which exe is the game?"));
    p.note(d, "Wraith attaches to the one you pick.");

    const rows = d.with(.{ .spacing = 4 }).scroll(320);
    // First, as they can be many
    if (e.other) |path| try row(p, rows, e, path, words.within(g.dir.slice(), path), "", "", .plain);
    for (e.list.items) |*x| {
        const path = x.path.slice();
        const what: []const u8, const tone: Ui.Tone = if (x.store) .{ "STARTED BY STORE", .second } else if (std.ascii.eqlIgnoreCase(path, g.launch.gameExe.slice())) .{ "LIKELY", .main } else .{ "", .plain };
        try row(p, rows, e, path, words.within(g.dir.slice(), path), try words.size(p.a, x.size), what, tone);
    }

    const ends = d.row();
    ends.button(.from("BROWSE…"), .init(play, Play.browseExe));
    ends.gap();
    ends.button(.from("CANCEL"), .init(play, Play.close));
    ends.with(.{ .tone = .main, .enabled = e.chosen != null }).button(.from("USE THIS ONE"), .init(play, Play.useExe));
}

fn row(p: Page, ui: Ui.View, e: *const Play.Exes, path: []const u8, shown: []const u8, size: []const u8, what: []const u8, tone: Ui.Tone) !void {
    const on = if (e.chosen) |c| std.ascii.eqlIgnoreCase(c, path) else false;
    const o = p.option(ui, path, path, on, try p.press(Play.chooseExe, .{ &p.m.play, path }));
    o.with(.{ .size = .small, .grow = 1 }).text(.from(shown));
    if (what.len > 0) o.with(.{ .size = .small, .tone = tone }).tag(.from(what));
    o.with(.{ .size = .small, .tone = .quiet, .width = 60 }).text(.from(size));
}
