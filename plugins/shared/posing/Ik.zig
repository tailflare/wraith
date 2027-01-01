//! IK for the selected character: lists its chains, adds one ending at the selected bone, and edits the selected ones. Tool's thread only.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const names = @import("../names.zig");
const pose = @import("../scene/pose.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Ik = @This();

a: std.mem.Allocator,
api: W.Api,
selection: W.Selection,
steps: *Steps,

/// Holds everything below, from the last build.
arena: std.heap.ArenaAllocator,

all: []Chained = &.{},

/// The chains in `all` that end at a selected bone.
chosen: []const *Chained = &.{},

/// Selected bones without a chain that could have one.
bare: []const Bare = &.{},

const Chained = struct {
    of: *Ik,
    entity: W.EntityId,
    name: []const u8,
    alias: ?[]const u8,

    /// How many bones it can have.
    most: u32,

    chain: W.IkChain,
};

const Bare = struct { entity: W.EntityId, tip: W.PartId, most: u32 };

const Solver = struct { is: W.IkSolver, title: []const u8, help: []const u8, least: u32, usual: u32 };

const solvers = [_]Solver{
    .{ .is = .twoBone, .title = "Two bones", .help = "For arms and legs. Exact, and bends toward a pole", .least = 3, .usual = 3 },
    .{ .is = .ccd, .title = "CCD", .help = "For any length, like tails and spines. Bends most near the tip", .least = 2, .usual = 3 },
    .{ .is = .fabrik, .title = "FABRIK", .help = "For any length. Bends more evenly than CCD", .least = 2, .usual = 3 },
    .{ .is = .lookAt, .title = "Look at", .help = "Points one bone at the target, like a head or an eye", .least = 1, .usual = 1 },
};

const axes = [_][]const u8{ "+X", "-X", "+Y", "-Y", "+Z", "-Z" };

/// The table's, which scrolls past `most_rows`.
const row_height = 32;
const most_rows = 6;

/// Shown when the selection has different values.
const various = -1;

pub fn init(a: std.mem.Allocator, api: W.Api, selection: W.Selection, steps: *Steps) Ik {
    return .{ .a = a, .api = api, .selection = selection, .steps = steps, .arena = .init(a) };
}

pub fn deinit(x: *Ik) void {
    x.arena.deinit();
}

fn solverOf(is: W.IkSolver) *const Solver {
    for (&solvers) |*s| if (s.is == is) return s;
    return &solvers[0];
}

/// Called each frame, as dragging in the picture also changes it.
pub fn build(x: *Ik, in: Ui.View) void {
    x.describe(in) catch |err| std.log.warn("can't show the IK: {t}", .{err});
}

fn gather(x: *Ik) !void {
    x.all = &.{};
    x.chosen = &.{};
    x.bare = &.{};
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const picks = x.selection.all();
    var all: std.ArrayList(Chained) = .empty;
    var bare: std.ArrayList(Bare) = .empty;
    for (picks, 0..) |pick, n| {
        const bones = pose.bonesOf(scene, v, pick.entity);
        const chains = pose.chainsOf(scene, v, pick.entity);
        const is_again = for (picks[0..n]) |one| {
            if (one.entity == pick.entity) break true;
        } else false;
        if (!is_again) for (chains) |*c| {
            const i = pose.indexOf(bones, c.tip) orelse continue;
            try all.append(a, .{ .of = x, .entity = pick.entity, .name = try a.dupe(u8, bones[i].name.slice()), .alias = try names.aliasOf(a, x.api, W.BoneNames, bones[i].name.slice()), .most = pose.depthOf(bones, i), .chain = c.* });
        };
        const id = pick.part.get() orelse continue;
        if (pose.chainAt(chains, id) != null) continue;
        const most = pose.depthOf(bones, pose.indexOf(bones, id) orelse continue);
        if (most > 0) try bare.append(a, .{ .entity = pick.entity, .tip = id, .most = most });
    }
    x.all = all.items;
    x.bare = bare.items;
    var chosen: std.ArrayList(*Chained) = .empty;
    for (x.all) |*one| for (picks) |pick| {
        if (pick.entity != one.entity or pick.part.get() != one.chain.tip) continue;
        try chosen.append(a, one);
        break;
    };
    x.chosen = chosen.items;
}

fn describe(x: *Ik, in: Ui.View) !void {
    try x.gather();
    const ui = in.with(.{ .spacing = 6 }).column();
    switch (x.api.scene().components(W.SkeletonOverride).applied()) {
        .yes => {},
        .unneeded => return ui.with(.{ .tone = .quiet }).text("This game has nothing to pose."),
        else => return ui.with(.{ .tone = .quiet }).text("Posing isn't supported in this game."),
    }
    if (x.all.len == 0) ui.with(.{ .tone = .quiet }).text("No IK yet. Add some to pose a limb by dragging its end.");
    if (x.all.len > 0) try x.chainTable(ui);
    if (x.bare.len > 0) {
        var most: u32 = std.math.maxInt(u32);
        for (x.bare) |b| most = @min(most, b.most);
        const menu = ui.with(.{ .key = .from("add"), .icon = .from("plus"), .tip = .from("Moves the bones above the selected one to reach a target") }).menu("Add IK");
        inline for (solvers) |s| menu.with(.{ .key = .from(s.title), .enabled = s.least <= most, .tip = .from(s.help) }).command(s.title, &.{}, .init(x, adds(s)));
    } else if (x.chosen.len == 0) ui.with(.{ .tone = .quiet }).text("Select a bone to end at, like a hand or a foot.");
    if (x.chosen.len > 0) try x.settings(ui);
}

/// Every chain. The selected ones are those whose tips are.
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
    in.with(.{ .key = .from("on"), .tip = .from("Enabled") }).toggle("", one.chain.enabled, .init(one, setEnabled));
    names.show(in, one.alias, one.name, .plain);
    in.with(.{ .tone = .soft }).text(solverOf(one.chain.solver).title);
}

/// Selects their tips.
fn choose(x: *Ik, keys: []const u64) void {
    // Otherwise it'd have no character to show the IK of
    if (keys.len == 0) return;
    const picks = x.arena.allocator().alloc(W.Pick, keys.len) catch return;
    for (picks, keys) |*pick, key| {
        if (key >= x.all.len) return;
        const one = &x.all[@intCast(key)];
        pick.* = .{ .entity = one.entity, .part = .from(one.chain.tip) };
    }
    x.selection.set(@as([]const W.Pick, picks));
}

/// What all of `chosen` do. A change is for all of them.
fn settings(x: *Ik, ui: Ui.View) !void {
    const a = x.arena.allocator();
    const first = &x.chosen[0].chain;
    var most: u32 = std.math.maxInt(u32);
    var least: u32 = 1;
    var same_solver = true;
    var same_axis = true;
    var all_bend = true;
    var all_iterate = true;
    var all_look = true;
    var matched: usize = 0;
    var poled: usize = 0;
    for (x.chosen) |one| {
        const c = &one.chain;
        most = @min(most, one.most);
        least = @max(least, solverOf(c.solver).least);
        same_solver = same_solver and c.solver == first.solver;
        same_axis = same_axis and c.axis == first.axis;
        all_bend = all_bend and c.solver == .twoBone;
        all_look = all_look and c.solver == .lookAt;
        all_iterate = all_iterate and (c.solver == .ccd or c.solver == .fabrik);
        matched += @intFromBool(c.rotation.get() != null);
        poled += @intFromBool(c.pole.get() != null);
    }
    const metre = x.metreOf();
    ui.line();
    var choices: std.ArrayList(Ui.Choice) = .empty;
    for (solvers) |s| if (s.least <= most) try choices.append(a, .{ .value = @backingInt(s.is), .label = .from(s.title) });
    ui.with(.{ .key = .from("solver"), .spacing = 4 }).named("Solver").with(.{ .grow = 1, .tip = .from(if (same_solver) solverOf(first.solver).help else "Mixed") }).pick("", @as([]const Ui.Choice, choices.items), if (same_solver) @backingInt(first.solver) else various, .init(x, setSolver));
    if (all_iterate and least < most) try x.numbers(ui, "Bones", "bones", .{ .min = @floatFromInt(least), .max = @floatFromInt(most), .step = 1 }, "Number of bones, counting up from the tip");
    ui.with(.{ .key = .from("space"), .spacing = 4 }).named("Target").with(.{ .grow = 1, .tip = .from("Whether the target moves with the character or stays in the world") }).choice("", &[_]skry.String{ .from("Follow character"), .from("Stay in place") }, @intFromBool(first.space == .world), .init(x, setSpace));
    ui.with(.{ .key = .from("match"), .partly = matched > 0 and matched < x.chosen.len, .tip = .from("Rotate the tip to match the target") }).toggle("Match rotation", matched == x.chosen.len, .init(x, setMatched));
    if (all_bend) {
        const pole = ui.with(.{ .key = .from("pole"), .spacing = 4 }).named("Pole");
        pole.with(.{ .key = .from("has"), .partly = poled > 0 and poled < x.chosen.len, .tip = .from("Which way to bend, like a knee or elbow") }).toggle("", poled == x.chosen.len, .init(x, setPoled));
        if (poled == x.chosen.len) {
            const at = try a.alloc(Vec3d, poled);
            for (at, x.chosen) |*to, one| to.* = one.chain.pole.get().?;
            pole.with(.{ .key = .from("at") }).vectors(@as([]const Vec3d, at), .{ .speed = 0.005 * metre }, .init(x, setPoles));
            pole.with(.{ .key = .from("bend") }).reset("Set to the current bend", .init(x, poleFromBend));
        }
    }
    if (all_look) {
        const ways = try a.alloc(Ui.Choice, axes.len);
        for (ways, axes, 0..) |*to, label, i| to.* = .{ .value = @intCast(i), .label = .from(label) };
        ui.with(.{ .key = .from("axis"), .spacing = 4 }).named("Aim").with(.{ .grow = 1, .tip = .from("Which axis of the bone points at the target") }).pick("", @as([]const Ui.Choice, ways), if (same_axis) @backingInt(first.axis) else various, .init(x, setAxis));
    }
    try x.numbers(ui, "Weight", "weight", .{ .min = 0, .max = 1, .step = 0.01 }, "");
    if (all_iterate) {
        const more = ui.with(.{ .key = .from("advanced"), .size = .small, .folded = true, .spacing = 6 }).section("Advanced");
        try x.numbers(more, "Iterations", "iterations", .{ .min = 1, .max = 100, .step = 1 }, "Maximum tries");
        try x.numbers(more, "Tolerance", "tolerance", .{ .min = 0.0001 * metre, .max = 0.05 * metre, .speed = 0.0001 * metre }, "How close is close enough, in game units");
    }
    const row = ui.with(.{ .key = .from("done"), .spacing = 6 }).row();
    row.with(.{ .key = .from("bake"), .tip = .from("Keep the pose and remove the IK") }).button("Bake", .init(x, bake));
    row.with(.{ .key = .from("remove"), .tip = .from("Remove the IK and its pose") }).button("Remove", .init(x, remove));
}

fn metreOf(x: *const Ik) f64 {
    const v = x.api.scene().view();
    if (v.table == null) return 1;
    defer v.drop();
    return v.worldOf(x.chosen[0].entity).unitsPerMetre;
}

fn numbers(x: *Ik, ui: Ui.View, label: []const u8, comptime field: []const u8, range: Ui.Range, tip: []const u8) !void {
    const values = try x.arena.allocator().alloc(f64, x.chosen.len);
    for (values, x.chosen) |*to, one| {
        const now = @field(one.chain, field);
        to.* = if (@TypeOf(now) == u32) @floatFromInt(now) else now;
    }
    const set = struct {
        fn set(i: *Ik, to: []const f64) void {
            if (to.len != i.chosen.len) return;
            for (i.chosen, to) |one, value| {
                const at = &@field(one.chain, field);
                at.* = if (@TypeOf(at.*) == u32) @intFromFloat(@max(value, 1)) else @floatCast(value);
            }
            i.save();
        }
    }.set;
    ui.with(.{ .key = .from(label), .spacing = 4 }).named(label).with(.{ .grow = 1, .tip = .from(tip) }).numbers("", @as([]const f64, values), range, .init(x, set));
}

/// Where a bone and its limb are now.
const Place = struct {
    bones: []const W.Bone,
    worlds: []const Mat4d,
    at: u32,
    metre: f64,

    /// Valid until `v` is dropped.
    fn of(x: *const Ik, v: W.SceneView, entity: W.EntityId, tip: W.PartId) ?Place {
        const scene = x.api.scene();
        const bones = pose.bonesOf(scene, v, entity);
        const worlds = pose.worldsOf(scene, v, entity);
        if (worlds.len != bones.len) return null;
        return .{ .bones = bones, .worlds = worlds, .at = pose.indexOf(bones, tip) orelse return null, .metre = v.worldOf(entity).unitsPerMetre };
    }

    fn baseIn(p: *const Place, space: W.IkSpace) Mat4d {
        return pose.baseOf(p.worlds, space);
    }

    /// Where a three bone limb bends to, or sideways if it's straight. Null if it isn't a limb.
    fn bend(p: *const Place) ?Vec3d {
        const middle = p.bones[p.at].parent.get() orelse return null;
        const top = p.bones[middle].parent.get() orelse return null;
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
    fn aim(p: *const Place) W.IkAxis {
        const here = p.worlds[p.at];
        for (p.bones, p.worlds) |*b, world| {
            if (b.parent.get() != p.at) continue;
            const undo = here.inverse() orelse break;
            return nearestAxis(undo.transformDir(world.getTranslation().sub(here.getTranslation())));
        }
        return .z;
    }

    /// `c` as it starts with `solver`, with its target where the tip is, so nothing moves.
    fn start(p: *const Place, c: *W.IkChain, solver: *const Solver) void {
        const undo = p.baseIn(c.space).inverse() orelse return;
        const here = p.worlds[p.at];
        c.solver = solver.is;
        c.target = undo.transformPoint(here.getTranslation());
        c.pole = .none;
        if (solver.is == .twoBone) if (p.bend()) |at| {
            c.pole = .from(undo.transformPoint(at));
        };
        if (solver.is != .lookAt) return;
        c.axis = p.aim();
        const ahead = here.transformDir(wayOf(c.axis)).normalize();
        c.target = undo.transformPoint(here.getTranslation().add(ahead.scale(p.metre)));
    }
};

/// At right angles to `way`, which is 1 long.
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

fn adds(comptime solver: Solver) fn (*Ik) void {
    return struct {
        fn add(x: *Ik) void {
            x.addAll(&solver) catch |err| std.log.warn("can't add IK: {t}", .{err});
            x.steps.did("Add IK");
        }
    }.add;
}

fn addAll(x: *Ik, solver: *const Solver) !void {
    const v = x.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    var edits: std.ArrayList(pose.Edit) = .empty;
    for (x.bare) |b| {
        const p = Place.of(x, v, b.entity, b.tip) orelse continue;
        var c: W.IkChain = .{ .tip = b.tip, .bones = @min(solver.usual, b.most), .target = .zero, .rotation = .none, .pole = .none, .tolerance = 0.001 * p.metre };
        p.start(&c, solver);
        try edits.append(x.arena.allocator(), .{ .entity = b.entity, .to = .{ .chain = c } });
    }
    try pose.write(x.a, x.api.scene(), edits.items);
}

fn setEnabled(one: *Chained, on: bool) void {
    one.chain.enabled = on;
    one.of.saveOnly(&.{one});
}

/// What `chosen` are now.
fn save(x: *Ik) void {
    x.saveOnly(x.chosen);
}

fn saveOnly(x: *Ik, chains: []const *Chained) void {
    x.write(chains) catch |err| std.log.warn("can't change the IK: {t}", .{err});
    x.steps.did("IK");
}

fn write(x: *Ik, chains: []const *Chained) !void {
    const edits = try x.arena.allocator().alloc(pose.Edit, chains.len);
    for (edits, chains) |*to, one| to.* = .{ .entity = one.entity, .to = .{ .chain = one.chain } };
    try pose.write(x.a, x.api.scene(), edits);
}

/// Changes each of `chosen` by where it is now.
fn change(x: *Ik, context: anytype, comptime by: fn (@TypeOf(context), *const Place, *Chained) void) void {
    {
        const v = x.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        for (x.chosen) |one| {
            const p = Place.of(x, v, one.entity, one.chain.tip) orelse continue;
            by(context, &p, one);
        }
    }
    x.save();
}

fn setSolver(x: *Ik, to: i64) void {
    for (&solvers) |*s| if (@backingInt(s.is) == to) return x.change(s, struct {
        fn by(solver: *const Solver, p: *const Place, one: *Chained) void {
            const c = &one.chain;
            if (c.solver == solver.is or solver.least > one.most) return;
            const target = c.target;
            const was = c.solver;
            p.start(c, solver);
            // What got to its target still does
            if (was != .lookAt and solver.is != .lookAt) c.target = target;
            if (solver.least == solver.usual or c.bones < solver.least) c.bones = solver.usual;
            c.bones = @min(c.bones, one.most);
        }
    }.by);
}

fn setSpace(x: *Ik, to: u32) void {
    x.change(@as(W.IkSpace, if (to == 1) .world else .entity), struct {
        fn by(space: W.IkSpace, p: *const Place, one: *Chained) void {
            const c = &one.chain;
            if (c.space == space) return;
            const from = p.baseIn(c.space);
            const base = p.baseIn(space);
            const undo = base.inverse() orelse return;
            c.target = undo.transformPoint(from.transformPoint(c.target));
            if (c.pole.get()) |at| c.pole = .from(undo.transformPoint(from.transformPoint(at)));
            if (c.rotation.get()) |q| c.rotation = .from(q.mul(from.rotation()).mul(base.rotation().conjugate()).normalize());
            c.space = space;
        }
    }.by);
}

fn setMatched(x: *Ik, on: bool) void {
    x.change(on, struct {
        fn by(is_on: bool, p: *const Place, one: *Chained) void {
            const c = &one.chain;
            if (!is_on) {
                c.rotation = .none;
            } else if (c.rotation.get() == null) {
                c.rotation = .from(p.worlds[p.at].rotation().mul(p.baseIn(c.space).rotation().conjugate()).normalize());
            }
        }
    }.by);
}

fn setPoled(x: *Ik, on: bool) void {
    x.change(on, struct {
        fn by(is_on: bool, p: *const Place, one: *Chained) void {
            if (!is_on) one.chain.pole = .none else if (one.chain.pole.get() == null) bendTo(p, one);
        }
    }.by);
}

fn poleFromBend(x: *Ik) void {
    x.change({}, struct {
        fn by(_: void, p: *const Place, one: *Chained) void {
            bendTo(p, one);
        }
    }.by);
}

fn bendTo(p: *const Place, one: *Chained) void {
    const undo = p.baseIn(one.chain.space).inverse() orelse return;
    one.chain.pole = .from(undo.transformPoint(p.bend() orelse return));
}

fn setPoles(x: *Ik, to: []const Vec3d) void {
    if (to.len != x.chosen.len) return;
    for (x.chosen, to) |one, at| one.chain.pole = .from(at);
    x.save();
}

fn setAxis(x: *Ik, to: i64) void {
    if (to < 0 or to >= axes.len) return;
    for (x.chosen) |one| one.chain.axis = @fromBackingInt(@intCast(to));
    x.save();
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
    for (x.chosen) |one| x.endOne(one, bakes) catch |err| std.log.warn("{s}'s IK can't be {s}: {t}", .{ one.name, if (bakes) "baked" else "removed", err });
}

fn endOne(x: *Ik, one: *const Chained, bakes: bool) !void {
    const a = x.arena.allocator();
    const scene = x.api.scene();
    // Copy it, as Wraith's answer only lasts until the next call
    const baked: ?[]const W.BoneOverride = if (bakes) try a.dupe(W.BoneOverride, (try scene.bakeIk(one.entity, one.chain.tip))) else null;
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    var left: std.ArrayList(W.IkChain) = .empty;
    for (pose.chainsOf(scene, v, one.entity)) |*c| if (c.tip != one.chain.tip) try left.append(a, c.*);
    try pose.set(scene, one.entity, baked orelse pose.editsOf(scene, v, one.entity), left.items);
}

const tests = struct {
    const testing = std.testing;

    /// A leg without a parent.
    const leg = [_]W.Bone{
        .{ .id = @fromBackingInt(1), .name = .empty, .parent = .none },
        .{ .id = @fromBackingInt(2), .name = .empty, .parent = .from(0) },
        .{ .id = @fromBackingInt(3), .name = .empty, .parent = .from(1) },
        .{ .id = @fromBackingInt(4), .name = .empty, .parent = .from(2) },
    };

    /// From its hip at 2 down to its foot at 0, with its knee `knee` ahead, all of it moved.
    fn legAt(knee: f64) [4]Mat4d {
        const moved: Mat4d = .transform(.init(10, 0, 0), .fromAxisAngle(.unit_y, 1), .one);
        var out = [_]Mat4d{ .identity, .translation(.init(0, 2, 0)), .translation(.init(0, 1, knee)), .identity };
        for (&out) |*m| m.* = m.mul(moved);
        return out;
    }

    test "a chain starts with its target where its tip is, bending as it does" {
        for ([_]f64{ 0.2, 0 }) |knee| {
            const worlds = legAt(knee);
            const p: Place = .{ .bones = &leg, .worlds = &worlds, .at = 3, .metre = 1 };
            var c: W.IkChain = .{ .tip = leg[3].id, .target = .zero, .rotation = .none, .pole = .none };
            p.start(&c, &solvers[0]);
            try testing.expect(c.target.approxEql(.zero, 1e-4));
            const pole = c.pole.get().?;
            if (knee > 0) try testing.expect(pole.approxEql(.init(0, 1, 1.2), 1e-3)) else try testing.expectApproxEqAbs(1, pole.distance(.init(0, 1, 0)), 1e-3);
        }
    }

    test "what looks starts looking where it does" {
        const worlds = legAt(0);
        const p: Place = .{ .bones = &leg, .worlds = &worlds, .at = 2, .metre = 2 };
        var c: W.IkChain = .{ .tip = leg[2].id, .target = .zero, .rotation = .none, .pole = .none };
        p.start(&c, &solvers[3]);
        try testing.expectEqual(W.IkAxis.minusY, c.axis);
        try testing.expect(c.target.approxEql(.init(0, -1, 0), 1e-4));
    }
};

test {
    _ = tests;
}
