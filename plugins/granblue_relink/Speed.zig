//! World speed, through the game's slow rate group that everyone is in, and actor speed, through each actor's own.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Relink = @import("granblue_relink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Speed = @This();

/// The player's party, which everyone else's is inside. The camera uses the one before it, so it isn't slowed.
const everyone = 1;

/// Of normal, 0 while it's paused. Set from a task, and read in the game's update.
ours: f32 = 1,
tasks: W.Tasks = .none,
scene: W.Scene = .none,
heap: W.Heap = .none,
actors: ?*Relink.ActorList = null,

/// Actors with their own speed. Game thread only, like everything below.
paced: ?*Paced = null,

/// How many of the actors have been looked at for a rate of their own, going round.
looked: usize = 0,

update: Relink.updateSlowRates_fn = undefined,

hook: W.Hook = .none,
applied: Skry.Owned = .none,
ranges: Skry.Owned = .none,

const Paced = struct {
    next: ?*Paced,
    entity: W.EntityId,
    speed: f32,

    /// Where it is, once it's been found among the actors, as an entity can be anything.
    actor: ?*Relink.Actor = null,

    /// The game's rate, and ours. Null while the game's is used.
    was: f32 = 1,
    now: ?f32 = null,

    /// Its own again, unless the game's given it another since.
    fn putBack(x: *Paced) void {
        const now = x.now orelse return;
        x.now = null;
        const rate = (x.actor orelse return).rate orelse return;
        if (rate.rate == now) rate.rate = x.was;
    }
};

/// The least the game has a step be.
const least_step = 1e-5;

/// How many actors are looked at in an update, so all of them are within about a second.
const looks = 256;

/// If anything it needs is missing, speeds do nothing, and the log says why.
pub fn start(s: *Speed, given: W.Api) void {
    s.tasks = given.tasks();
    s.scene = given.scene();
    s.heap = given.heap();
    s.actors = Relink.allActors_find();
    _ = s.scene.components(Relink.SlowRateManager).add(W.game_entity, .{});
    s.update = Relink.updateSlowRates_find() orelse return;
    const call = Relink.slowRatesCall_find() orelse return;
    // Replaces the call, as the called function can't be hooked
    s.hook = given.hooks().mid(@intFromPtr(call), .init(s, updating), .{ .replace = 5, .direct = true }).get() catch |err| {
        given.log().write(.err, .from("can't hook the game's slow motion, so its speed can't be changed"));
        given.log().write(.err, .from(rt.explanation(given.runtime(), err)));
        return;
    };
    s.applied = s.scene.components(W.Speed).apply(.init(s, apply));
    s.ranges = s.scene.components(W.SpeedRange).map(.from(readRange), .none);
    _ = s.scene.components(W.SpeedRange).add(W.game_entity, .{});
}

pub fn stop(s: *Speed) void {
    if (s.ranges.table != null) s.ranges.drop();
    if (s.applied.table != null) s.applied.drop();
    // Waits for the current update
    if (s.hook.table != null) s.hook.drop();
    while (s.paced) |x| s.forget(x.entity);
    s.* = .{};
}

/// Applied on the game's thread for actors. Anything without a rate has no `SpeedRange`.
fn apply(s: *Speed, entity: W.EntityId, value: skry.Opt(W.Speed)) !void {
    const given: ?W.Speed = value.get();
    const asked: W.Speed = given orelse .{};
    const to: f32 = if (asked.paused) 0 else @max(asked.simulation, 0);
    if (entity == W.game_entity) return @atomicStore(f32, &s.ours, to, .monotonic);
    s.tasks.enter(W.Update, .before).check() catch return error.Failed;
    defer s.tasks.toWorker().check() catch {};
    if (given == null) return s.forget(entity);
    const x = s.find(entity) orelse new: {
        const x: *Paced = @ptrCast(@alignCast(s.heap.alloc(@sizeOf(Paced), @alignOf(Paced)) orelse return error.Failed));
        x.* = .{ .next = s.paced, .entity = entity, .speed = to };
        s.paced = x;
        break :new x;
    };
    x.speed = to;
}

fn find(s: *Speed, entity: W.EntityId) ?*Paced {
    var at = s.paced;
    while (at) |x| : (at = x.next) if (x.entity == entity) return x;
    return null;
}

fn forget(s: *Speed, entity: W.EntityId) void {
    var at = &s.paced;
    while (at.*) |x| : (at = &x.next) if (x.entity == entity) {
        s.locate(x);
        x.putBack();
        at.* = x.next;
        return s.heap.free(x, @sizeOf(Paced), @alignOf(Paced));
    };
}

fn readRange(_: W.EntityId, into: *W.SpeedRange) bool {
    into.* = .{};
    return true;
}

fn updating(s: *Speed, _: *W.Cpu) void {
    var at = s.paced;
    while (at) |x| : (at = x.next) {
        s.locate(x);
        x.putBack();
    }
    s.updateWorld();
    at = s.paced;
    while (at) |x| : (at = x.next) pace(x);
    s.look();
}

/// The rate's the game's own again once it's gone by it.
fn updateWorld(s: *Speed) void {
    const ours = @atomicLoad(f32, &s.ours, .monotonic);
    if (ours == 1) return s.update();
    const manager = Relink.SlowRateManager.instance_find() orelse return s.update();
    const group = &manager.groups[everyone];
    const rate = group.rate;
    group.rate = rate * ours;
    s.update();
    group.rate = rate;
    group.lastRate = rate;
}

/// Sets its rate too until the next update, as what it holds copies that.
fn pace(x: *Paced) void {
    if (x.speed == 1) return;
    const rate = (x.actor orelse return).rate orelse return;
    x.was = rate.rate;
    rate.rate *= x.speed;
    x.now = rate.rate;
    rate.step = @max(rate.step * x.speed, least_step);
}

/// Finds where it is now, null once it's gone or if it's no actor.
fn locate(s: *Speed, x: *Paced) void {
    const is: ?*Relink.Actor = if (s.scene.fromId(x.entity).get()) |handle| switch (handle.get() orelse return) {
        .pointer => |p| @ptrCast(@alignCast(p)),
        else => null,
    } else null;
    if (is == x.actor) return;
    x.actor = null;
    x.now = null;
    const one = is orelse return;
    for (s.all()) |actor| if (actor == one) {
        x.actor = one;
    };
}

/// It changes only in the game's update.
fn all(s: *const Speed) []const ?*Relink.Actor {
    const list = s.actors orelse return &.{};
    if (list.first == 0) return &.{};
    return @as([*]const ?*Relink.Actor, @ptrFromInt(list.first))[0 .. (list.end - list.first) / @sizeOf(usize)];
}

/// Adds `SpeedRange` to a few actors per update, as they get their rate some time after they're made.
fn look(s: *Speed) void {
    const those = s.all();
    for (0..@min(looks, those.len)) |_| {
        if (s.looked >= those.len) s.looked = 0;
        defer s.looked += 1;
        const actor = those[s.looked] orelse continue;
        if (actor.rate == null) continue;
        _ = s.scene.components(W.SpeedRange).add(s.scene.fromHandle(.of(.{ .pointer = actor })), .{});
    }
}
