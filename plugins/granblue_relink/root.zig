//! Granblue Fantasy: Relink. Uses only its generated code and `skry_rt_zig`, as it's moving to its own repo.

const Actors = @import("Actors.zig");
const Assets = @import("Assets.zig");
const Hud = @import("Hud.zig");
const Packed = @import("Packed.zig");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Skeletons = @import("Skeletons.zig");
const Speed = @import("Speed.zig");
const Steering = @import("Steering.zig");
const Ticks = @import("Ticks.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Granblue = struct {
    wraith: W.Api = .none,
    ticks: Ticks = .{},
    actors: Actors = .{},
    places: Places = .{},
    steering: Steering = .{},
    parents: Parents = .{},
    skeletons: Skeletons = .{},
    posing: Posing = .{},
    speed: Speed = .{},
    hud: Hud = .{},
    assets: Assets = .{},

    pub fn apiLevel(_: *Granblue) u32 {
        return W.api_level;
    }

    pub fn start(g: *Granblue, given: W.Api) Skry.Promise(W.StartError) {
        g.wraith = given;
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(g.open())) catch .none;
    }

    fn open(g: *Granblue) W.StartError.Error!void {
        memory.heap = g.wraith.heap();
        g.ticks.start(g.wraith);
        // Its maps first, as what the game makes is added to them
        g.places.start(g.wraith);
        g.steering.start(g.wraith, &g.places);
        g.parents.start(g.wraith);
        g.skeletons.start(g.wraith, &g.places, &g.posing, &g.parents);
        g.posing.start(g.wraith, &g.places, &g.parents, &g.skeletons);
        g.actors.start(g.wraith, &g.parents, &g.skeletons, &g.posing);
        g.speed.start(g.wraith);
        g.hud.start(g.wraith);
        g.assets.start(g.wraith);
    }

    pub fn stop(g: *Granblue) Skry.Done {
        g.assets.stop();
        g.hud.stop();
        g.speed.stop();
        g.actors.stop();
        g.posing.stop();
        g.skeletons.stop();
        g.parents.stop();
        g.steering.stop();
        g.places.stop();
        g.ticks.stop();
        return rt.settled(g.wraith.runtime(), Skry.Done, {}) catch .none;
    }
};

var granblue: Granblue = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&granblue);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}

test {
    _ = Assets;
    _ = Packed;
    _ = Parents;
    _ = Places;
    _ = Posing;
    _ = Skeletons;
    _ = Steering;
}
