//! Panels docked, as in a workbench.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const kit = @import("lib_ui");
const tree = @import("tree.zig");
const Dock = kit.Dock;
const Widgets = kit.Widgets;
const Table = kit.Table;
const Rect = kit.paint.Rect;

var d: Dock = undefined;
var state: Table.State = undefined;
var filter: Widgets.Text = .{};
var keep: bool = true;
var source: usize = 0;

var pages = [_]Dock.Page{
    .{ .id = "claims", .title = "Claims", .draw = .{ .ctx = undefined, .func = claims }, .tools = .{ .ctx = undefined, .func = tools }, .commands = .{ .ctx = undefined, .func = commands }, .count = rows.len },
    .{ .id = "names", .title = "Names", .draw = .{ .ctx = undefined, .func = nothing }, .count = 2118 },
    .{ .id = "tree", .title = "Tree", .draw = .{ .ctx = undefined, .func = tree.draw } },
    .{ .id = "environment", .title = "Environment", .draw = .{ .ctx = undefined, .func = environment } },
    .{ .id = "log", .title = "Log", .draw = .{ .ctx = undefined, .func = nothing } },
};

const plan: Dock.Plan = .{ .across = .{
    .part = 0.65,
    .first = &.{ .down = .{ .part = 0.6, .first = &.{ .tabs = &.{ "claims", "names" } }, .second = &.{ .tabs = &.{"log"} } } },
    .second = &.{ .tabs = &.{ "tree", "environment" } },
} };

const Row = struct { where: []const u8, what: []const u8, whose: []const u8, size: u32 };

const kinds = [_]Row{
    .{ .where = "Car.integrate", .what = "hook", .whose = "Drift Trainer", .size = 11 },
    .{ .where = "Car.integrate+2B", .what = "patch", .whose = "Top speed", .size = 6 },
    .{ .where = "1F490000", .what = "code", .whose = "Wraith", .size = 4096 },
    .{ .where = "1F4C0000", .what = "memory", .whose = "laps", .size = 4096 },
    .{ .where = "ntdll.dll+9F2C0", .what = "outside", .whose = "not ours", .size = 5 },
};

/// More than fits.
const rows = more: {
    var all: [30]Row = undefined;
    for (&all, 0..) |*r, i| r.* = kinds[i % kinds.len];
    break :more all;
};

const columns = [_]Table.Column{ .{ .title = "Where", .part = 40 }, .{ .title = "What", .part = 18 }, .{ .title = "Whose", .part = 26 }, .{ .title = "Size", .part = 16, .right = true, .down = true } };

pub fn open(a: std.mem.Allocator) !void {
    d = .init(a);
    state = .init(a, .{ .column = 3, .down = true });
    tree.init(a);
    var all: [pages.len]*Dock.Page = undefined;
    for (&pages, &all) |*p, *to| to.* = p;
    try d.set(&plan, &all);
    try d.open(&pages[0]);
}

pub fn close() void {
    d.deinit();
    filter.deinit();
    state.deinit();
    tree.deinit();
}

pub fn draw(w: *Widgets, all: Rect) void {
    w.p.fill(all, w.theme.colors.bg);
    d.draw(w, all.inset(Dock.gap));
}

fn nothing(_: *anyopaque, _: *Widgets, _: Rect, _: bool) void {}

fn claims(_: *anyopaque, w: *Widgets, r: Rect, _: bool) void {
    const t = &w.theme.colors;
    var bar: kit.Tools = .along(w, r);
    _ = bar.button("Continue", .{ .icon = kit.icon.named("play"), .kind = .main });
    _ = bar.button("Address", .{ .icon = kit.icon.named("plus") });
    _ = bar.button("Restore", .{ .enabled = false });
    _ = bar.pick("source", 96, &.{ "Live", "Snapshot", "From disk" }, &source);
    bar.end();
    _ = bar.button("Remove", .{ .icon = kit.icon.named("x"), .bare = true });
    bar.note(t.dim, "saved in the project");

    var order: [rows.len]usize = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    state.arrange(usize, &order, {}, compare);
    var keys: [rows.len]u64 = undefined;
    for (&keys, order) |*k, i| k.* = i;
    var table: Table = .open(w, "claims", .{ .x = r.x, .y = r.y + kit.Tools.along_h, .w = r.w, .h = r.h - kit.Tools.along_h }, &columns, &state, &keys, .{ .size = .small });
    defer table.close();
    while (table.next()) |i| {
        const row = rows[order[i]];
        var buf: [26]u8 = undefined;
        table.cell(t.text, row.where);
        table.cell(t.soft, row.what);
        table.cell(t.soft, row.whose);
        table.cell(t.accentLight, @import("lib_view").numbers.commas(&buf, row.size));
    }
}

fn compare(_: void, column: usize, a: usize, b: usize) std.math.Order {
    return switch (column) {
        0 => std.mem.order(u8, rows[a].where, rows[b].where),
        1 => std.mem.order(u8, rows[a].what, rows[b].what),
        2 => std.mem.order(u8, rows[a].whose, rows[b].whose),
        else => std.math.order(rows[a].size, rows[b].size),
    };
}

fn tools(_: *anyopaque, t: *kit.Tools) void {
    _ = t.search("##filter", 90, &filter);
    _ = t.tick("Keep timing", &keep, "Times calls while this is off screen too");
}

fn commands(_: *anyopaque, m: *kit.Menu) void {
    _ = m.command(.{ .label = "Show in disassembly", .keys = fixed("Ctrl+D") });
    _ = m.command(.{ .label = "Breakpoint", .keys = fixed("F9"), .on = true });
    _ = m.command(.{ .label = "Restore original", .keys = fixed("Ctrl+Backspace"), .enabled = false });
    m.line();
    _ = m.command(.{ .label = "Remove", .keys = fixed("Delete"), .danger = true });
}

fn environment(_: *anyopaque, w: *Widgets, r: Rect, _: bool) void {
    const t = &w.theme.colors;
    var v: kit.Values = .{ .w = w, .r = .{ .x = r.x + 10, .y = r.y + 6, .w = r.w - 20, .h = r.h }, .names = 92 };
    v.add("Wraith", t.soft, "0.1.0, debug");
    v.add("Process", t.soft, "harbournights.exe, x64");
    v.add("Device", t.accentLight, "D3D11, flip model");
    var more = kit.Tools.titled(w, .{ .x = r.x, .y = v.r.y + 8, .w = r.w, .h = 24 }, "At the cursor");
    more.end();
    more.note(t.dim, "4 bytes");
}
