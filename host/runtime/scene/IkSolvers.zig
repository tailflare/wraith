//! Solves IK chains. Plugins' solvers go before Wraith's own.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const math = @import("lib_math");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Component = @import("Component.zig");
const Field = @import("../settings/Field.zig");
const ik = @import("ik.zig");
const placing = @import("placing.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const Values = @import("../drawers/Values.zig");
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const own = [_][]const u8{ "Wraith.TwoBone", "Wraith.Ccd", "Wraith.Fabrik", "Wraith.LookAt" };

/// For any type, as they share one table.
const Api = W.IkSolvers(Skry.AnyValue);

const Solve = @typeInfo(@TypeOf(Api.add)).@"fn".param_types[2].?;

/// A plugin's `IkSolvers` for one type.
pub const Handle = struct {
    of: *PluginScene,
    type: Stored.Type,

    const table: Api.Table = .{ .add = add, .hide = hide };

    /// For failed calls, with the `PluginScene` as data.
    const nothing: Api.Table = .{ .add = addNothing, .hide = hideNothing };

    pub fn make(p: *PluginScene, T: Skry.TypeId, why: *[]const u8) ByType.Error!Handle {
        const seen, const t = try ByType.typeIn(p.checked, T, why);
        const d = seen.unit.decl(seen.unit.resolved(t).decl);
        if (seen.unit.attribute(d.attributes, "Wraith.IkSolver") == null) return ByType.failed(why, "not an IkSolver");
        if (!Component.isWhole(seen.unit, t)) return ByType.failed(why, "it contains a pointer, function or object, which breaks when the plugin unloads");
        return .{ .of = p, .type = .{ .unit = seen.unit, .variant = seen.variant, .type = t } };
    }

    fn given(self: ?*anyopaque) *Handle {
        return @ptrCast(@alignCast(self));
    }

    fn add(self: ?*anyopaque, by: skry.String, solve: Solve) callconv(.c) Skry.Owned {
        return Added.create(given(self), by.slice(), .{ .solve = solve }) catch |err| {
            if (err == error.OutOfMemory) given(self).of.say("out of memory to add an IK solver", .{});
            solve.drop();
            return .none;
        };
    }

    fn hide(self: ?*anyopaque) callconv(.c) Skry.Owned {
        return Added.create(given(self), "", null) catch |err| {
            if (err == error.OutOfMemory) given(self).of.say("out of memory to hide an IK solver", .{});
            return .none;
        };
    }

    fn addNothing(_: ?*anyopaque, _: skry.String, solve: Solve) callconv(.c) Skry.Owned {
        solve.drop();
        return .none;
    }

    fn hideNothing(_: ?*anyopaque) callconv(.c) Skry.Owned {
        return .none;
    }
};

pub fn of(p: *PluginScene, T: Skry.TypeId) Api {
    return if (p.ik_solvers.get(p.scene.a, p, T)) |h| .{ .self = h, .table = &Handle.table } else .{ .self = p, .table = &Handle.nothing };
}

const Given = struct {
    solve: Solve,

    pub fn run(g: Given, work: W.IkWork, settings: *const Skry.AnyValue) bool {
        return g.solve.table.?.call(g.solve.self, work, settings);
    }

    pub fn drop(g: Given) void {
        g.solve.drop();
    }
};

/// A solver a plugin added or hid. Guarded by the scene's lock.
pub const Added = struct {
    thing: Things.Thing,
    scene: *Scene,
    type: Stored.Type,

    by: []const u8,

    /// Null to hide it.
    given: ?Things.Callback(Given),

    fn create(h: *Handle, by: []const u8, given: ?Given) error{ OutOfMemory, Closing }!Skry.Owned {
        const s = h.of.scene;
        const things = h.of.things;
        const x = try s.a.create(Added);
        errdefer s.a.destroy(x);
        const said = try s.a.dupe(u8, by);
        errdefer s.a.free(said);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .scene = s, .type = h.type, .by = said, .given = if (given) |g| .init(things, g) else null };
        errdefer if (x.given) |*g| g.forget();
        s.lock.lock();
        defer s.lock.unlock();
        try s.ik_solvers.ensureUnusedCapacity(s.a, 1);
        try things.add(&x.thing);
        s.ik_solvers.insertAssumeCapacity(things.placeIn(s.ik_solvers.items), x);
        return .from(x);
    }

    pub fn drop(x: *Added) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Added);
        {
            x.scene.lock.lock();
            defer x.scene.lock.unlock();
            _ = x.scene.ik_solvers.orderedRemove(std.mem.findScalar(*Added, x.scene.ik_solvers.items, x).?);
        }
        if (x.given) |*g| g.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Added);
        x.scene.a.free(x.by);
        x.scene.a.destroy(x);
    }

    fn name(x: *const Added) []const u8 {
        return nameOf(x.type);
    }
};

fn nameOf(t: Stored.Type) []const u8 {
    return declOf(t).name;
}

fn declOf(t: Stored.Type) *const Unit.Decl {
    return t.unit.decl(t.unit.resolved(t.type).decl);
}

fn limitsOf(t: Stored.Type) ik.Limits {
    const said = t.unit.attribute(declOf(t).attributes, "Wraith.IkSolver") orelse return .{};
    var out: ik.Limits = .{};
    if (Field.number(said, 0)) |n| out.fewest = @max(1, std.math.lossyCast(usize, n));
    if (Field.number(said, 1)) |n| out.most = @max(out.fewest, std.math.lossyCast(usize, n));
    return out;
}

/// The API's own type for one of Wraith's solvers.
fn ownType(s: *const Scene, name: []const u8) ?Stored.Type {
    const c = s.skeleton_override;
    return .{ .unit = c.unit, .variant = c.variant, .type = c.unit.decl(c.unit.find(name) orelse return null).type orelse return null };
}

/// Like `W.SceneView.ikSolverInfos`, in `a`.
pub fn infos(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.IkSolverInfo {
    var all: std.ArrayList(Stored.Type) = .empty;
    for (own) |name| if (ownType(s, name)) |t| try all.append(a, t);
    s.lock.lock();
    defer s.lock.unlock();
    for (s.ik_solvers.items) |x| if (x.given != null and indexOf(all.items, x.name()) == null) try all.append(a, x.type);
    for (s.ik_solvers.items) |x| if (x.given == null) if (indexOf(all.items, x.name())) |i| {
        _ = all.orderedRemove(i);
    }
    const out = try a.alloc(W.IkSolverInfo, all.items.len);
    for (out, all.items) |*to, t| {
        const d = declOf(t);
        const limits = limitsOf(t);
        const first = try dyn.fill.make(a, t.unit, t.variant, t.type);
        Values.begin(a, first) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        const short = d.name[if (std.mem.findScalarLast(u8, d.name, '.')) |i| i + 1 else 0..];
        const label = try Field.labelOf(a, t.unit, d.attributes, short);
        const by = byOf(s, d.name);
        to.* = .{
            .label = .from(if (by.len > 0) try std.fmt.allocPrint(a, "{s} ({s})", .{ label, by }) else try a.dupe(u8, label)),
            .help = .from(try a.dupe(u8, d.doc orelse "")),
            .fewest = std.math.lossyCast(u32, limits.fewest),
            .most = if (limits.most == std.math.maxInt(usize)) .none else .from(std.math.lossyCast(u32, limits.most)),
            .settings = .{ .type = .{ .name = .from(try a.dupe(u8, d.name)), .hash = d.hash }, .value = @ptrCast(first.ptr) },
        };
    }
    return out;
}

/// What the newest solver says it's by. Call with the lock held.
fn byOf(s: *const Scene, name: []const u8) []const u8 {
    var i = s.ik_solvers.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.ik_solvers.items[i];
        if (x.given != null and std.mem.eql(u8, x.name(), name)) return x.by;
    }
    return "";
}

fn indexOf(all: []const Stored.Type, name: []const u8) ?usize {
    return for (all, 0..) |t, i| {
        if (std.mem.eql(u8, nameOf(t), name)) break i;
    } else null;
}

/// An entity whose chains are solved, for `ik.apply`.
pub const Solving = struct {
    scene: *Scene,
    entity: W.EntityId,

    /// What this thread was solving before, as two can reach for each other.
    outer: ?*const Solving = null,

    threadlocal var inside: ?*const Solving = null;

    /// Call `end` after, on the same thread.
    pub fn begin(x: *Solving) void {
        x.outer = inside;
        inside = x;
    }

    pub fn end(x: *Solving) void {
        inside = x.outer;
    }

    fn isSolving(entity: W.EntityId) bool {
        var at = inside;
        while (at) |x| : (at = x.outer) if (x.entity == entity) return true;
        return false;
    }

    const no_pole: W.TwoBone = .{};

    /// The settings with their type, or a default `TwoBone`. Null if its plugin isn't loaded.
    fn found(x: *const Solving, given: *const Skry.AnyStruct) ?dyn.Value {
        const settings: Skry.AnyStruct = if (given.type.hash == 0) .from(&no_pole) else given.*;
        const at = settings.value orelse return null;
        const c = x.scene.skeleton_override;
        const t = c.unit.findStruct(c.variant, settings.type.name.slice(), settings.type.hash) orelse return null;
        return .at(t.unit, t.variant, t.type, @ptrCast(@constCast(at)));
    }

    pub fn limitsOf(x: *const Solving, settings: *const Skry.AnyStruct) ?ik.Limits {
        return IkSolvers.limitsOf(.of(x.found(settings) orelse return null));
    }

    pub fn solve(x: *const Solving, a: Allocator, settings: *const Skry.AnyStruct, w: *ik.Work) error{OutOfMemory}!bool {
        const s = x.scene;
        const value = x.found(settings) orelse return false;
        const name = nameOf(.of(value));
        // Put back for the next one if this one fails
        const before = try a.dupe(math.Mat4d, w.chain);
        defer a.free(before);
        const added = try a.alloc(*Added, count: {
            s.lock.lock();
            defer s.lock.unlock();
            break :count s.ik_solvers.items.len;
        });
        defer a.free(added);
        const n = entered(s, name, added);
        defer for (added[0..n]) |y| y.given.?.leave();
        for (added[0..n]) |y| {
            const as = try Stored.convertedTo(a, s.bridges, value, y.type) orelse continue;
            // `as` can be one of Wraith's answers, which calls by the solver would reuse
            const aside = Answers.setAside();
            defer Answers.restore(aside);
            if (y.given.?.invokeMethod("run", .{ W.IkWork.from(w), @as(*const Skry.AnyValue, @ptrCast(as.ptr)) })) return true;
            @memcpy(w.chain, before);
        }
        const t = ownType(s, name) orelse return false;
        const as = try Stored.convertedTo(a, s.bridges, value, t) orelse return false;
        return ik.solveOwn(a, &.{ .type = .{ .name = .from(name), .hash = declOf(t).hash }, .value = @ptrCast(as.ptr) }, w);
    }

    /// For places that aren't on its own bones, in its world.
    pub fn whereIs(x: *const Solving, a: Allocator, place: W.Place) error{OutOfMemory}!?W.Transform {
        // Its pose may wait for this one
        if (place.part.get() != null and isSolving(place.on.get() orelse x.entity)) return null;
        return placing.whereNow(x.scene, a, x.entity, place);
    }
};

const IkSolvers = @This();

/// The solvers named `name`, newest first. Call `leave` on each `given` after.
fn entered(s: *Scene, name: []const u8, to: []*Added) usize {
    s.lock.lock();
    defer s.lock.unlock();
    var n: usize = 0;
    var i = s.ik_solvers.items.len;
    while (i > 0 and n < to.len) {
        i -= 1;
        const x = s.ik_solvers.items[i];
        if (x.given) |*g| if (std.mem.eql(u8, x.name(), name) and g.enter()) {
            to[n] = x;
            n += 1;
        }
    }
    return n;
}
