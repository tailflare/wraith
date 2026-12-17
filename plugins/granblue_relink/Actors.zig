//! The game's actors, as entities in the scene from when they're made until they're freed.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Skeletons = @import("Skeletons.zig");
const Relink = @import("granblue_relink").GranblueRelink;
const W = wraith.Wraith;
const skry = wraith.skry;

const Actors = @This();

created: W.Hook = .none,
freed: W.Hook = .none,

/// There before their detours' first calls.
var create: usize = 0;
var free: usize = 0;
var scene: W.Scene = .none;
var parents: *Parents = undefined;
var skeletons: *Skeletons = undefined;
var posing: *Posing = undefined;

/// If anything it needs is missing, the scene only has the game, and the log says why.
pub fn start(x: *Actors, wraith_: W.Api, under: *Parents, jointed: *Skeletons, posed: *Posing) void {
    parents = under;
    skeletons = jointed;
    posing = posed;
    scene = wraith_.scene();
    const list = Relink.allActors_find() orelse return;
    const creates = Relink.createActor_find() orelse return;
    const frees = Relink.freeActor_find() orelse return;
    const hooks = wraith_.hooks();
    // Direct, as the game makes and frees many at a time
    x.freed = hooks.add(@intFromPtr(frees), @intFromPtr(&onFree), .{ .original = &free, .direct = true }).get() catch |err| return failed(wraith_, err);
    x.created = hooks.add(@intFromPtr(creates), @intFromPtr(&onCreate), .{ .original = &create, .direct = true }).get() catch |err| return failed(wraith_, err);
    // Existing ones, which can only be listed on the game's thread
    const queue = wraith_.phases().queue(W.Update, .before);
    defer queue.drop();
    _ = queue.post(.init(list, addAll));
}

fn failed(wraith_: W.Api, err: anyerror) void {
    wraith_.log().write(.err, .from("can't hook how the game makes and frees objects, so some won't be in the scene"));
    wraith_.log().write(.err, .from(rt.explanation(wraith_.runtime(), err)));
}

pub fn stop(x: *Actors) void {
    for ([_]W.Hook{ x.created, x.freed }) |hook| if (hook.table != null) hook.drop();
    x.* = .{};
}

fn onCreate(system: *u8, name: *skry.String, resource: *u8, info: ?*u8) callconv(.c) ?*Relink.Actor {
    const actor = @as(Relink.createActor_fn, @ptrFromInt(create))(system, name, resource, info) orelse return null;
    add(actor);
    return actor;
}

fn onFree(actor: *Relink.Actor) callconv(.c) void {
    posing.remove(actor);
    parents.remove(actor);
    skeletons.remove(actor);
    scene.removeEntity(.of(.{ .pointer = actor }));
    @as(Relink.freeActor_fn, @ptrFromInt(free))(actor);
}

fn addAll(list: *Relink.ActorList) void {
    var at = list.first;
    while (at < list.end) : (at += @sizeOf(usize)) {
        if (@as(*const ?*Relink.Actor, @ptrFromInt(at)).*) |actor| add(actor);
    }
}

fn add(actor: *Relink.Actor) void {
    const entity = scene.addEntity(.of(.{ .pointer = actor }));
    _ = scene.components(W.Name).add(entity, .{});
    _ = scene.components(W.Transform).add(entity, .{});
    _ = scene.components(W.Bounds).add(entity, .{});
    if (Places.isCharacter(actor)) _ = scene.components(W.Character).add(entity, .{});
    skeletons.add(entity);
    parents.add(actor);
}
