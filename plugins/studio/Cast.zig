//! The scene as a tree, by `Listed` kind, then the rest. Copied as it changes.

const std = @import("std");
const Changes = @import("plugins_shared").Changes;
const Commands = @import("Commands.zig");
const Copying = @import("plugins_shared").Copying;
const lib_view = @import("lib_view");
const Nodes = @import("plugins_shared").Nodes;
const Pool = @import("lib_memory").Pool;
const wraith = @import("wraith");
const names = @import("plugins_shared").names;
const pose = @import("plugins_shared").pose;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Studio = @import("wraith_studio").Wraith.Studio;

const Cast = @This();

a: std.mem.Allocator,
api: W.Api,

selection: W.Selection,

commands: *Commands,
panel: W.DockPanel,
search: lib_view.Text = .{},

copying: Copying(Copied),

/// For the rows' buttons, and the menu's commands.
showing: Pool(ToShow),
listing: Pool(ToList),

seen: Seen = .{},

/// The player's choices of what to list.
unused_too: bool = false,

unsafe_too: bool = false,

not_drawn_too: bool = false,

left_out: lib_view.Text = .{},

unused: usize = 0,

rows: lib_view.Tree(Row),

opened: std.hash_map.Auto(u64, void) = .empty,

/// Kinds listed before, by key. New ones start open.
met: std.hash_map.Auto(u64, void) = .empty,

/// The selection's `changes` it last expanded to, and the keys of the selected rows.
opened_to: ?u64 = null,

picks: std.ArrayList(u64) = .empty,

lit: std.ArrayList(u64) = .empty,

const Copied = struct {
    nodes: Nodes = .{},

    /// The `Listed` components, in order.
    kinds: []const Kind = &.{},

    /// Each entity's index in `kinds`.
    listed: std.hash_map.Auto(W.EntityId, usize) = .empty,

    /// For each of `kinds`, its entities' indices in `nodes`.
    of_kinds: []const []const usize = &.{},

    /// Cameras added by Wraith.
    added: std.hash_map.Auto(W.EntityId, void) = .empty,

    /// The player allowed something unsafe, so `unsafe_too` matters.
    has_unsafe: bool = false,

    has_not_drawn: bool = false,

    pub const Options = W.ListOptions;

    pub fn take(a: std.mem.Allocator, scene: W.Scene, v: W.SceneView, which: Options) !Copied {
        var c: Copied = .{};
        for (v.having(W.AddedCamera)) |one| try c.added.put(a, one, {});
        try c.takeKinds(a, v, which);
        // Hide bone entities. Things on them show under their parent
        var bones: Nodes.Set = .empty;
        for (v.having(W.Skeleton)) |one| if (scene.components(W.Skeleton).read(v, one)) |s| for (s.bones.slice()) |b| if (b.entity.get()) |e| try bones.put(a, e, {});
        var all: std.ArrayList(W.EntityInfo) = .empty;
        const unsafe = scene.components(W.NotForPlayers);
        c.has_unsafe = for (v.having(W.NotForPlayers)) |one| {
            if (unsafe.read(v, one)) |tag| if (tag.isAllowed) break true;
        } else false;
        c.has_not_drawn = v.having(W.NotDrawn).len > 0;
        for (v.entities()) |*one| if (v.canList(one.entity, which)) try all.append(a, one.*);
        c.nodes = try .copy(a, all.items, bones);
        const of_kinds = try a.alloc(std.ArrayList(usize), c.kinds.len);
        @memset(of_kinds, .empty);
        for (c.nodes.all, 0..) |*one, i| if (one.entity != W.game_entity) if (c.listed.get(one.entity)) |kind| try of_kinds[kind].append(a, i);
        const out = try a.alloc([]const usize, c.kinds.len);
        for (out, of_kinds) |*to, *x| to.* = x.items;
        c.of_kinds = out;
        return c;
    }

    fn takeKinds(c: *Copied, a: std.mem.Allocator, v: W.SceneView, which: Options) !void {
        var types: std.ArrayList(W.ComponentType) = .empty;
        for (v.types()) |t| if (t.listed) try types.append(a, t);
        // A stable sort, as they come sorted by label
        std.mem.sort(W.ComponentType, types.items, {}, struct {
            fn before(_: void, x: W.ComponentType, y: W.ComponentType) bool {
                return x.order < y.order;
            }
        }.before);
        const kinds = try a.alloc(Kind, types.items.len);
        for (kinds, types.items, 0..) |*to, *t, i| {
            to.* = .{ .name = try a.dupe(u8, t.name.slice()), .icon = try a.dupe(u8, t.icon.slice()), .group = try a.dupe(u8, t.group.slice()), .label = try a.dupe(u8, t.label.slice()), .first = i };
            if (to.group.len > 0) for (kinds[0..i]) |*before| if (std.mem.eql(u8, before.group, to.group)) {
                to.first = before.first;
                break;
            }
        }
        c.kinds = kinds;
        for (v.listed(which)) |*one| {
            const at = for (kinds, 0..) |*k, i| {
                if (std.mem.eql(u8, k.name, one.component.slice())) break i;
            } else continue;
            try c.listed.put(a, one.entity, at);
        }
    }
};

const Kind = struct {
    /// The full name, like `Wraith.Camera`.
    name: []const u8,

    icon: []const u8,

    /// Empty if there's only ever one, which gets its own row.
    group: []const u8,

    label: []const u8,

    /// The first of `kinds` with this `group`.
    first: usize,

    fn isCamera(k: *const Kind) bool {
        return std.mem.eql(u8, k.name, "Wraith.Camera");
    }

    /// Its name where the player picks kinds.
    fn title(k: *const Kind) []const u8 {
        return if (k.group.len > 0) k.group else k.label;
    }
};

/// Entities of no kind, as in `left_out`.
const things = "Things";

const the_game = "Game";

/// `group` is an index in `kinds`, or null for things.
const Row = union(enum) { game, group: ?usize, entity: *const W.EntityInfo };

/// The game's camera, the one it's drawn from, and the one of the view last used.
const Seen = struct { game: ?W.EntityId = null, shown: ?W.EntityId = null, studio: ?W.EntityId = null };

pub fn open(c: *Cast, a: std.mem.Allocator, api: W.Api, tool: W.Tool, selection: W.Selection, commands: *Commands) void {
    c.* = .{ .a = a, .api = api, .copying = .init(a, api), .rows = .init(a), .showing = .init(a), .listing = .init(a), .selection = selection, .commands = commands, .panel = tool.add(.{ .key = .from("scene"), .title = .from("Scene"), .icon = .from("users") }, .init(c, build)) };
    const saved = api.settings().of(Studio.SceneList).get();
    c.unused_too = saved.unusedCameras;
    c.left_out.set(a, saved.hidden.slice()) catch {};
    c.unsafe_too = saved.unsafe;
    c.not_drawn_too = saved.notDrawn;
    c.leaveOut();
}

pub fn close(c: *Cast) void {
    c.panel.drop();
    c.search.deinit();
    c.rows.deinit();
    c.opened.deinit(c.a);
    c.met.deinit(c.a);
    c.left_out.deinit();
    c.picks.deinit(c.a);
    c.lit.deinit(c.a);
    c.copying.deinit();
    c.showing.deinit();
    c.listing.deinit();
}

/// Above any entity's id.
fn keyOf(name: []const u8) u64 {
    return @as(u64, std.math.maxInt(u64)) - @as(u32, @truncate(std.hash.Wyhash.hash(0, name)));
}

fn nameOfGroup(c: *const Cast, g: ?usize) []const u8 {
    return if (g) |i| c.copying.now().kinds[i].title() else things;
}

/// Call each frame, before building.
pub fn follow(c: *Cast) void {
    c.copy();
    if (c.copying.changes == null) return;
    if (c.commands.changes.follow()) c.arrange();
    const picked = c.selection.changes();
    if (c.opened_to == picked) return;
    c.openTo() catch return;
    c.opened_to = picked;
    c.arrange();
}

fn openTo(c: *Cast) !void {
    for (c.selection.all()) |pick| {
        if (pick.entity == W.game_entity) continue;
        var up = Nodes.over(@as(*const Cast, c), @backingInt(pick.entity));
        while (up.next()) |key| try c.opened.put(c.a, key, {});
    }
}

/// The row `key` is directly under.
pub fn above(c: *const Cast, key: u64) ?u64 {
    const one: W.EntityId = @fromBackingInt(key);
    if (one == W.game_entity or c.infoOf(one) == null) return null;
    const up = c.copying.now().nodes.parent(one) orelse return null;
    if ((c.groupOf(one) == null or c.isNested(one)) and up != W.game_entity) return @backingInt(up);
    return keyOf(c.nameOfGroup(c.groupOf(one)));
}

fn copy(c: *Cast) void {
    const is_new = c.copying.follow(c.options());
    if (c.copying.changes == null) return;
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    var seen = seenIn(c.api.scene(), v);
    seen.studio = c.commands.flights.now().camera();
    if (!is_new and std.meta.eql(seen, c.seen)) return;
    c.seen = seen;
    if (is_new) {
        c.openNew() catch {};
        c.deselect(v) catch {};
    }
    c.arrange();
}

/// Opens kinds listed for the first time.
fn openNew(c: *Cast) !void {
    for (c.copying.now().kinds) |*k| {
        const key = keyOf(k.title());
        if ((try c.met.getOrPut(c.a, key)).found_existing) continue;
        try c.opened.put(c.a, key, {});
    }
}

fn seenIn(scene: W.Scene, v: W.SceneView) Seen {
    const game = if (scene.components(W.ActiveCamera).read(v, W.game_entity)) |x| x.camera else null;
    const shown = if (scene.components(W.ActiveCameraOverride).read(v, W.game_entity)) |x| x.camera else return .{ .game = game, .shown = game };
    return .{ .game = game, .shown = if (v.exists(shown)) shown else game };
}

fn options(c: *const Cast) W.ListOptions {
    return .{ .unsafe = if (c.unsafe_too) .allowed else .none, .notDrawn = c.not_drawn_too };
}

/// Hidden things can't be clicked either.
fn leaveOut(c: *Cast) void {
    const marks = c.commands.views.marks;
    marks.unsafe.store(c.options().unsafe, .release);
    marks.not_drawn.store(c.options().notDrawn, .release);
}

/// Deselects what players may not have. What's allowed stays, as another tool can pick it.
fn deselect(c: *Cast, v: W.SceneView) !void {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(c.a);
    const all = c.selection.all();
    for (all) |pick| if (v.canList(pick.entity, .{ .unsafe = .allowed, .notDrawn = true })) try picks.append(c.a, pick);
    if (picks.items.len < all.len) c.selection.set(picks.items);
}

fn arrange(c: *Cast) void {
    c.commands.changes.mark(@as(*const Cast, c)) catch {};
    c.put() catch c.rows.cut(0);
    if (c.panel.table != null) c.panel.changed();
}

fn put(c: *Cast) !void {
    c.rows.cut(0);
    c.unused = 0;
    const now = c.copying.now();
    const all = now.nodes.all;
    const game = now.nodes.places.get(W.game_entity) orelse return;
    if (!c.isSearching() or std.ascii.findIgnoreCase(the_game, c.search.get()) != null) try c.rows.add(.game, @backingInt(W.game_entity), .{});
    for (0..now.kinds.len + 1) |at| {
        const g: ?usize = if (at < now.kinds.len) at else null;
        if (g) |x| if (now.kinds[x].first != x) continue;
        if (!c.lists(c.nameOfGroup(g))) continue;
        const is_cameras = if (g) |x| now.kinds[x].isCamera() else false;
        if (g) |x| if (now.kinds[x].group.len == 0) {
            for (now.of_kinds[x]) |i| try c.entity(i, 0);
            continue;
        }
        const first = c.rows.len();
        const key = keyOf(c.nameOfGroup(g));
        const is_open = c.isSearching() or c.opened.contains(key);
        try c.rows.add(.{ .group = g }, key, .{ .folds = !c.isSearching(), .open = is_open });
        var any = false;
        // Kinds are listed wherever they are, things only from the top level
        if (g == null) {
            var top = now.nodes.children(game);
            while (top.next()) |i| if (c.groupOf(all[i].entity) == null) {
                any = true;
                if (!is_open) break;
                try c.entity(i, 1);
            }
        } else {
            // The game's camera and the shown one come first
            const second = if (c.seen.shown == c.seen.game) null else c.seen.shown;
            const firsts: [2]?W.EntityId = if (is_cameras) .{ c.seen.game, second } else @splat(null);
            for (firsts) |f| if (c.placeOf(f, g)) |i| {
                any = true;
                if (is_open) try c.entity(i, 1);
            }
            for (now.kinds, now.of_kinds) |*k, those| if (k.first == g) for (those) |i| {
                const one = &all[i];
                if (c.isNested(one.entity) or firsts[0] == one.entity or firsts[1] == one.entity) continue;
                any = true;
                if (is_cameras and !c.isSearching() and !c.unused_too and !c.isUsed(one.entity)) {
                    c.unused += 1;
                    continue;
                }
                if (is_open) try c.entity(i, 1) else if (!is_cameras) break;
            }
        }
        if (!any or (c.isSearching() and c.rows.len() == first + 1)) c.rows.cut(first);
    }
}

fn lists(c: *const Cast, name: []const u8) bool {
    var out = std.mem.tokenizeScalar(u8, c.left_out.get(), '\n');
    while (out.next()) |x| if (std.mem.eql(u8, x, name)) return false;
    return true;
}

/// Index in `nodes`, if in group `g`.
fn placeOf(c: *const Cast, one: ?W.EntityId, g: ?usize) ?usize {
    const e = one orelse return null;
    return if (c.groupOf(e) == g) c.copying.now().nodes.places.get(e) else null;
}

/// Picked, shown, added or changed here.
fn isUsed(c: *const Cast, camera: W.EntityId) bool {
    if (c.seen.studio == camera) return true;
    for (c.selection.all()) |pick| if (pick.entity == camera) return true;
    const scene = c.api.scene();
    return c.copying.now().added.contains(camera) or scene.components(W.Transform).held(camera) != null or scene.components(W.Camera).held(camera) != null;
}

/// What a camera is on, or empty.
fn ownerOf(c: *const Cast, one: *const W.EntityInfo) []const u8 {
    if (!c.isCamera(one.entity) or one.parent == W.game_entity or one.parent == one.entity) return "";
    return (c.infoOf(one.parent) orelse return "").name.slice();
}

/// With what's under it. While searching, only if any match.
fn entity(c: *Cast, i: usize, depth: u32) !void {
    const one = &c.copying.now().nodes.all[i];
    const key = @backingInt(one.entity);
    const first = c.rows.len();
    var in = c.copying.now().nodes.children(i);
    var any = in;
    const folds = while (any.next()) |x| {
        if (c.isUnder(x)) break true;
    } else false;
    const is_open = c.isSearching() or c.opened.contains(key);
    try c.rows.add(.{ .entity = one }, key, .{ .depth = depth, .folds = folds and !c.isSearching(), .open = is_open });
    if (is_open) while (in.next()) |x| if (c.isUnder(x)) try c.entity(x, depth + 1);
    if (c.isSearching() and c.rows.len() == first + 1 and !c.matches(one)) c.rows.cut(first);
}

fn isUnder(c: *const Cast, i: usize) bool {
    const one = c.copying.now().nodes.all[i].entity;
    return c.groupOf(one) == null or c.isNested(one);
}

/// True if something it's attached to is in a group, like a rider's mount. Cameras never are.
fn isNested(c: *const Cast, one: W.EntityId) bool {
    if (c.groupOf(one) == null or c.isCamera(one)) return false;
    var at = one;
    for (0..64) |_| {
        const up = (c.infoOf(at) orelse return false).parent;
        if (up == at) return false;
        if (c.groupOf(up) != null) return true;
        at = up;
    }
    return false;
}

pub fn titleOf(c: *const Cast, a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const u8 {
    if (picks.len == 0) return "";
    var bones: usize = 0;
    for (picks) |pick| bones += @intFromBool(pick.part.get() != null);
    const others = picks.len - bones;
    const rest = if (others == 0) "" else if (others == 1) one: {
        for (picks) |pick| if (pick.part.get() == null) break :one try c.nameOf(a, pick);
        unreachable;
    } else many: {
        var group: ??usize = null;
        const what = for (picks) |pick| {
            if (pick.part.get() != null) continue;
            const in = c.groupOf(pick.entity);
            if (group) |was| if (was != in) break if (bones > 0) "others" else "picked";
            group = in;
        } else if (group.?) |i| if (c.copying.now().kinds[i].group.len > 0) try std.ascii.allocLowerString(a, c.copying.now().kinds[i].group) else "picked" else "things";
        break :many try std.fmt.allocPrint(a, "{d} {s}", .{ others, what });
    };
    if (bones == 0) return rest;
    const what = if (c.hasPlace(picks)) "place" else "bone";
    const first = if (bones == 1 and others == 0) return c.nameOf(a, picks[0]) else if (bones == 1) try std.fmt.allocPrint(a, "1 {s}", .{what}) else try std.fmt.allocPrint(a, "{d} {s}s", .{ bones, what });
    return if (others == 0) first else std.fmt.allocPrint(a, "{s} and {s}", .{ first, rest });
}

/// What kind of thing it is, or whose bones are selected, in `a`. Never empty, so the layout doesn't jump.
pub fn kindOf(c: *const Cast, a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const u8 {
    if (picks.len == 0) return "Nothing";
    const is_bones = for (picks) |pick| {
        if (pick.part.get() == null or pick.entity != picks[0].entity) break false;
    } else true;
    if (is_bones) return std.fmt.allocPrint(a, "{s}{s} of {s}", .{ if (c.hasPlace(picks)) "Place" else "Bone", if (picks.len == 1) "" else "s", try c.nameOf(a, .{ .entity = picks[0].entity }) });
    if (picks.len > 1) return "Selected";
    if (picks[0].entity == W.game_entity) return "What's for the whole game";
    const k = &c.copying.now().kinds[c.copying.now().listed.get(picks[0].entity) orelse return "Thing"];
    // Its name already says its kind
    return if (k.group.len == 0) "World" else k.label;
}

/// Whether a part is a `Place`, not a bone.
fn hasPlace(c: *const Cast, picks: []const W.Pick) bool {
    const view = c.api.scene().view();
    if (view.table == null) return false;
    defer view.drop();
    return for (picks) |pick| {
        if (pose.placeOf(view, pick) != null) break true;
    } else false;
}

fn nameOf(c: *const Cast, a: std.mem.Allocator, pick: W.Pick) error{OutOfMemory}![]const u8 {
    if (pick.part.get()) |id| {
        const scene = c.api.scene();
        const view = scene.view();
        if (view.table == null) return "";
        defer view.drop();
        const bones = pose.bonesOf(scene, view, pick.entity);
        const i = pose.indexOf(bones, id) orelse return if (pose.placeOf(view, pick)) |x| a.dupe(u8, x.label.slice()) else "";
        const name = bones[i].name.slice();
        const alias = try names.aliasOf(a, c.api, W.BoneNames, name);
        // Copied, as the name is only valid while the view is open
        return if (alias != null) names.both(a, alias, name) else a.dupe(u8, name);
    }
    if (pick.entity == W.game_entity) return the_game;
    return a.dupe(u8, (c.infoOf(pick.entity) orelse return "").name.slice());
}

fn infoOf(c: *const Cast, entity_: W.EntityId) ?*const W.EntityInfo {
    return c.copying.now().nodes.of(entity_);
}

/// Null for things.
fn groupOf(c: *const Cast, entity_: W.EntityId) ?usize {
    return c.copying.now().kinds[c.copying.now().listed.get(entity_) orelse return null].first;
}

fn isCamera(c: *const Cast, entity_: W.EntityId) bool {
    return if (c.copying.now().listed.get(entity_)) |i| c.copying.now().kinds[i].isCamera() else false;
}

/// Only plugins can edit it: the game, or a group only they list.
pub fn isOfPlugins(c: *const Cast, entity_: W.EntityId) bool {
    if (entity_ == W.game_entity) return true;
    const group = c.groupOf(entity_) orelse return false;
    return for (c.copying.now().kinds) |*k| {
        if (k.first == group and std.mem.startsWith(u8, k.name, "Wraith.")) break false;
    } else true;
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
    if (c.commands.now.makes != 0) c.commands.adding(bar.with(.{ .key = .from("add"), .icon = .from("plus"), .tip = .from("Add to the scene") }).menu(""), "");
    const menu = bar.with(.{ .key = .from("listed"), .icon = .from("list-filter"), .on = c.unused_too or c.left_out.get().len > 0 or (c.unsafe_too and c.copying.now().has_unsafe) or (c.not_drawn_too and c.copying.now().has_not_drawn), .tip = .from("What to list") }).menu("");
    for (c.copying.now().kinds, 0..) |*k, i| if (k.first == i) menu.with(.{ .key = .from(k.title()), .on = c.lists(k.title()) }).command(k.title(), &.{}, ToList.make(c, k.title()));
    menu.with(.{ .key = .from(things), .on = c.lists(things) }).command(things, &.{}, ToList.make(c, things));
    menu.with(.{ .key = .from("unused"), .on = c.unused_too }).command("Unused cameras", &.{}, .init(c, turnUnused));
    if (c.copying.now().has_unsafe) menu.with(.{ .key = .from("unsafe"), .on = c.unsafe_too }).command("What isn't safe to change", &.{}, .init(c, turnUnsafe));
    if (c.copying.now().has_not_drawn) menu.with(.{ .key = .from("not drawn"), .on = c.not_drawn_too }).command("What isn't drawn", &.{}, .init(c, turnNotDrawn));
    const t = ui.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, c.rows.keys.items), .init(c, row));
    if (c.copying.changes != null) t.empty(if (c.isSearching()) "No matches." else if (c.copying.now().nodes.all.len > 1) "Nothing to list." else "No plugin supports this game's scene.");
    t.tree(@as([]const Ui.Shape, c.rows.shapes.items));
    t.picks(c.picksNow());
    t.lit(c.litNow());
    t.picked(.init(c, setPicks));
    t.opened(.init(c, openRow));
    t.folded(.init(c, setFolded));
    if (c.commands.hasChanges()) Changes.foot(ui, .init(c.commands, Commands.resetAll));
}

fn row(c: *Cast, ui: Ui.View, i: u64) void {
    const at = c.rows.at(i) orelse return;
    const mark = c.commands.changes.of(c.rows.keys.items[@intCast(i)]);
    switch (at.*) {
        .game => ui.with(.{ .icon = .from("gamepad-2"), .tone = Changes.toneOf(mark) orelse .plain }).text(the_game),
        .group => |g| {
            var buffer: [48]u8 = undefined;
            const line = ui.with(.{ .grow = 1, .spacing = 6 }).row();
            defer Changes.dot(line, mark);
            const k = &c.copying.now().kinds[g orelse return line.with(.{ .tone = .quiet, .icon = .from("box") }).text(things)];
            const in = line.with(.{ .tone = .quiet, .icon = .from(k.icon) });
            if (!k.isCamera() or c.unused == 0) return in.text(k.group);
            in.text(std.fmt.bufPrint(&buffer, "Cameras ({d} unused hidden)", .{c.unused}) catch k.group);
        },
        .entity => |one| {
            const in = ui.with(.{ .grow = 1, .spacing = 6 }).row();
            const icon = if (c.groupOf(one.entity)) |g| (if (c.copying.now().kinds[g].group.len == 0) c.copying.now().kinds[g].icon else "") else "";
            in.with(.{ .grow = 1, .cut = true, .icon = .from(icon), .tone = if (c.isSearching() and !c.matches(one)) .quiet else Changes.toneOf(mark) orelse .plain }).text(one.name.slice());
            Changes.dot(in, mark);
            const owner = c.ownerOf(one);
            if (owner.len > 0) in.with(.{ .key = .from("owner"), .tone = .quiet, .grow = 1, .cut = true }).text(owner);
            if (c.isCamera(one.entity)) c.views(in, one.entity);
        },
    }
}

/// A button for each view `camera` can be shown in.
fn views(c: *Cast, line: Ui.View, camera: W.EntityId) void {
    const in = line.with(.{ .key = .from("views"), .spacing = 0 }).row();
    const now = &c.commands.now;
    const drawn = c.seen.shown == camera;
    const seen = c.seen.studio == camera;
    if (drawn or now.can_switch) in.with(.{ .key = .from("game"), .size = .small, .tone = .quiet, .on = drawn, .icon = .from("gamepad-2"), .tip = .from(if (drawn) "Shown in the game" else "Show in the game") }).button("", ToShow.make(c, camera, ToShow.inGame));
    if (now.apart) in.with(.{ .key = .from("studio"), .size = .small, .tone = .quiet, .on = seen, .icon = .from("eye"), .tip = .from(if (seen) "In the view you're using" else "Open its view") }).button("", ToShow.make(c, camera, ToShow.inStudio));
}

const Clicked = @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?;

const ToShow = struct {
    of: *Cast,
    camera: W.EntityId,

    fn make(c: *Cast, camera: W.EntityId, comptime show: fn (*ToShow) void) Clicked {
        const x = c.showing.take() catch return .none;
        x.* = .{ .of = c, .camera = camera };
        return .owned(x, show, drop);
    }

    fn inGame(x: *ToShow) void {
        x.of.commands.drawFrom(x.camera);
    }

    fn inStudio(x: *ToShow) void {
        x.of.commands.openView(x.camera);
    }

    fn drop(x: *ToShow) void {
        x.of.showing.give(x);
    }
};

const ToList = struct {
    of: *Cast,
    name: []const u8,
    arena: std.heap.ArenaAllocator,

    fn make(c: *Cast, name: []const u8) @typeInfo(@TypeOf(Ui.View.command)).@"fn".param_types[3].? {
        const x = c.listing.take() catch return .none;
        x.of = c;
        x.name = x.arena.allocator().dupe(u8, name) catch {
            c.listing.give(x);
            return .none;
        };
        return .owned(x, turn, drop);
    }

    fn turn(x: *ToList) void {
        x.of.turnKind(x.name) catch {};
    }

    fn drop(x: *ToList) void {
        x.of.listing.give(x);
    }
};

fn turnKind(c: *Cast, name: []const u8) !void {
    const was_listed = c.lists(name);
    var now: std.ArrayList(u8) = .empty;
    defer now.deinit(c.a);
    var out = std.mem.tokenizeScalar(u8, c.left_out.get(), '\n');
    while (out.next()) |x| if (!std.mem.eql(u8, x, name)) try now.print(c.a, "{s}\n", .{x});
    if (was_listed) try now.print(c.a, "{s}\n", .{name});
    try c.left_out.set(c.a, now.items);
    c.save();
}

fn turnUnused(c: *Cast) void {
    c.unused_too = !c.unused_too;
    c.save();
}

fn turnUnsafe(c: *Cast) void {
    c.unsafe_too = !c.unsafe_too;
    c.leaveOut();
    c.save();
}

fn turnNotDrawn(c: *Cast) void {
    c.not_drawn_too = !c.not_drawn_too;
    c.leaveOut();
    c.save();
}

fn save(c: *Cast) void {
    c.api.settings().of(Studio.SceneList).set(.{ .hidden = .from(c.left_out.get()), .unusedCameras = c.unused_too, .unsafe = c.unsafe_too, .notDrawn = c.not_drawn_too });
    c.arrange();
}

fn setSearch(c: *Cast, to: []const u8) void {
    c.search.set(c.a, to) catch return;
    c.arrange();
}

/// Selected in whole or part, once each. Valid until the next call.
fn picksNow(c: *Cast) []const u64 {
    c.picks.clearRetainingCapacity();
    for (c.selection.all()) |pick| {
        const key = @backingInt(pick.entity);
        if (std.mem.findScalar(u64, c.picks.items, key) == null) c.picks.append(c.a, key) catch break;
    }
    return c.picks.items;
}

/// Every parent of `picks`. Valid until the next call.
fn litNow(c: *Cast) []const u64 {
    c.lit.clearRetainingCapacity();
    for (c.picks.items) |key| {
        var up = Nodes.over(@as(*const Cast, c), key);
        while (up.next()) |x| if (std.mem.findScalar(u64, c.lit.items, x) == null) c.lit.append(c.a, x) catch break;
    }
    return c.lit.items;
}

/// With several, entities selected by their bones stay so.
fn setPicks(c: *Cast, keys: []const u64) void {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(c.a);
    if (keys.len > 1) for (c.selection.all()) |pick| {
        if (std.mem.findScalar(u64, keys, @backingInt(pick.entity)) != null) picks.append(c.a, pick) catch return;
    }
    const had = picks.items.len;
    for (keys) |key| {
        const at = c.rows.find(key) orelse continue;
        const one = switch (at.*) {
            .game => W.game_entity,
            .entity => |x| x.entity,
            .group => continue,
        };
        const is_in = for (picks.items[0..had]) |pick| {
            if (pick.entity == one) break true;
        } else false;
        if (!is_in) picks.append(c.a, .{ .entity = one }) catch return;
    }
    c.selection.set(@as([]const W.Pick, picks.items));
}

/// Opens a camera's view, or folds or unfolds another row.
fn openRow(c: *Cast, key: u64) void {
    const at = c.rows.find(key) orelse return;
    if (at.* == .entity and c.isCamera(at.entity.entity)) return c.commands.openView(at.entity.entity);
    c.fold(key);
}

fn fold(c: *Cast, key: u64) void {
    c.setFolded(key, !c.opened.contains(key));
}

fn setFolded(c: *Cast, key: u64, open_: bool) void {
    if (open_) c.opened.put(c.a, key, {}) catch return else _ = c.opened.remove(key);
    c.arrange();
}
