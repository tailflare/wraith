//! The menu after the game's name in the status bar, with which game of each family this is. Found by exe, or chosen by the player.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;

const Families = @This();

/// Picked for none of them.
const none = -1;

api: W.Api,

/// The value of `targets.changes` this is from.
at: ?u32 = null,

arena: std.heap.ArenaAllocator,
all: []One = &.{},

const Choice = struct { value: i64, label: []const u8 };

const One = struct {
    name: []const u8,

    /// In order. If there's an override but nothing detected, `none` is last, to undo it.
    choices: []const Choice,
    now: ?i64,
    found: ?i64,
};

pub fn init(a: std.mem.Allocator, api: W.Api) Families {
    return .{ .api = api, .arena = .init(a) };
}

pub fn deinit(f: *Families) void {
    f.arena.deinit();
}

fn read(f: *Families) !void {
    const now = f.api.targets().changes();
    if (f.at == now) return;
    f.all = &.{};
    _ = f.arena.reset(.retain_capacity);
    const a = f.arena.allocator();
    const sets = f.api.targets().sets();
    var all: std.ArrayList(One) = try .initCapacity(a, sets.len);
    for (sets) |s| {
        // There's nothing to pick
        if (s.tags.len == 1 and s.found.optional() != null) continue;
        const current = nth(s.tags.slice(), s.current);
        const found = nth(s.tags.slice(), s.found);
        var choices: std.ArrayList(Choice) = try .initCapacity(a, s.tags.len + 1);
        for (s.tags.slice(), 0..) |x, i| choices.appendAssumeCapacity(.{ .value = @intCast(i), .label = try a.dupe(u8, x.slice()) });
        if (current != null and found == null) choices.appendAssumeCapacity(.{ .value = none, .label = "None" });
        all.appendAssumeCapacity(.{ .name = try a.dupe(u8, s.name.slice()), .choices = choices.items, .now = current, .found = found });
    }
    f.all = all.items;
    f.at = now;
}

fn nth(tags: []const skry.String, tag: skry.String) ?i64 {
    const is = tag.optional() orelse return null;
    for (tags, 0..) |x, i| if (std.mem.eql(u8, x.slice(), is)) return @intCast(i);
    return null;
}

/// Adds its menu, named after what's picked, if there's any to pick. Handlers are in `a`.
pub fn build(f: *Families, a: std.mem.Allocator, ui: Ui.View) !void {
    try f.read();
    if (f.all.len == 0) return;
    const known = for (f.all) |one| {
        if (one.now == null) break false;
    } else true;
    const menu = ui.with(.{ .key = .from("families"), .icon = .from("chevron-down"), .tone = if (known) .quiet else .warning, .tip = .from(if (known) "Which game this is" else "Pick which game this is") }).menu(try f.said(a));
    for (f.all) |*one| {
        menu.line();
        menu.heading(one.name);
        for (one.choices) |x| menu.with(.{ .key = .from(try std.fmt.allocPrint(a, "{s} {d}", .{ one.name, x.value })), .on = one.now == x.value }).command(x.label, &.{}, try lib_view.handlers.press(a, pick, .{ f, one.name, x.value }));
    }
}

/// Each family's pick, in `a`.
fn said(f: *const Families, a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (f.all) |*one| {
        const label = for (one.choices) |x| {
            if (one.now == x.value) break x.label;
        } else "Not known";
        if (out.items.len > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, label);
    }
    return out.items;
}

fn pick(f: *Families, name: []const u8, value: i64) void {
    const one = for (f.all) |*x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else return;
    const t = f.api.targets();
    // The detected one needs no override
    if (value == none or value == one.found) return t.pick(one.name, null);
    for (one.choices) |x| if (value >= 0 and x.value == value) return t.pick(one.name, x.label);
}
