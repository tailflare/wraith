//! Groups in a tree that can be folded, selected and reordered, in either size.

const std = @import("std");
const kit = @import("lib_ui");
const Table = kit.Table;
const Widgets = kit.Widgets;
const Rect = kit.paint.Rect;

const Item = struct { name: []const u8, value: []const u8 = "", depth: u32 = 0, group: bool = false, open: bool = true };

const Place = struct { at: usize, depth: u32 };

/// In the order they're shown, each group's after it.
var items = [_]Item{
    .{ .name = "Player", .group = true },
    .{ .name = "Health", .value = "87 / 100", .depth = 1 },
    .{ .name = "Gold", .value = "1,204", .depth = 1 },
    .{ .name = "Position", .depth = 1, .group = true, .open = false },
    .{ .name = "X", .value = "102.4", .depth = 2 },
    .{ .name = "Y", .value = "18.0", .depth = 2 },
    .{ .name = "Z", .value = "-44.1", .depth = 2 },
    .{ .name = "Enemies", .group = true },
    .{ .name = "Count", .value = "12", .depth = 1 },
    .{ .name = "Spawn rate", .value = "0.5", .depth = 1 },
    .{ .name = "Frame time", .value = "6.9 ms" },
    .{ .name = "Seed", .value = "0x9E3779B9" },
};

const columns = [_]Table.Column{ .{ .title = "Name", .part = 0.6, .sorts = false }, .{ .title = "Value", .part = 0.4, .sorts = false } };
var state: Table.State = undefined;
var size: usize = 0;

pub fn init(a: std.mem.Allocator) void {
    state = .init(a, null);
}

pub fn deinit() void {
    state.deinit();
}

pub fn draw(_: *anyopaque, w: *Widgets, r: Rect, _: bool) void {
    const t = &w.theme.colors;
    var bar: kit.Tools = .along(w, r);
    _ = bar.pick("size", 96, &.{ "Small", "Normal" }, &size);
    bar.note(t.dim, "Drag rows to move them");

    var shown: [items.len]usize = undefined;
    var keys: [items.len]u64 = undefined;
    var shapes: [items.len]Table.Shape = undefined;
    var n: usize = 0;
    var closed: ?u32 = null;
    for (&items, 0..) |*x, i| {
        if (closed) |d| if (x.depth > d) continue;
        closed = if (x.group and !x.open) x.depth else null;
        shown[n] = i;
        keys[n] = std.hash.Wyhash.hash(0, x.name);
        shapes[n] = .{ .depth = x.depth, .folds = x.group, .open = x.open, .takes = x.group };
        n += 1;
    }
    var table: Table = .open(w, "tree", .{ .x = r.x, .y = r.y + kit.Tools.along_h, .w = r.w, .h = r.h - kit.Tools.along_h }, &columns, &state, keys[0..n], .{ .size = if (size == 0) .small else .normal, .shapes = shapes[0..n], .drags = .anywhere });
    while (table.next()) |i| {
        const x = items[shown[i]];
        table.cell(if (x.group) t.accentLight else t.text, x.name);
        table.cell(t.soft, x.value);
    }
    table.close();
    if (table.toggled) |i| items[shown[i]].open = !items[shown[i]].open;
    if (table.dropped) |d| move(placeOf(shown[d.row], d.place));
}

fn end(i: usize) usize {
    var at = i + 1;
    while (at < items.len and items[at].depth > items[i].depth) at += 1;
    return at;
}

fn placeOf(i: usize, place: Table.Place) Place {
    return switch (place) {
        .before => .{ .at = i, .depth = items[i].depth },
        .after => .{ .at = end(i), .depth = items[i].depth },
        .into => .{ .at = end(i), .depth = items[i].depth + 1 },
    };
}

/// Moves the selected rows and their contents to `to`.
fn move(to: Place) void {
    var out: [items.len]Item = undefined;
    var moved: [items.len]Item = undefined;
    var before: usize = 0;
    var taken: usize = 0;
    var rest: usize = 0;
    var i: usize = 0;
    while (i < items.len) {
        const past = end(i);
        if (!state.picks.has(std.hash.Wyhash.hash(0, items[i].name))) {
            out[rest] = items[i];
            rest += 1;
            if (i < to.at) before = rest;
            i += 1;
            continue;
        }
        const from = items[i].depth;
        while (i < past) : (i += 1) {
            moved[taken] = items[i];
            moved[taken].depth = items[i].depth - from + to.depth;
            taken += 1;
        }
    }
    @memcpy(items[0..before], out[0..before]);
    @memcpy(items[before..][0..taken], moved[0..taken]);
    @memcpy(items[before + taken ..], out[before..rest]);
}
