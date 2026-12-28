//! Where plugins come from, to add to and remove from.

const kit = @import("lib_ui");
const C = @import("shared_commands").Commands;
const Repositories = @import("../model/Repositories.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, ui: Ui.View) !void {
    const of = &p.m.repositories;
    const d = ui.with(.{ .width = 700, .spacing = 14 }).dialog("REPOSITORIES", .init(of, Repositories.close));
    p.note(d, "Where your plugins come from. Only add ones you trust, as plugins can do anything on your PC.");
    if (!of.list.heard) p.note(d, "Loading...");
    const rows = d.with(.{ .spacing = 8 }).column();
    for (of.list.items) |*one| try row(p, rows, one);

    const add = d.row();
    add.with(.{ .grow = 1 }).field("https://example.com/plugins", of.typed.items, try p.typed(Repositories.setTyped, .{of}), .init(of, Repositories.entered), .none);
    add.with(.{ .enabled = !of.adding }).button("FOLDER...", .init(of, Repositories.addFolder));
    add.with(.{ .tone = .main, .enabled = !of.adding and of.typed.items.len > 0 }).button(if (of.adding) "ADDING..." else "ADD", .init(of, Repositories.addTyped));
}

fn row(p: Page, ui: Ui.View, one: *const C.Repository) !void {
    const c = ui.with(.{ .key = one.address, .spacing = 6 }).card();
    const top = c.with(.{ .spacing = 10 }).row();
    top.with(.{ .grow = 1 }).text(one.address.slice());
    if (one.builtin) top.with(.{ .size = .small, .tone = .second }).tag("BUILT-IN");
    if (!one.isSigned) top.with(.{ .size = .small, .tip = .from("Nothing proves its plugins are from who made it") }).tag("NOT SIGNED");
    top.with(.{ .size = .small, .tone = .quiet }).text(try p.print("{d} {s}", .{ one.plugins, if (one.plugins == 1) "plugin" else "plugins" }));
    if (!one.builtin) top.with(.{ .tone = .danger, .icon = .from("trash"), .tip = .from("Remove. Plugins from it stay, but aren't updated") }).button("", try p.press(Repositories.remove, .{ &p.m.repositories, try p.a.dupe(u8, one.address.slice()) }));
    if (one.problem.optional()) |why| c.with(.{ .tone = .danger }).text(why);
}
