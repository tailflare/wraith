//! The game's cameras, characters and other objects, as a tree. Copied a few times a second at most. The selection is Studio's own.

const std = @import("std");
const copied = @import("lib_memory").copied;
const Commands = @import("Commands.zig");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Cast = @This();

a: std.mem.Allocator,
api: W.Api,

/// Owned by Studio.
picker: W.Picker,

commands: *Commands,
panel: W.DockPanel,
search: lib_view.Text = .{},

/// Holds the copied entities, with when they were copied and their version.
arena: std.heap.ArenaAllocator,

all: []const W.EntityInfo = &.{},
taken: f64 = 0,
copies: ?u64 = null,

/// The group of each entity that has one, and the children of each in `all`, in order. Both in `arena`.
groups: std.hash_map.Auto(W.EntityId, Group) = .empty,

under: std.hash_map.Auto(W.EntityId, std.ArrayList(usize)) = .empty,

rows: std.ArrayList(Row) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,

/// Groups and entities that are open, by key.
opened: std.hash_map.Auto(u64, void) = .empty,

/// The picker `revision` it last expanded to, and the keys of the selected rows.
opened_to: ?u64 = null,

picks: std.ArrayList(u64) = .empty,

/// The parents of selected rows.
lit: std.ArrayList(u64) = .empty,

const Group = enum { cameras, characters, things };

const Row = union(enum) { group: Group, entity: *const W.EntityInfo };

const every = 0.25;

pub fn open(c: *Cast, a: std.mem.Allocator, api: W.Api, tool: W.Tool, picker: W.Picker, commands: *Commands) void {
    c.* = .{ .a = a, .api = api, .arena = .init(a), .picker = picker, .commands = commands, .panel = tool.add(.{ .key = .from("scene"), .title = .from("Scene"), .icon = .from("users") }, .init(c, build)) };
    for ([_]Group{ .cameras, .characters }) |g| c.opened.put(a, keyOf(g), {}) catch {};
}

pub fn close(c: *Cast) void {
    if (c.panel.table != null) c.panel.drop();
    c.search.deinit();
    c.rows.deinit(c.a);
    c.keys.deinit(c.a);
    c.shapes.deinit(c.a);
    c.opened.deinit(c.a);
    c.picks.deinit(c.a);
    c.lit.deinit(c.a);
    c.arena.deinit();
}

/// No entity has one as high.
fn keyOf(g: Group) u64 {
    return std.math.maxInt(u64) - @as(u64, @backingInt(g));
}

/// Each frame, before anything's built.
pub fn follow(c: *Cast) void {
    c.copy();
    if (c.picker.table == null or c.copies == null) return;
    const revision = c.picker.revision();
    if (c.opened_to == revision) return;
    c.openTo() catch return;
    c.opened_to = revision;
    c.arrange();
}

/// Expands everything above the selection.
fn openTo(c: *Cast) !void {
    for (c.picker.all().slice()) |pick| {
        var at = pick.entity;
        for (0..64) |_| {
            const one = for (c.all) |*x| {
                if (x.entity == at) break x;
            } else break;
            // A camera or character is at the top of its group
            const group = c.groupOf(at);
            if (group != .things or one.parent == W.game_entity or one.parent == at) {
                try c.opened.put(c.a, keyOf(group), {});
                break;
            }
            at = one.parent;
            try c.opened.put(c.a, @backingInt(at), {});
        }
    }
}

fn copy(c: *Cast) void {
    const at = c.api.time().real();
    if (c.copies != null and at - c.taken < every) return;
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const generation = v.generation();
    if (c.copies == generation) return;
    c.taken = at;
    c.take(v) catch {
        c.copies = null;
        return;
    };
    c.copies = generation;
    c.arrange();
}

fn take(c: *Cast, v: W.SceneView) !void {
    c.all = &.{};
    c.cut(0);
    c.groups = .empty;
    c.under = .empty;
    _ = c.arena.reset(.retain_capacity);
    const a = c.arena.allocator();
    c.all = (try copied(a, v.entities())).slice();
    for ([_]Group{ .cameras, .characters }, [_][]const u8{ "Wraith.Camera", "Wraith.Character" }) |g, name| {
        for (v.having(.from(name)).slice()) |one| try c.groups.put(a, one, g);
    }
    // Bones that are entities aren't shown, but what's on them is, under what they're on
    var bones: std.hash_map.Auto(W.EntityId, void) = .empty;
    const scene = c.api.scene();
    for (v.having(.from("Wraith.Skeleton")).slice()) |one| if (scene.components(W.Skeleton).read(v, one)) |s| for (s.bones.slice()) |b| if (b.entity.get()) |e| try bones.put(a, e, {});
    var parents: std.hash_map.Auto(W.EntityId, W.EntityId) = .empty;
    if (bones.count() > 0) for (c.all) |*one| try parents.put(a, one.entity, one.parent);
    for (c.all, 0..) |*one, i| if (one.parent != one.entity and !bones.contains(one.entity)) {
        var up = one.parent;
        while (bones.contains(up)) {
            const next = parents.get(up) orelse break;
            if (next == up) break;
            up = next;
        }
        const in = try c.under.getOrPut(a, up);
        if (!in.found_existing) in.value_ptr.* = .empty;
        try in.value_ptr.append(a, i);
    };
}

fn arrange(c: *Cast) void {
    c.put() catch c.cut(0);
    if (c.panel.table != null) c.panel.changed();
}

fn put(c: *Cast) !void {
    c.cut(0);
    const top = c.under.get(W.game_entity) orelse return;
    for (std.enums.values(Group)) |g| {
        const first = c.rows.items.len;
        const is_open = c.isSearching() or c.opened.contains(keyOf(g));
        try c.add(.{ .group = g }, keyOf(g), .{ .folds = !c.isSearching(), .open = is_open });
        var any = false;
        // Cameras and characters wherever they are, and things from the top
        if (g == .things) {
            for (top.items) |i| if (c.groupOf(c.all[i].entity) == g) {
                any = true;
                if (is_open) try c.entity(i, 1);
            };
        } else for (c.all, 0..) |*one, i| if (one.entity != W.game_entity and c.groupOf(one.entity) == g) {
            any = true;
            if (is_open) try c.entity(i, 1);
        };
        if (!any or (c.isSearching() and c.rows.items.len == first + 1)) c.cut(first);
    }
}

fn add(c: *Cast, row_: Row, key: u64, shape: Ui.Shape) !void {
    try c.rows.append(c.a, row_);
    try c.keys.append(c.a, key);
    try c.shapes.append(c.a, shape);
}

fn cut(c: *Cast, n: usize) void {
    c.rows.items.len = n;
    c.keys.items.len = n;
    c.shapes.items.len = n;
}

/// Adds one, then its children but cameras and characters, which are in their groups. While searching, only if any of them match.
fn entity(c: *Cast, i: usize, depth: u32) !void {
    const one = &c.all[i];
    const key = @backingInt(one.entity);
    const first = c.rows.items.len;
    const in = c.under.get(one.entity);
    const is_open = c.isSearching() or c.opened.contains(key);
    try c.add(.{ .entity = one }, key, .{ .depth = depth, .folds = in != null and !c.isSearching(), .open = is_open });
    if (is_open) if (in) |all| for (all.items) |x| if (c.groupOf(c.all[x].entity) == .things) try c.entity(x, depth + 1);
    if (c.isSearching() and c.rows.items.len == first + 1 and !c.matches(one)) c.cut(first);
}

/// What to call them all, in `a`.
pub fn titleOf(c: *const Cast, a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const u8 {
    if (picks.len == 0) return "";
    var bones: usize = 0;
    for (picks) |pick| bones += @intFromBool(pick.part.get() != null);
    const others = picks.len - bones;
    const rest = if (others == 0) "" else if (others == 1) one: {
        for (picks) |pick| if (pick.part.get() == null) break :one try c.nameOf(a, pick);
        unreachable;
    } else many: {
        var group: ?Group = null;
        const what = for (picks) |pick| {
            if (pick.part.get() != null) continue;
            const in = c.groupOf(pick.entity);
            if (group) |was| if (was != in) break if (bones > 0) "others" else "picked";
            group = in;
        } else switch (group.?) {
            .cameras => "cameras",
            .characters => "characters",
            .things => "things",
        };
        break :many try std.fmt.allocPrint(a, "{d} {s}", .{ others, what });
    };
    if (bones == 0) return rest;
    const first = if (bones == 1 and others == 0) return c.nameOf(a, picks[0]) else if (bones == 1) "1 bone" else try std.fmt.allocPrint(a, "{d} bones", .{bones});
    return if (others == 0) first else std.fmt.allocPrint(a, "{s} and {s}", .{ first, rest });
}

/// What kind of thing it is, or whose bones are selected, in `a`. Never empty, so the layout doesn't jump.
pub fn kindOf(c: *const Cast, a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const u8 {
    if (picks.len == 0) return "Nothing";
    const is_bones = for (picks) |pick| {
        if (pick.part.get() == null or pick.entity != picks[0].entity) break false;
    } else true;
    if (is_bones) return std.fmt.allocPrint(a, "{s} of {s}", .{ if (picks.len == 1) "Bone" else "Bones", try c.nameOf(a, .{ .entity = picks[0].entity }) });
    if (picks.len > 1) return "Selected";
    return switch (c.groupOf(picks[0].entity)) {
        .cameras => "Camera",
        .characters => "Character",
        .things => "Thing",
    };
}

fn nameOf(c: *const Cast, a: std.mem.Allocator, pick: W.Pick) error{OutOfMemory}![]const u8 {
    if (pick.part.get()) |id| {
        const scene = c.api.scene();
        const view = scene.view();
        if (view.table == null) return "";
        defer view.drop();
        const bones = pose.bonesOf(scene, view, pick.entity);
        return if (pose.indexOf(bones, id)) |i| a.dupe(u8, bones[i].name.slice()) else "";
    }
    for (c.all) |*one| if (one.entity == pick.entity) return a.dupe(u8, one.name.slice());
    return "";
}

fn groupOf(c: *const Cast, entity_: W.EntityId) Group {
    return c.groups.get(entity_) orelse .things;
}

fn isSearching(c: *const Cast) bool {
    return c.search.get().len > 0;
}

fn matches(c: *const Cast, one: *const W.EntityInfo) bool {
    return std.ascii.findIgnoreCase(one.name.slice(), c.search.get()) != null;
}

fn build(c: *Cast, ui_: Ui.View) void {
    c.commands.put(ui_);
    const ui = ui_.with(.{ .spacing = 0 }).column();
    ui.toolbar().with(.{ .grow = 1 }).search(.from("Search"), .from(c.search.get()), .init(c, setSearch));
    const t = ui.with(.{ .size = .small }).tableOf(.from(&[_]Ui.Column{.{ .sorts = false }}), .from(@as([]const u64, c.keys.items)), .init(c, row));
    if (c.copies != null) t.empty(.from(if (c.isSearching()) "No matches." else "No plugin supports this game's scene."));
    t.tree(.from(@as([]const Ui.Shape, c.shapes.items)));
    t.picks(.from(c.picksNow()));
    t.lit(.from(c.litNow()));
    t.picked(.init(c, setPicks));
    t.opened(.init(c, fold));
    t.folded(.init(c, setFolded));
}

fn row(c: *Cast, ui: Ui.View, i: u64) void {
    if (i >= c.rows.items.len) return;
    switch (c.rows.items[@intCast(i)]) {
        .group => |g| ui.with(.{ .tone = .quiet, .icon = .from(switch (g) {
            .cameras => "video",
            .characters => "person-standing",
            .things => "box",
        }) }).text(.from(switch (g) {
            .cameras => "Cameras",
            .characters => "Characters",
            .things => "Things",
        })),
        .entity => |one| ui.with(.{ .tone = if (c.isSearching() and !c.matches(one)) .quiet else .plain }).text(one.name),
    }
}

fn setSearch(c: *Cast, to: skry.String) void {
    c.search.set(c.a, to.slice()) catch return;
    c.arrange();
}

/// Every entity with part of it selected, once each. Valid until the next call.
fn picksNow(c: *Cast) []const u64 {
    c.picks.clearRetainingCapacity();
    if (c.picker.table != null) for (c.picker.all().slice()) |pick| {
        const key = @backingInt(pick.entity);
        if (std.mem.findScalar(u64, c.picks.items, key) == null) c.picks.append(c.a, key) catch break;
    };
    return c.picks.items;
}

/// Every parent of `picks`. Valid until the next call.
fn litNow(c: *Cast) []const u64 {
    c.lit.clearRetainingCapacity();
    for (c.picks.items) |key| {
        var at = key;
        for (0..64) |_| {
            const one = for (c.all) |*x| {
                if (@backingInt(x.entity) == at) break x;
            } else break;
            if (c.groupOf(one.entity) != .things or one.parent == W.game_entity or one.parent == one.entity) break;
            at = @backingInt(one.parent);
            if (std.mem.findScalar(u64, c.lit.items, at) == null) c.lit.append(c.a, at) catch break;
        }
    }
    return c.lit.items;
}

/// With several, those selected by their bones stay that way.
fn setPicks(c: *Cast, keys: skry.ConstSlice(u64)) void {
    if (c.picker.table == null) return;
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(c.a);
    if (keys.len > 1) for (c.picker.all().slice()) |pick| {
        if (std.mem.findScalar(u64, keys.slice(), @backingInt(pick.entity)) != null) picks.append(c.a, pick) catch return;
    };
    const had = picks.items.len;
    for (keys.slice()) |key| {
        const i = std.mem.findScalar(u64, c.keys.items, key) orelse continue;
        switch (c.rows.items[i]) {
            .entity => |one| {
                const is_in = for (picks.items[0..had]) |pick| {
                    if (pick.entity == one.entity) break true;
                } else false;
                if (!is_in) picks.append(c.a, .{ .entity = one.entity }) catch return;
            },
            .group => {},
        }
    }
    c.picker.set(.from(@as([]const W.Pick, picks.items)));
}

fn fold(c: *Cast, key: u64) void {
    c.setFolded(key, !c.opened.contains(key));
}

fn setFolded(c: *Cast, key: u64, open_: bool) void {
    if (open_) c.opened.put(c.a, key, {}) catch return else _ = c.opened.remove(key);
    c.arrange();
}
