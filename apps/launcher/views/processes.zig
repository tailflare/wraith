//! The process list, for attaching to one.

const std = @import("std");
const kit = @import("lib_ui");
const C = @import("shared_commands").Commands;
const Processes = @import("../model/Processes.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, ui: Ui.View) !void {
    const of = &p.m.processes;
    const found = try of.found(p.a);
    const count = found.likely.len + found.rest.len;
    const d = ui.with(.{ .width = 760, .spacing = 14 }).dialog(if (of.list.heard) try p.print("PROCESSES · {d} LIKELY · {d} TOTAL", .{ found.likely.len, count }) else .from("PROCESSES · LOOKING…"), .init(of, Processes.close));
    const find = d.row();
    find.with(.{ .grow = 1 }).field(.from("Search by title, exe or pid"), .from(of.find.items), try p.typed(Processes.setFind, .{of}), .none, .none);
    find.button(.from("REFRESH"), .init(of, Processes.load));

    const rows = d.with(.{ .spacing = 6 }).scroll(380);
    try group(p, rows, "LIKELY GAMES", found.likely);
    try group(p, rows, "OTHERS", found.rest);
    if (of.list.heard and count == 0) p.note(rows, if (of.find.items.len > 0) "No matches." else "No apps are running.");

    const ends = d.row();
    ends.toggle(.from("Show all processes"), of.all, .init(of, Processes.setAll));
    ends.gap();
    ends.button(.from("CANCEL"), .init(of, Processes.close));
    ends.with(.{ .tone = .main, .enabled = of.chosen != null }).button(.from(if (of.chosen != null and of.isIn(of.chosen.?)) "RELOAD" else "ATTACH"), .init(of, Processes.go));
}

const Rows = struct { p: Page, list: []const *const C.Process };

fn group(p: Page, ui: Ui.View, title: []const u8, list: []const *const C.Process) !void {
    if (list.len == 0) return;
    ui.with(.{ .size = .small, .tone = .quiet }).text(.from(title));
    const rows = try p.a.create(Rows);
    rows.* = .{ .p = p, .list = list };
    ui.with(.{ .key = .from(title) }).list(list.len, 62, .init(rows, row));
}

fn row(rows: *const Rows, ui: Ui.View, i: u64) void {
    one(rows.p, ui, rows.list[@intCast(i)]) catch {};
}

fn one(p: Page, ui: Ui.View, x: *const C.Process) !void {
    const of = &p.m.processes;
    const title = x.title.slice();
    const o = p.option(ui, "", x.path.slice(), of.chosen == x.pid, try p.press(Processes.choose, .{ of, x.pid }));
    const says = o.with(.{ .grow = 1, .spacing = 4 }).column();
    const names = says.row();
    names.text(if (title.len > 0) .from(title) else x.name);
    if (title.len > 0) names.with(.{ .size = .small, .tone = .quiet }).text(x.name);
    const tags = says.with(.{ .spacing = 6 }).row();
    if (of.isIn(x.pid)) tags.with(.{ .size = .small, .tone = .main }).tag(.from("ATTACHED"));
    try p.found(tags, .small, x.engine.get(), x.anticheat.slice());
    // As many as fit
    for (x.clues.slice()[0..@min(x.clues.slice().len, 4)]) |clue| tags.with(.{ .size = .small }).tag(try p.upper(clue.slice()));
    if (x.arch.get()) |arch| o.with(.{ .size = .small, .tone = .quiet }).text(.from(@tagName(arch)));
    o.with(.{ .size = .small, .tone = .quiet, .width = 50 }).text(try p.print("{d}", .{x.pid}));
}
