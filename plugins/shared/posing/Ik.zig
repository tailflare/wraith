//! IK for the selected character: lists its chains, adds one ending at the selected bone, and edits the selected ones. Tool's thread only.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const names = @import("../names.zig");
const pose = @import("../scene/pose.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;

const Ik = @This();

a: std.mem.Allocator,
api: W.Api,
selection: W.Selection,
steps: *Steps,

/// Holds everything below, from the last build.
arena: std.heap.ArenaAllocator,

all: []Chained = &.{},

/// The chains in `all` whose tip, target or pole is selected.
chosen: []const *Chained = &.{},

/// Selected bones without a chain that could have one.
bare: []const Bare = &.{},

/// Their text is the view's, so only valid while building.
solvers: []const Solver = &.{},

/// A chain as shown. Read again on each change, as its settings only last as long as a view.
const Chained = struct {
    of: *Ik,
    entity: W.EntityId,
    tip: W.PartId,
    name: []const u8,
    alias: ?[]const u8,

    /// The most bones it can have.
    most: u32,

    enabled: bool,
    solver: []const u8,

    /// From its rig, until it's changed.
    is_rigs: bool,
};

const Bare = struct { entity: W.EntityId, tip: W.PartId, most: u32 };

const Solver = struct {
    /// The type's hash.
    id: u64,

    title: []const u8,
    help: []const u8,
    fewest: u32,
    most: u32,

    fn usual(s: *const Solver) u32 {
        return std.math.clamp(3, s.fewest, s.most);
    }
};

/// The table's, which scrolls past `most_rows`.
const row_height = 32;
const most_rows = 6;

/// Shown when the selection has different values.
const various = -1;

/// What a target moves with.
const With = enum(i64) { animation, character, world, other };

pub fn init(a: std.mem.Allocator, api: W.Api, selection: W.Selection, steps: *Steps) Ik {
    return .{ .a = a, .api = api, .selection = selection, .steps = steps, .arena = .init(a) };
}

pub fn deinit(x: *Ik) void {
    x.arena.deinit();
}

/// The type of its settings. `TwoBone` by default.
fn typeOf(c: *const W.IkChain) Skry.TypeId {
    return if (c.solver.value == null) W.TwoBone.skry_type else c.solver.type;
}

fn solverOf(x: *const Ik, id: u64) ?*const Solver {
    return for (x.solvers) |*s| {
        if (s.id == id) break s;
    } else null;
}

fn titleOf(x: *const Ik, c: *const W.IkChain) []const u8 {
    const t = typeOf(c);
    if (x.solverOf(t.hash)) |s| return s.title;
    // Hidden, or its plugin isn't loaded
    const name = t.name.slice();
    return name[if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0..];
}

/// Called each frame, as dragging in the picture also changes it.
pub fn build(x: *Ik, in: Ui.View) void {
    x.describe(in) catch |err| std.log.warn("can't show the IK: {t}", .{err});
}

fn gather(x: *Ik, v: W.SceneView) !void {
    const a = x.arena.allocator();
    const scene = x.api.scene();
    const infos = v.ikSolverInfos();
    const solvers = try a.alloc(Solver, infos.len);
    for (solvers, infos) |*to, *info| to.* = .{
        .id = info.settings.type.hash,
        .title = info.label.slice(),
        .help = info.help.slice(),
        .fewest = info.fewest,
        .most = info.most.get() orelse std.math.maxInt(u32),
    };
    x.solvers = solvers;
    const picks = try a.dupe(W.Pick, x.selection.all());
    var all: std.ArrayList(Chained) = .empty;
    var bare: std.ArrayList(Bare) = .empty;
    for (picks, 0..) |pick, n| {
        const bones = pose.bonesOf(scene, v, pick.entity);
        const is_again = for (picks[0..n]) |one| {
            if (one.entity == pick.entity) break true;
        } else false;
        if (!is_again) for (bones, 0..) |*b, at| {
            const i: u32 = @intCast(at);
            const c = &(pose.ikOf(scene, v, pick.entity, b.id) orelse continue);
            try all.append(a, .{
                .of = x,
                .entity = pick.entity,
                .tip = c.tip,
                .name = try a.dupe(u8, bones[i].name.slice()),
                .alias = try names.aliasOf(a, x.api, W.BoneNames, bones[i].name.slice()),
                .most = pose.depthOf(bones, i),
                .enabled = c.enabled,
                .solver = x.titleOf(c),
                .is_rigs = pose.chainAt(pose.chainsOf(scene, v, pick.entity), c.tip) == null,
            });
        }
        const id = pick.part.get() orelse continue;
        if (pose.ikOf(scene, v, pick.entity, id) != null) continue;
        const most = pose.depthOf(bones, pose.indexOf(bones, id) orelse continue);
        if (most > 0) try bare.append(a, .{ .entity = pick.entity, .tip = id, .most = most });
    }
    x.all = all.items;
    x.bare = bare.items;
    var chosen: std.ArrayList(*Chained) = .empty;
    for (x.all) |*one| for (picks) |pick| {
        if (pick.entity != one.entity or x.tipOf(v, pick) != one.tip) continue;
        try chosen.append(a, one);
        break;
    }
    x.chosen = chosen.items;
}

/// The chain's tip if its place is picked, else the picked bone.
fn tipOf(x: *const Ik, v: W.SceneView, pick: W.Pick) ?W.PartId {
    if (pose.placeOf(v, pick)) |place| if (pose.chainOf(pose.chainsOf(x.api.scene(), v, pick.entity), place)) |of| return of.chain.tip;
    return pick.part.get();
}

fn describe(x: *Ik, in: Ui.View) !void {
    x.all = &.{};
    x.chosen = &.{};
    x.bare = &.{};
    x.solvers = &.{};
    _ = x.arena.reset(.retain_capacity);
    const v = x.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    try x.gather(v);
    const ui = in.with(.{ .spacing = 6 }).column();
    if (x.all.len == 0) ui.with(.{ .tone = .quiet }).text("No IK yet. Add some to pose a limb by dragging its end.");
    if (x.all.len > 0) try x.chainTable(ui);
    if (x.bare.len > 0) {
        var most: u32 = std.math.maxInt(u32);
        for (x.bare) |b| most = @min(most, b.most);
        const menu = ui.with(.{ .key = .from("add"), .icon = .from("plus"), .tip = .from("Moves the bones above the selected one to reach a target") }).menu("Add IK");
        for (x.solvers) |*s| {
            const one = try x.arena.allocator().create(Adding);
            one.* = .{ .of = x, .solver = s.id };
            menu.with(.{ .key = .from(s.title), .enabled = s.fewest <= most, .tip = .from(s.help) }).command(s.title, &.{}, .init(one, Adding.add));
        }
    } else if (x.chosen.len == 0) ui.with(.{ .tone = .quiet }).text("Select a bone to end at, like a hand or a foot.");
    if (x.chosen.len > 0) try x.settings(ui, v);
}

const Adding = struct {
    of: *Ik,
    solver: u64,

    fn add(one: *Adding) void {
        one.of.addAll(one.solver) catch |err| std.log.warn("can't add IK: {t}", .{err});
        one.of.steps.did("Add IK");
    }
};

/// A chain is selected if its tip, target or pole is.
fn chainTable(x: *Ik, ui: Ui.View) !void {
    const a = x.arena.allocator();
    const keys = try a.alloc(u64, x.all.len);
    var picks: std.ArrayList(u64) = .empty;
    for (keys, x.all, 0..) |*key, *one, i| {
        key.* = i;
        if (std.mem.findScalar(*Chained, x.chosen, one) != null) try picks.append(a, i);
    }
    const height = row_height * @as(f32, @floatFromInt(@min(keys.len, most_rows)));
    const t = ui.with(.{ .key = .from("chains") }).scroll(height).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, keys), .init(x, chainRow));
    t.picks(picks.items);
    t.picked(.init(x, choose));
}

fn chainRow(x: *Ik, ui: Ui.View, i: u64) void {
    if (i >= x.all.len) return;
    const one = &x.all[@intCast(i)];
    const in = ui.with(.{ .grow = 1, .spacing = 8 }).row();
    in.with(.{ .key = .from("on"), .tip = .from("Enabled") }).toggle("", one.enabled, .init(one, setEnabled));
    names.show(in, one.alias, one.name, .plain);
    in.with(.{ .tone = .soft }).text(one.solver);
}

fn choose(x: *Ik, keys: []const u64) void {
    // Otherwise no character is selected to show the IK of
    if (keys.len == 0) return;
    const picks = x.arena.allocator().alloc(W.Pick, keys.len) catch return;
    for (picks, keys) |*pick, key| {
        if (key >= x.all.len) return;
        const one = &x.all[@intCast(key)];
        pick.* = .{ .entity = one.entity, .part = .from(one.tip) };
    }
    x.selection.set(@as([]const W.Pick, picks));
}

/// For all of `chosen`.
fn settings(x: *Ik, ui: Ui.View, v: W.SceneView) !void {
    const a = x.arena.allocator();
    const scene = x.api.scene();
    const chains = try a.alloc(W.IkChain, x.chosen.len);
    for (chains, x.chosen) |*to, one| {
        to.* = pose.ikOf(scene, v, one.entity, one.tip) orelse return;
    }
    const first = &chains[0];
    const id = typeOf(first).hash;
    const with = withOf(pose.bonesOf(scene, v, x.chosen[0].entity), first);
    var deepest: u32 = std.math.maxInt(u32);
    var fewest: u32 = 1;
    var most: u32 = std.math.maxInt(u32);
    var same_solver = true;
    var same_with = true;
    var matched: usize = 0;
    for (x.chosen, chains) |one, *c| {
        deepest = @min(deepest, one.most);
        if (x.solverOf(typeOf(c).hash)) |s| {
            fewest = @max(fewest, s.fewest);
            most = @min(most, s.most);
        }
        same_solver = same_solver and typeOf(c).hash == id;
        same_with = same_with and withOf(pose.bonesOf(scene, v, one.entity), c) == with;
        matched += @intFromBool(c.turnsTip);
    }
    most = @min(most, deepest);
    const one = if (x.chosen.len == 1) x.chosen[0] else null;
    ui.line();

    var choices: std.ArrayList(Ui.Choice) = .empty;
    var now: i64 = various;
    for (x.solvers, 0..) |*s, i| {
        if (same_solver and s.id == id) now = @intCast(i);
        if (s.fewest <= deepest) try choices.append(a, .{ .value = @intCast(i), .label = .from(s.title) });
    }
    if (same_solver and now == various) {
        now = @intCast(x.solvers.len);
        try choices.append(a, .{ .value = now, .label = .from(x.chosen[0].solver) });
    }
    const help = if (!same_solver) "Mixed" else if (x.solverOf(id)) |s| s.help else "";
    ui.with(.{ .key = .from("solver"), .spacing = 4 }).named("Solver").with(.{ .grow = 1, .tip = .from(help) }).pick("", @as([]const Ui.Choice, choices.items), now, .init(x, setSolver));
    if (fewest < most) try x.numbers(ui, chains, "Bones", "bones", .{ .min = @floatFromInt(fewest), .max = @floatFromInt(most), .step = 1 }, "Number of bones, counting up from the tip");

    var ways: std.ArrayList(Ui.Choice) = .empty;
    try ways.appendSlice(a, &.{ .{ .value = @backingInt(With.animation), .label = .from("Follow animation") }, .{ .value = @backingInt(With.character), .label = .from("Follow character") }, .{ .value = @backingInt(With.world), .label = .from("Stay in place") } });
    if (same_with and with == .other) try ways.append(a, .{ .value = @backingInt(With.other), .label = .from(try besideWhat(a, x.api, v, x.chosen[0].entity, &first.target)) });
    ui.with(.{ .key = .from("with"), .spacing = 4 }).named("Target").with(.{ .grow = 1, .tip = .from("What the target moves with") }).pick("", @as([]const Ui.Choice, ways.items), if (same_with) @backingInt(with) else various, .init(x, setWith));
    if (one != null) x.api.show(ui.with(.{ .key = .from("target"), .folded = true }).section("Target's place"), .from(&first.target), .init(x, setTarget));
    ui.with(.{ .key = .from("match"), .partly = matched > 0 and matched < chains.len, .tip = .from("Rotate the tip to match the target") }).toggle("Match rotation", matched == chains.len, .init(x, setMatched));
    try x.numbers(ui, chains, "Weight", "weight", .{ .min = 0, .max = 1, .step = 0.01 }, "");

    if (one != null) {
        const two: W.TwoBone = .{};
        x.api.show(ui.with(.{ .key = .from("settings") }).column(), if (first.solver.value == null) .from(&two) else first.solver, .init(x, setSettings));
    }
    if (same_solver and id == W.TwoBone.skry_type.hash) ui.with(.{ .key = .from("bend"), .tip = .from("Puts the pole where the limb bends to now") }).button("Set pole to the current bend", .init(x, poleFromBend));
    const row = ui.with(.{ .key = .from("done"), .spacing = 6 }).row();
    const is_changed = for (x.chosen) |chained| {
        if (!chained.is_rigs) break true;
    } else false;
    row.with(.{ .key = .from("bake"), .enabled = is_changed, .tip = .from("Keep the pose and remove the IK") }).button("Bake", .init(x, bake));
    row.with(.{ .key = .from("remove"), .tip = .from("Remove the IK and its pose") }).button("Remove", .init(x, remove));
}

fn withOf(bones: []const W.Bone, c: *const W.IkChain) With {
    if (pose.isOnTip(c)) return .animation;
    const on = c.target.on.get();
    const part = c.target.part.get();
    if (on == W.game_entity and part == null) return .world;
    return if (on == null and bones.len > 0 and part == bones[0].id) .character else .other;
}

/// Like "Beside Alisaie's Left hand".
fn besideWhat(a: std.mem.Allocator, api: W.Api, v: W.SceneView, entity: W.EntityId, place: *const W.Place) ![]const u8 {
    const scene = api.scene();
    const on = place.on.get() orelse entity;
    const whose = try pose.nameOf(a, scene, v, on);
    const bones = pose.bonesOf(scene, v, on);
    const i = pose.indexOf(bones, place.part.get() orelse return std.fmt.allocPrint(a, "Beside {s}", .{whose})) orelse return std.fmt.allocPrint(a, "Beside {s}", .{whose});
    const name = bones[i].name.slice();
    return std.fmt.allocPrint(a, "Beside {s}'s {s}", .{ whose, api.aliases().of(W.BoneNames, name) orelse name });
}

fn numbers(x: *Ik, ui: Ui.View, chains: []const W.IkChain, label: []const u8, comptime field: []const u8, range: Ui.Range, tip: []const u8) !void {
    const values = try x.arena.allocator().alloc(f64, chains.len);
    for (values, chains) |*to, *c| {
        const now = @field(c, field);
        to.* = if (@TypeOf(now) == u32) @floatFromInt(now) else now;
    }
    const set = struct {
        fn set(i: *Ik, to: []const f64) void {
            if (to.len != i.chosen.len) return;
            i.change(to, struct {
                fn by(all: []const f64, one: *const Change) !void {
                    const at = &@field(one.chain, field);
                    at.* = if (@TypeOf(at.*) == u32) @intFromFloat(@max(all[one.index], 1)) else @floatCast(all[one.index]);
                }
            }.by);
        }
    }.set;
    ui.with(.{ .key = .from(label), .spacing = 4 }).named(label).with(.{ .grow = 1, .tip = .from(tip) }).numbers("", @as([]const f64, values), range, .init(x, set));
}

/// A chain that's being changed.
const Change = struct {
    of: *Ik,
    a: std.mem.Allocator,
    view: W.SceneView,
    entity: W.EntityId,

    /// In `chosen`.
    index: usize,

    /// The most bones it can have.
    most: u32,

    limb: Limb,
    chain: *W.IkChain,

    /// `place` moved to `at`, in the entity's world. Unchanged if what it's beside is gone.
    fn placed(one: *const Change, place: W.Place, at: W.Transform) W.Place {
        return pose.placeAt(place, pose.baseOf(one.view, one.entity, place) orelse return place, at);
    }

    /// The same at `position`, with the rotation of what it's beside.
    fn spot(one: *const Change, place: W.Place, position: Vec3d) W.Place {
        const base = pose.baseOf(one.view, one.entity, place) orelse return place;
        return pose.placeAt(place, base, .{ .position = position, .rotation = base.rotation });
    }

    /// Moves with the character.
    fn followed(one: *const Change) W.Place {
        return .{ .part = .from(one.limb.bones[0].id) };
    }

    /// Moves with the animation.
    fn onTip(one: *const Change) W.Place {
        return .{ .part = .from(one.chain.tip) };
    }

    /// Where its target or pole is.
    fn whereIs(one: *const Change, is_target: bool) ?W.Transform {
        const chains = pose.chainsOf(one.of.api.scene(), one.view, one.entity);
        return for (one.view.places(one.entity)) |*x| {
            const of = pose.chainOf(chains, x) orelse continue;
            if (of.chain.tip == one.chain.tip and of.is_target == is_target) break x.at;
        } else null;
    }

    /// Sets it up for a solver, without moving anything.
    fn start(one: *const Change, solver: u64) !void {
        const c = one.chain;
        for (one.view.ikSolverInfos()) |*info| if (info.settings.type.hash == solver) {
            c.solver = info.settings;
        }
        c.target = one.onTip();
        if (solver != W.LookAt.skry_type.hash) return;
        const axis = one.limb.aim();
        try one.give(W.LookAt, .{ .axis = axis });
        const tip = one.limb.tip();
        c.target = pose.placeAt(c.target, tip, .{ .position = one.limb.ahead(axis), .rotation = tip.rotation });
    }

    fn give(one: *const Change, comptime T: type, value: T) !void {
        const to = try one.a.create(T);
        to.* = value;
        one.chain.solver = .from(to);
    }

    /// Puts a `TwoBone`'s pole where the limb bends now.
    fn bendTo(one: *const Change) !void {
        const now: W.TwoBone = if (one.chain.solver.as(W.TwoBone)) |x| x.* else .{};
        try one.give(W.TwoBone, .{ .pole = if (one.limb.bend(one.chain.bones)) |at| .from(one.spot(now.pole.get() orelse one.followed(), at)) else now.pole });
    }
};

/// Where a chain's tip and the bones above it are now.
const Limb = struct {
    bones: []const W.Bone,
    worlds: []const Mat4d,
    at: u32,
    metre: f64,

    /// Valid until `v` is dropped.
    fn of(scene: W.Scene, v: W.SceneView, entity: W.EntityId, id: W.PartId) ?Limb {
        const bones = pose.bonesOf(scene, v, entity);
        const worlds = pose.worldsOf(scene, v, entity);
        if (worlds.len != bones.len) return null;
        return .{ .bones = bones, .worlds = worlds, .at = pose.indexOf(bones, id) orelse return null, .metre = v.worldOf(entity).unitsPerMetre };
    }

    fn tip(p: *const Limb) W.Transform {
        return .{ .position = p.worlds[p.at].getTranslation(), .rotation = p.worlds[p.at].rotation() };
    }

    /// Where the last `count` bones bend toward, or sideways if they're straight.
    fn bend(p: *const Limb, count: u32) ?Vec3d {
        const middle = p.bones[p.at].parent.get() orelse return null;
        var top = p.bones[middle].parent.get() orelse return null;
        for (3..@max(count, 3)) |_| top = p.bones[top].parent.get() orelse break;
        const root = p.worlds[top].getTranslation();
        const line = p.worlds[p.at].getTranslation().sub(root);
        const long = line.length();
        if (long < 1e-6) return null;
        const way = line.scale(1 / long);
        const at = p.worlds[middle].getTranslation();
        const off = at.sub(root);
        const out = off.sub(way.scale(off.dot(way)));
        return at.add((if (out.length() > long * 1e-3) out.normalize() else beside(way)).scale(long * 0.5));
    }

    /// The axis of the bone that points closest to its child, or forward.
    fn aim(p: *const Limb) W.IkAxis {
        const here = p.worlds[p.at];
        for (p.bones, p.worlds) |*b, world| {
            if (b.parent.get() != p.at) continue;
            const undo = here.inverse() orelse break;
            return nearestAxis(undo.transformDir(world.getTranslation().sub(here.getTranslation())));
        }
        return .z;
    }

    /// A metre along `axis`.
    fn ahead(p: *const Limb, axis: W.IkAxis) Vec3d {
        const here = p.worlds[p.at];
        return here.getTranslation().add(here.transformDir(wayOf(axis)).normalize().scale(p.metre));
    }
};

/// At right angles to `way`, which has length 1.
fn beside(way: Vec3d) Vec3d {
    return (if (@abs(way.x) < 0.9) Vec3d.unit_x else Vec3d.unit_y).cross(way).normalize();
}

fn wayOf(axis: W.IkAxis) Vec3d {
    return switch (axis) {
        .minusX => Vec3d.unit_x.neg(),
        .y => Vec3d.unit_y,
        .minusY => Vec3d.unit_y.neg(),
        .z => Vec3d.unit_z,
        .minusZ => Vec3d.unit_z.neg(),
        else => Vec3d.unit_x,
    };
}

fn nearestAxis(way: Vec3d) W.IkAxis {
    const x = @abs(way.x);
    const y = @abs(way.y);
    const z = @abs(way.z);
    if (x >= y and x >= z) return if (way.x >= 0) .x else .minusX;
    if (y >= z) return if (way.y >= 0) .y else .minusY;
    return if (way.z >= 0) .z else .minusZ;
}

fn addAll(x: *Ik, solver: u64) !void {
    const s = x.solverOf(solver) orelse return;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(pose.Edit) = .empty;
    for (x.bare, 0..) |b, i| {
        var c: W.IkChain = .{ .tip = b.tip, .bones = @min(s.usual(), b.most) };
        const one: Change = .{ .of = x, .a = a, .view = v, .entity = b.entity, .index = i, .most = b.most, .limb = Limb.of(scene, v, b.entity, b.tip) orelse continue, .chain = &c };
        try one.start(solver);
        try edits.append(a, .{ .entity = b.entity, .to = .{ .chain = c } });
    }
    try pose.write(x.a, scene, edits.items);
}

fn setEnabled(one: *Chained, on: bool) void {
    one.of.changeOnly(&.{one}, on, struct {
        fn by(is_on: bool, x: *const Change) !void {
            x.chain.enabled = is_on;
        }
    }.by);
}

/// For each in `chosen`.
fn change(x: *Ik, context: anytype, comptime by: fn (@TypeOf(context), *const Change) error{OutOfMemory}!void) void {
    x.changeOnly(x.chosen, context, by);
}

fn changeOnly(x: *Ik, chains: []const *Chained, context: anytype, comptime by: fn (@TypeOf(context), *const Change) error{OutOfMemory}!void) void {
    x.write(chains, context, by) catch |err| std.log.warn("can't change the IK: {t}", .{err});
    x.steps.did("IK");
}

fn write(x: *Ik, chains: []const *Chained, context: anytype, comptime by: fn (@TypeOf(context), *const Change) error{OutOfMemory}!void) !void {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: std.ArrayList(pose.Edit) = .empty;
    for (chains, 0..) |one, i| {
        var c = pose.ikOf(scene, v, one.entity, one.tip) orelse continue;
        try by(context, &.{ .of = x, .a = a, .view = v, .entity = one.entity, .index = i, .most = one.most, .limb = Limb.of(scene, v, one.entity, one.tip) orelse continue, .chain = &c });
        try edits.append(a, .{ .entity = one.entity, .to = .{ .chain = c } });
    }
    try pose.write(x.a, scene, edits.items);
}

fn setSolver(x: *Ik, to: i64) void {
    if (to < 0 or to >= x.solvers.len) return;
    x.change(&x.solvers[@intCast(to)], struct {
        fn by(solver: *const Solver, one: *const Change) !void {
            const c = one.chain;
            const was = typeOf(c).hash;
            if (was == solver.id or solver.fewest > one.most) return;
            const target = c.target;
            try one.start(solver.id);
            // The tip still reaches the target
            const look = W.LookAt.skry_type.hash;
            if (was != look and solver.id != look) c.target = target;
            if (c.bones < solver.fewest or c.bones > solver.most or was == look) c.bones = solver.usual();
            c.bones = @min(c.bones, one.most);
        }
    }.by);
}

/// Keeps the target in place, or starts over on the animation.
fn setWith(x: *Ik, to: i64) void {
    const with: With = switch (to) {
        @backingInt(With.animation) => .animation,
        @backingInt(With.character) => .character,
        @backingInt(With.world) => .world,
        else => return,
    };
    x.change(with, struct {
        fn by(w: With, one: *const Change) !void {
            if (w == .animation) return if (!pose.isOnTip(one.chain)) try one.start(typeOf(one.chain).hash);
            one.chain.target = moved(one, true, one.chain.target, if (w == .world) .{ .on = .from(W.game_entity) } else one.followed());
        }
    }.by);
}

/// `to`, kept in place if it's beside something else than `from`. For a target or a pole.
fn moved(one: *const Change, is_target: bool, from: W.Place, to: W.Place) W.Place {
    if (from.on.get() == to.on.get() and from.part.get() == to.part.get()) return to;
    var out = to;
    // A bone of the previous one
    if (from.on.get() != to.on.get() and from.part.get() == to.part.get()) out.part = .none;
    if (out.on.get() == null and out.part.get() == null) out.part = one.followed().part;
    return one.placed(out, one.whereIs(is_target) orelse return out);
}

fn setTarget(x: *Ik, to: Skry.AnyStruct) void {
    x.change((to.as(W.Place) orelse return).*, struct {
        fn by(place: W.Place, one: *const Change) !void {
            one.chain.target = moved(one, true, one.chain.target, place);
        }
    }.by);
}

fn setSettings(x: *Ik, to: Skry.AnyStruct) void {
    x.change(to, struct {
        fn by(now: Skry.AnyStruct, one: *const Change) !void {
            const was: ?W.Place = if (one.chain.solver.as(W.TwoBone)) |two| two.pole.get() else null;
            one.chain.solver = now;
            const two = now.as(W.TwoBone) orelse return;
            const pole = two.pole.get() orelse return;
            if (was) |from| try one.give(W.TwoBone, .{ .pole = .from(moved(one, false, from, pole)) }) else {
                try one.give(W.TwoBone, .{});
                try one.bendTo();
            }
        }
    }.by);
}

fn setMatched(x: *Ik, on: bool) void {
    x.change(on, struct {
        fn by(is_on: bool, one: *const Change) !void {
            const c = one.chain;
            if (c.turnsTip == is_on) return;
            c.turnsTip = is_on;
            if (!is_on) return;
            // So nothing turns
            if (pose.isOnTip(c)) {
                c.target.rotation = .identity;
                return;
            }
            const at = one.whereIs(true) orelse return;
            c.target = one.placed(c.target, .{ .position = at.position, .rotation = one.limb.tip().rotation });
        }
    }.by);
}

fn poleFromBend(x: *Ik) void {
    x.change({}, struct {
        fn by(_: void, one: *const Change) !void {
            try one.bendTo();
        }
    }.by);
}

fn bake(x: *Ik) void {
    x.end(true);
    x.steps.did("Bake IK");
}

fn remove(x: *Ik) void {
    x.end(false);
    x.steps.did("Remove IK");
}

fn end(x: *Ik, bakes: bool) void {
    for (x.chosen) |one| if (!bakes or !one.is_rigs) x.endOne(one, bakes) catch |err| std.log.warn("{s}'s IK can't be {s}: {t}", .{ one.name, if (bakes) "baked" else "removed", err });
}

fn endOne(x: *Ik, one: *const Chained, bakes: bool) !void {
    const a = x.arena.allocator();
    const scene = x.api.scene();
    // Copy it, as Wraith's answer only lasts until the next call
    const baked: ?[]const W.BoneOverride = if (bakes) try a.dupe(W.BoneOverride, (try scene.bakeIk(one.entity, one.tip))) else null;
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    var left: std.ArrayList(W.IkChain) = .empty;
    var to = pose.overrideOf(scene, v, one.entity);
    for (to.chains.slice()) |*c| if (c.tip != one.tip) try left.append(a, c.*);
    to.chains = .from(left.items);
    if (baked) |bones| to.bones = .from(bones);
    // Or its rig's IK would come back
    if (pose.limbOf(scene, v, one.entity, one.tip) != null) to.withoutIk = .from(try std.mem.concat(a, W.PartId, &.{ to.withoutIk.slice(), &.{one.tip} }));
    try pose.set(scene, one.entity, to);
}

const tests = struct {
    const testing = std.testing;

    const leg = [_]W.Bone{
        .{ .id = @fromBackingInt(1), .name = .empty, .parent = .none },
        .{ .id = @fromBackingInt(2), .name = .empty, .parent = .from(0) },
        .{ .id = @fromBackingInt(3), .name = .empty, .parent = .from(1) },
        .{ .id = @fromBackingInt(4), .name = .empty, .parent = .from(2) },
    };

    const way: Mat4d = .transform(.init(10, 0, 0), .fromAxisAngle(.unit_y, 1), .one);

    /// Hip at 2, foot at 0 and knee `knee` ahead, all of it moved by `way`.
    fn legAt(knee: f64) [4]Mat4d {
        var out = [_]Mat4d{ .identity, .translation(.init(0, 2, 0)), .translation(.init(0, 1, knee)), .identity };
        for (&out) |*m| m.* = m.mul(way);
        return out;
    }

    test "a limb bends to where its knee points, or to a side if it's straight" {
        for ([_]f64{ 0.2, 0 }) |knee| {
            const worlds = legAt(knee);
            const p: Limb = .{ .bones = &leg, .worlds = &worlds, .at = 3, .metre = 1 };
            try testing.expect(p.tip().position.approxEql(way.getTranslation(), 1e-4));
            const pole = way.inverse().?.transformPoint(p.bend(3).?);
            if (knee > 0) try testing.expect(pole.approxEql(.init(0, 1, 1.2), 1e-3)) else try testing.expectApproxEqAbs(1, pole.distance(.init(0, 1, 0)), 1e-3);
        }
    }

    test "what looks starts looking where it does" {
        const worlds = legAt(0);
        const p: Limb = .{ .bones = &leg, .worlds = &worlds, .at = 2, .metre = 2 };
        try testing.expectEqual(W.IkAxis.minusY, p.aim());
        try testing.expect(p.ahead(p.aim()).approxEql(way.transformPoint(.init(0, -1, 0)), 1e-4));
    }

    test withOf {
        const all = [_]struct { With, W.Place }{
            .{ .animation, .{ .part = .from(leg[3].id) } },
            .{ .character, .{ .part = .from(leg[0].id) } },
            .{ .world, .{ .on = .from(W.game_entity) } },
            .{ .other, .{ .part = .from(leg[2].id) } },
            .{ .other, .{ .on = .from(@as(W.EntityId, @fromBackingInt(5))) } },
        };
        for (all) |x| try testing.expectEqual(x[0], withOf(&leg, &.{ .tip = leg[3].id, .target = x[1] }));
    }
};

test {
    _ = tests;
}
