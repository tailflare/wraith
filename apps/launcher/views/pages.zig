//! The current page, and any question over it.

const kit = @import("lib_ui");
const Model = @import("../model/Model.zig");
const Picker = @import("lib_picker").Picker;
const Page = @import("Page.zig");
const about = @import("about.zig");
const account = @import("account.zig");
const anticheat = @import("anticheat.zig");
const blocked = @import("blocked.zig");
const develop = @import("develop.zig");
const exes = @import("exes.zig");
const game = @import("game.zig");
const library = @import("library.zig");
const linking = @import("linking.zig");
const plugins = @import("plugins.zig");
const processes = @import("processes.zig");
const repositories = @import("repositories.zig");
const running = @import("running.zig");
const settings = @import("settings.zig");
const working = @import("working.zig");

pub fn show(p: Page, ui: kit.Ui.View) !void {
    const m = p.m;
    if (m.daemon == null and !m.games.heard) return p.note(ui.with(.{ .padding = Page.edge }).column(), "Connecting...");
    // Each page has its own panel, so it remembers what's folded and typed
    const body = ui.with(.{ .key = if (m.screen == .game) .from(m.game_id.items) else .from(@tagName(m.screen)) }).column();
    try switch (m.screen) {
        .library => library.show(p, body),
        .running => running.show(p, body),
        .plugins => plugins.show(p, body),
        .develop => develop.show(p, body),
        .settings => settings.show(p, body),
        .about => about.show(p, body),
        .account => account.show(p, body),
        .game => game.show(p, body),
    };
    // Over any other question, which is asked again after
    if (m.picker) |picker| {
        picker.build(ui.with(.{ .key = .from("pick"), .width = 860, .spacing = 14 }).dialog(m.picker_title, .init(picker, Picker.cancel)));
        if (picker.answer != null) Model.bell.set();
        return;
    }
    if (m.processes.is_open) try processes.show(p, ui);
    if (m.linking.id.items.len > 0) try linking.show(p, ui);
    if (m.repositories.is_open) try repositories.show(p, ui);
    switch (m.play.asking) {
        .nothing => {},
        .anticheat => |*g| try anticheat.show(p, ui, g),
        .blocked => |*b| try blocked.show(p, ui, b),
        .exe => |*e| try exes.show(p, ui, e),
    }
    if (m.plugins.working()) |w| try working.show(p, ui, w);
}
