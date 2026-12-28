//! Which of wraith.io's games one added by hand is.

const std = @import("std");
const kit = @import("lib_ui");
const Linking = @import("../model/Linking.zig");
const words = @import("../model/words.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, ui: Ui.View) !void {
    const l = &p.m.linking;
    const g = p.m.gameOf(l.id.items) orelse return;
    const d = ui.with(.{ .width = 680, .spacing = 16 }).dialog(try p.upper(words.nameOf(g)), .init(l, Linking.close));
    d.with(.{ .size = .big }).heading("Which game is it?");
    p.note(d, "It gets that game's picture, engine and plugins.");
    d.search("Search wraith.io's games", l.find.items, try p.searched(Linking.setFind, .{l}));

    const rows = d.with(.{ .spacing = 4 }).scroll(320);
    if (!l.list.heard) p.note(rows, "Loading...");
    const typed = std.mem.trim(u8, l.find.items, " ");
    var shown: usize = 0;
    for (l.list.items) |*one| {
        const id = one.id.slice();
        const name = one.name.slice();
        if (typed.len > 0 and std.ascii.findIgnoreCase(name, typed) == null and std.ascii.findIgnoreCase(id, typed) == null) continue;
        shown += 1;
        const o = p.option(rows, id, id, std.mem.eql(u8, id, l.chosen.items), try p.press(Linking.choose, .{ l, id }));
        o.with(.{ .grow = 1 }).text(name);
    }
    if (l.list.heard and shown == 0) p.note(rows, "No games found.");
    // Fills what's left, so nothing moves as fewer are found
    rows.canvas(0, .none);

    const ends = d.row();
    if (g.game.optional() != null) ends.button("NONE OF THESE", .init(l, Linking.unlink));
    ends.gap();
    ends.button("CANCEL", .init(l, Linking.close));
    ends.with(.{ .tone = .main, .enabled = l.chosen.items.len > 0 }).button("USE THIS ONE", .init(l, Linking.use));
}
