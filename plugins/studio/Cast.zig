//! The game's cameras, characters and other objects, as a tree. Copied a few times a second at most. The selection is Studio's own.

const std = @import("std");
const copied = @import("lib_memory").copied;
const Commands = @import("Commands.zig");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Studio = @import("wraith_studio").Wraith.Studio;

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

/// Where each is in `all`, in `arena`.
places: std.hash_map.Auto(W.EntityId, usize) = .empty,

/// Cameras added by Wraith, in `arena`.
added: std.hash_map.Auto(W.EntityId, void) = .empty,

seen: Seen = .{},
listed: Studio.Listed = .{},

/// How many cameras aren't listed as they're unused.
unused: usize = 0,

rows: lib_view.Tree(Row),

/// Groups and entities that are open, by key.
opened: std.hash_map.Auto(u64, void) = .empty,

/// The picker `changes` it last expanded to, and the keys of the selected rows.
opened_to: ?u64 = null,

picks: std.ArrayList(u64) = .empty,

/// The parents of selected rows.
lit: std.ArrayList(u64) = .empty,

const Group = enum { cameras, characters, things };

const Row = union(enum) { group: Group, entity: *const W.EntityInfo };

const every = 0.25;

/// The game's camera, the one it's drawn from, and the one Studio shows.
const Seen = struct { game: ?W.EntityId = null, shown: ?W.EntityId = null, studio: ?W.EntityId = null };

pub fn open(c: *Cast, a: std.mem.Allocator, api: W.Api, tool: W.Tool, picker: W.Picker, commands: *Commands) void {
    c.* = .{ .a = a, .api = api, .arena = .init(a), .rows = .init(a), .picker = picker, .commands = commands, .panel = tool.add(.{ .key = .from("scene"), .title = .from("Scene"), .icon = .from("users") }, .init(c, build)) };
    c.listed = api.settings().of(Studio.Listed).get();
    for ([_]Group{ .cameras, .characters }) |g| c.opened.put(a, keyOf(g), {}) catch {};
}

pub fn close(c: *Cast) void {
    c.panel.drop();
    c.search.deinit();
    c.rows.deinit();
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
    const picked = c.picker.changes();
    if (c.opened_to == picked) return;
    c.openTo() catch return;
    c.opened_to = picked;
    c.arrange();
}

/// Expands everything above the selection.
fn openTo(c: *Cast) !void {
    for (c.picker.all()) |pick| {
        var at = pick.entity;
        for (0..64) |_| {
            const one = c.infoOf(at) orelse break;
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
    const now = v.changes();
    c.taken = at;
    var seen = seenIn(c.api.scene(), v);
    seen.studio = c.commands.camera.mover.pictured();
    if (c.copies == now) {
        if (std.meta.eql(seen, c.seen)) return;
        c.seen = seen;
        return c.arrange();
    }
    c.seen = seen;
    c.take(v) catch {
        c.copies = null;
        return;
    };
    c.copies = now;
    c.arrange();
}

fn seenIn(scene: W.Scene, v: W.SceneView) Seen {
    const game = if (scene.components(W.ActiveCamera).read(v, W.game_entity)) |x| x.camera else null;
    const shown = if (scene.components(W.ActiveCameraOverride).read(v, W.game_entity)) |x| x.camera else return .{ .game = game, .shown = game };
    return .{ .game = game, .shown = if (v.exists(shown)) shown else game };
}

fn take(c: *Cast, v: W.SceneView) !void {
    c.all = &.{};
    c.rows.cut(0);
    c.groups = .empty;
    c.under = .empty;
    c.places = .empty;
    c.added = .empty;
    _ = c.arena.reset(.retain_capacity);
    const a = c.arena.allocator();
    c.all = (try copied(a, v.entities()));
    for (c.all, 0..) |*one, i| try c.places.put(a, one.entity, i);
    for (v.having(W.AddedCamera)) |one| try c.added.put(a, one, {});
    inline for ([_]Group{ .cameras, .characters }, .{ W.Camera, W.Character }) |g, T| {
        for (v.having(T)) |one| try c.groups.put(a, one, g);
    }
    // Bones that are entities aren't shown, but what's on them is, under what they're on
    var bones: std.hash_map.Auto(W.EntityId, void) = .empty;
    const scene = c.api.scene();
    for (v.having(W.Skeleton)) |one| if (scene.components(W.Skeleton).read(v, one)) |s| for (s.bones.slice()) |b| if (b.entity.get()) |e| try bones.put(a, e, {});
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
    c.put() catch c.rows.cut(0);
    if (c.panel.table != null) c.panel.changed();
}

fn put(c: *Cast) !void {
    c.rows.cut(0);
    c.unused = 0;
    const top = c.under.get(W.game_entity) orelse return;
    for (std.enums.values(Group)) |g| {
        if (!c.lists(g)) continue;
        const first = c.rows.len();
        const is_open = c.isSearching() or c.opened.contains(keyOf(g));
        try c.rows.add(.{ .group = g }, keyOf(g), .{ .folds = !c.isSearching(), .open = is_open });
        var any = false;
        // Cameras and characters wherever they are, and things from the top
        if (g == .things) {
            for (top.items) |i| if (c.groupOf(c.all[i].entity) == g) {
                any = true;
                if (is_open) try c.entity(i, 1);
            };
        } else {
            // The game's camera and the shown one come first
            const second = if (c.seen.shown == c.seen.game) null else c.seen.shown;
            const firsts: [2]?W.EntityId = if (g == .cameras) .{ c.seen.game, second } else @splat(null);
            for (firsts) |f| if (c.placeOf(f, g)) |i| {
                any = true;
                if (is_open) try c.entity(i, 1);
            };
            for (c.all, 0..) |*one, i| {
                if (one.entity == W.game_entity or c.groupOf(one.entity) != g or firsts[0] == one.entity or firsts[1] == one.entity) continue;
                any = true;
                if (g == .cameras and !c.isSearching() and !c.listed.unusedCameras and !c.isUsed(one.entity)) {
                    c.unused += 1;
                    continue;
                }
                if (is_open) try c.entity(i, 1);
            }
        }
        if (!any or (c.isSearching() and c.rows.len() == first + 1)) c.rows.cut(first);
    }
}

fn lists(c: *const Cast, g: Group) bool {
    return switch (g) {
        inline else => |x| @field(c.listed, @tagName(x)),
    };
}

/// Where `one` is in `all`, if it's in `g`.
fn placeOf(c: *const Cast, one: ?W.EntityId, g: Group) ?usize {
    const e = one orelse return null;
    return if (c.groupOf(e) == g) c.places.get(e) else null;
}

/// A camera that's picked, shown, added, or changed here.
fn isUsed(c: *const Cast, camera: W.EntityId) bool {
    if (c.seen.studio == camera) return true;
    if (c.picker.table != null) for (c.picker.all()) |pick| if (pick.entity == camera) return true;
    const scene = c.api.scene();
    return c.added.contains(camera) or scene.components(W.Transform).held(camera) != null or scene.components(W.Camera).held(camera) != null;
}

/// What a camera's on, or empty.
fn ownerOf(c: *const Cast, one: *const W.EntityInfo) []const u8 {
    if (c.groupOf(one.entity) != .cameras or one.parent == W.game_entity or one.parent == one.entity) return "";
    return (c.infoOf(one.parent) orelse return "").name.slice();
}

/// Adds one, then its children but cameras and characters, which are in their groups. While searching, only if any of them match.
fn entity(c: *Cast, i: usize, depth: u32) !void {
    const one = &c.all[i];
    const key = @backingInt(one.entity);
    const first = c.rows.len();
    const in = c.under.get(one.entity);
    const is_open = c.isSearching() or c.opened.contains(key);
    try c.rows.add(.{ .entity = one }, key, .{ .depth = depth, .folds = in != null and !c.isSearching(), .open = is_open });
    if (is_open) if (in) |all| for (all.items) |x| if (c.groupOf(c.all[x].entity) == .things) try c.entity(x, depth + 1);
    if (c.isSearching() and c.rows.len() == first + 1 and !c.matches(one)) c.rows.cut(first);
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
    return a.dupe(u8, (c.infoOf(pick.entity) orelse return "").name.slice());
}

fn infoOf(c: *const Cast, entity_: W.EntityId) ?*const W.EntityInfo {
    return &c.all[c.places.get(entity_) orelse return null];
}

fn groupOf(c: *const Cast, entity_: W.EntityId) Group {
    return c.groups.get(entity_) orelse .things;
}

fn isSearching(c: *const Cast) bool {
    return c.search.get().len > 0;
}

fn matches(c: *const Cast, one: *const W.EntityInfo) bool {
    return std.ascii.findIgnoreCase(one.name.slice(), c.search.get()) != null or std.ascii.findIgnoreCase(c.ownerOf(one), c.search.get()) != null;
}

fn build(c: *Cast, ui_: Ui.View) void {
    c.commands.put(ui_);
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const bar = ui.toolbar();
    bar.with(.{ .grow = 1 }).search("Search", c.search.get(), .init(c, setSearch));
    const defaults: Studio.Listed = .{};
    const menu = bar.with(.{ .key = .from("listed"), .icon = .from("list-filter"), .on = !std.meta.eql(c.listed, defaults), .tip = .from("What to list") }).menu("");
    inline for (.{ "cameras", "characters", "things", "unusedCameras" }, .{ "Cameras", "Characters", "Things", "Unused cameras" }) |field, title|
        menu.with(.{ .key = .from(field), .on = @field(c.listed, field) }).command(title, &.{}, .init(c, turns(field)));
    const t = ui.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, c.rows.keys.items), .init(c, row));
    if (c.copies != null) t.empty(if (c.isSearching()) "No matches." else if (c.all.len > 1) "Nothing to list." else "No plugin supports this game's scene.");
    t.tree(@as([]const Ui.Shape, c.rows.shapes.items));
    t.picks(c.picksNow());
    t.lit(c.litNow());
    t.picked(.init(c, setPicks));
    t.opened(.init(c, fold));
    t.folded(.init(c, setFolded));
}

fn row(c: *Cast, ui: Ui.View, i: u64) void {
    const at = c.rows.at(i) orelse return;
    switch (at.*) {
        .group => |g| {
            var buffer: [48]u8 = undefined;
            ui.with(.{ .tone = .quiet, .icon = .from(switch (g) {
                .cameras => "video",
                .characters => "person-standing",
                .things => "box",
            }) }).text(switch (g) {
                .cameras => if (c.unused == 0) "Cameras" else std.fmt.bufPrint(&buffer, "Cameras ({d} unused hidden)", .{c.unused}) catch "Cameras",
                .characters => "Characters",
                .things => "Things",
            });
        },
        .entity => |one| {
            const in = ui.with(.{ .grow = 1, .spacing = 6 }).row();
            in.with(.{ .grow = 1, .cut = true, .tone = if (c.isSearching() and !c.matches(one)) .quiet else .plain }).text(one.name.slice());
            const owner = c.ownerOf(one);
            if (owner.len > 0) in.with(.{ .key = .from("owner"), .tone = .quiet, .grow = 1, .cut = true }).text(owner);
            if (c.groupOf(one.entity) == .cameras) c.views(in, one.entity);
        },
    }
}

/// Which views `camera` is shown in, each a button that shows it there.
fn views(c: *Cast, line: Ui.View, camera: W.EntityId) void {
    const in = line.with(.{ .key = .from("views"), .spacing = 0 }).row();
    const now = &c.commands.now;
    const drawn = c.seen.shown == camera;
    const seen = c.seen.studio == camera;
    if (drawn or now.can_switch) in.with(.{ .key = .from("game"), .size = .small, .tone = .quiet, .on = drawn, .icon = .from("gamepad-2"), .tip = .from(if (drawn) "Shown in the game" else "Show in the game") }).button("", ToShow.make(c, camera, ToShow.inGame));
    if (now.apart) in.with(.{ .key = .from("studio"), .size = .small, .tone = .quiet, .on = seen, .icon = .from("eye"), .tip = .from(if (seen) "Shown in Studio" else "Show in Studio") }).button("", ToShow.make(c, camera, ToShow.inStudio));
}

const Clicked = @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?;

/// A camera a button of its row shows.
const ToShow = struct {
    of: *Cast,
    camera: W.EntityId,

    fn make(c: *Cast, camera: W.EntityId, comptime show: fn (*ToShow) void) Clicked {
        const x = c.a.create(ToShow) catch return .none;
        x.* = .{ .of = c, .camera = camera };
        return .owned(x, show, drop);
    }

    fn inGame(x: *ToShow) void {
        x.of.commands.drawFrom(x.camera);
    }

    fn inStudio(x: *ToShow) void {
        x.of.commands.lookThrough(x.camera);
    }

    fn drop(x: *ToShow) void {
        x.of.a.destroy(x);
    }
};

fn turns(comptime field: []const u8) fn (*Cast) void {
    return struct {
        fn turn(c: *Cast) void {
            @field(c.listed, field) = !@field(c.listed, field);
            c.api.settings().of(Studio.Listed).set(c.listed);
            c.arrange();
        }
    }.turn;
}

fn setSearch(c: *Cast, to: []const u8) void {
    c.search.set(c.a, to) catch return;
    c.arrange();
}

/// Every entity with part of it selected, once each. Valid until the next call.
fn picksNow(c: *Cast) []const u64 {
    c.picks.clearRetainingCapacity();
    if (c.picker.table != null) for (c.picker.all()) |pick| {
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
            const one = c.infoOf(@fromBackingInt(at)) orelse break;
            if (c.groupOf(one.entity) != .things or one.parent == W.game_entity or one.parent == one.entity) break;
            at = @backingInt(one.parent);
            if (std.mem.findScalar(u64, c.lit.items, at) == null) c.lit.append(c.a, at) catch break;
        }
    }
    return c.lit.items;
}

/// With several, those selected by their bones stay that way.
fn setPicks(c: *Cast, keys: []const u64) void {
    if (c.picker.table == null) return;
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(c.a);
    if (keys.len > 1) for (c.picker.all()) |pick| {
        if (std.mem.findScalar(u64, keys, @backingInt(pick.entity)) != null) picks.append(c.a, pick) catch return;
    };
    const had = picks.items.len;
    for (keys) |key| {
        const at = c.rows.find(key) orelse continue;
        switch (at.*) {
            .entity => |one| {
                const is_in = for (picks.items[0..had]) |pick| {
                    if (pick.entity == one.entity) break true;
                } else false;
                if (!is_in) picks.append(c.a, .{ .entity = one.entity }) catch return;
            },
            .group => {},
        }
    }
    c.picker.set(@as([]const W.Pick, picks.items));
}

fn fold(c: *Cast, key: u64) void {
    c.setFolded(key, !c.opened.contains(key));
}

fn setFolded(c: *Cast, key: u64, open_: bool) void {
    if (open_) c.opened.put(c.a, key, {}) catch return else _ = c.opened.remove(key);
    c.arrange();
}
