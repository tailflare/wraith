//! The game picker on the right of the title bar, for each family of games. Found by exe, or chosen by the player.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;

const Families = @This();

/// Picked for none of them, and while it isn't known which.
const none = -1;
const unknown = -2;

api: W.Api,

/// The value of `targets.changes` this is from.
at: ?u32 = null,
arena: std.heap.ArenaAllocator,
all: []One = &.{},

const One = struct {
    name: []const u8,

    /// In order. If there's an override but nothing detected, `none` is last, to undo it.
    choices: []const Ui.Choice,
    now: i64,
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
    const sets = f.api.targets().sets().slice();
    var all: std.ArrayList(One) = try .initCapacity(a, sets.len);
    for (sets) |s| {
        // There's nothing to pick
        if (s.tags.len == 1 and s.found.optional() != null) continue;
        const current = nth(s.tags.slice(), s.current);
        const found = nth(s.tags.slice(), s.found);
        var choices: std.ArrayList(Ui.Choice) = try .initCapacity(a, s.tags.len + 1);
        for (s.tags.slice(), 0..) |x, i| choices.appendAssumeCapacity(.{ .value = @intCast(i), .label = .from(try a.dupe(u8, x.slice())) });
        if (current == null) choices.appendAssumeCapacity(.{ .value = unknown, .label = .from("Select a game") }) else if (found == null) choices.appendAssumeCapacity(.{ .value = none, .label = .from("None") });
        all.appendAssumeCapacity(.{ .name = try a.dupe(u8, s.name.slice()), .choices = choices.items, .now = current orelse unknown, .found = found });
    }
    f.all = all.items;
    f.at = now;
}

fn nth(tags: []const skry.String, tag: skry.String) ?i64 {
    const is = tag.optional() orelse return null;
    for (tags, 0..) |x, i| if (std.mem.eql(u8, x.slice(), is)) return @intCast(i);
    return null;
}

/// Adds them with their actions, in `a`.
pub fn build(f: *Families, a: std.mem.Allocator, ui: Ui.View) !void {
    try f.read();
    for (f.all) |*one| ui.with(.{ .key = .from(one.name), .on = one.now == unknown, .tip = .from("Which game this is") }).pick(.from(one.name), .from(one.choices), one.now, try lib_view.handlers.found(a, pick, .{ f, one.name }));
}

fn pick(f: *Families, name: []const u8, value: i64) void {
    const one = for (f.all) |*x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else return;
    const t = f.api.targets();
    // The detected one needs no override
    if (value == none or value == one.found) return t.pick(.from(one.name), .from(null));
    for (one.choices) |x| if (value >= 0 and x.value == value) return t.pick(.from(one.name), x.label);
}
