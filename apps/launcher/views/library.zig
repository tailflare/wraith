//! Every game installed, found as the player types, and the ones running now.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Link = @import("shared_link").Link;
const Library = @import("../model/Library.zig");
const Model = @import("../model/Model.zig");
const words = @import("../model/words.zig");
const Cover = @import("Cover.zig");
const Page = @import("Page.zig");
const colors = @import("colors.zig");

const Ui = kit.Ui;
const Str = kit.String;

pub fn show(p: Page, page: Ui.View) !void {
    const m = p.m;
    const games = m.games.items;
    var stores: std.hash_map.String(void) = .empty;
    for (games) |*g| try stores.put(p.a, g.store.slice(), {});

    const ui, const head = p.titled(page, "LIBRARY");
    head.tag(try p.print("{d} {s} · {d} {s}", .{ games.len, if (games.len == 1) "GAME" else "GAMES", stores.count(), if (stores.count() == 1) "STORE" else "STORES" }));
    head.gap();
    head.with(.{ .width = 188 }).search("Search games", m.library.find.items, try p.searched(Library.setFind, .{&m.library}));
    head.action("REFRESH", .init(m, Model.refresh));
    head.with(.{ .tone = .main }).button("+ ADD A GAME", .init(m, Model.addGame));

    const found = try m.library.matching(p.a);
    try filters(p, ui.with(.{ .spacing = 6 }).flow(), found);
    for (m.sessions.items) |*s| try banner(p, ui.with(.{ .key = .from(try p.print("{d}", .{s.pid})), .tone = .main }).card(), s);

    const shown = try m.library.picked(p.a, found);
    if (!m.games.heard) return p.note(ui, "Looking for games...");
    if (games.len == 0) return kit.parts.empty(ui, "No games found. You can add one by its exe.", .page, .color).button("ADD A GAME", .init(m, Model.addGame));
    if (shown.len == 0) return kit.parts.empty(ui, "No games match.", .page, .color).button("SHOW ALL", .init(&m.library, Library.showAll));
    const grid = ui.with(.{ .spacing = 16 }).grid(168);
    for (shown) |g| try card(p, grid, g);
}

fn filters(p: Page, ui: Ui.View, found: []const *const W.Install) !void {
    const l = &p.m.library;
    ui.with(.{ .size = .small, .on = !l.isPicky() }).button(try p.print("ALL {d}", .{p.m.games.items.len}), .init(l, Library.clear));
    ui.with(.{ .size = .small, .on = l.only_running }).button(try p.print("RUNNING {d}", .{p.m.sessions.items.len}), .init(l, Library.flipRunning));
    for ([_]*Library.Facet{ &l.store, &l.engine }, [_]*const Library.Facet{ &l.engine, &l.store }) |f, other| {
        const labels = try l.labelsOf(p.a, f);
        const options = try p.a.alloc(Str, labels.len);
        var picked: u32 = 0;
        for (labels, options, 0..) |one, *option, i| {
            // How many it would show with the other filters on
            var count: usize = 0;
            for (found) |g| count += @intFromBool(std.mem.eql(u8, f.of(g).id, one.id) and other.has(g));
            option.* = if (i == 0) .from(one.label) else .from(try p.print("{s} · {d}", .{ one.label, count }));
            if (std.mem.eql(u8, one.id, f.chosen.items)) picked = @intCast(i);
        }
        ui.with(.{ .size = .small, .on = picked != 0 }).choice("", options, picked, try p.picked(choose, .{ l, f, labels }));
    }
    ui.gap();
    const sorted = ui.with(.{ .spacing = 8 }).row();
    sorted.with(.{ .size = .small, .tone = .quiet }).text("SORT");
    sorted.with(.{ .size = .small }).choice("", &[_]Str{ .from("RECENT"), .from("NAME"), .from("STORE"), .from("ENGINE") }, @backingInt(p.m.prefs.saved.sort), .init(p.m, setSort));
}

fn choose(l: *Library, f: *Library.Facet, labels: []const Library.Label, at: u32) void {
    l.choose(f, labels[at].id);
}

fn setSort(m: *Model, at: u32) void {
    m.prefs.set(.sort, @fromBackingInt(@intCast(at)));
}

fn banner(p: Page, ui: Ui.View, s: *const Link.Session) !void {
    ui.press(try p.press(Model.open, .{ p.m, s.install.id.slice() }));
    const row = ui.with(.{ .spacing = 18 }).flow();
    row.with(.{ .tone = .main, .on = true }).tag("RUNNING");
    row.with(.{ .size = .small }).text(try p.print("> {s} · pid {d}", .{ std.fs.path.basenameWindows(s.exe.slice()), s.pid }));
    row.with(.{ .size = .small, .tone = .main }).text("● ATTACHED");
    row.with(.{ .size = .small, .tone = .quiet }).text(try p.print("{t} · runtime {s}", .{ s.arch, s.version.slice() }));
    row.gap();
    row.with(.{ .tone = .main }).text("OPEN →");
}

fn card(p: Page, grid: Ui.View, g: *const W.Install) !void {
    const m = p.m;
    const id = g.id.slice();
    const live = m.sessionOf(id) != null;
    const ui = grid.with(.{ .key = g.id, .spacing = 8 }).column();
    ui.press(try p.press(Model.open, .{ m, id }));
    const cover = try Cover.create(m.a, .{
        .cover = try m.covers.of(id, .tall),
        .name = words.nameOf(g),
        .palette = .of(id),
        .live = live,
        .guarded = g.anticheat.slice().len > 0,
        .starting = try .of(m, g),
    });
    ui.with(.{ .aspect = 3.0 / 4.0, .spill = 20 }).canvas(0, .owned(cover, Cover.draw, Cover.drop));
    const tags = ui.with(.{ .spacing = 6 }).flow();
    tags.with(.{ .size = .small, .tone = .main }).tag(try p.upper(Library.storeOf(g).label));
    if (g.engine.get()) |e| tags.with(.{ .size = .small, .tone = .second }).tag(try p.upper(e.label.slice()));
    for (g.anticheat.slice()) |one| tags.with(.{ .size = .small, .tone = .danger }).tag(try p.upper(one.label.slice()));
    const played = if (g.lastPlayed.get()) |at| try words.ago(p.a, at) else null;
    ui.with(.{ .size = .small, .tone = .quiet }).text(if (live) "running" else played orelse if (g.added) "added by hand" else "never played");
}
