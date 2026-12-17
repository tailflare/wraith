//! Baldur's Gate 3. Only its files for now. Uses only its generated code and `skry_rt_zig`, as it's moving to its own repo.

const Assets = @import("Assets.zig");
const Pak = @import("Pak.zig");
const Paks = @import("Paks.zig");
const Tiles = @import("Tiles.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const BaldursGate = struct {
    wraith: W.Api = .none,
    assets: Assets = .{},

    pub fn apiLevel(_: *BaldursGate) u32 {
        return W.api_level;
    }

    pub fn start(g: *BaldursGate, given: W.Api) Skry.Promise(W.StartError) {
        g.wraith = given;
        memory.heap = given.heap();
        g.assets.start(given);
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(@as(W.StartError.Error!void, {}))) catch .none;
    }

    pub fn stop(g: *BaldursGate) Skry.Done {
        g.assets.stop();
        return rt.settled(g.wraith.runtime(), Skry.Done, {}) catch .none;
    }
};

var game: BaldursGate = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&game);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}

test {
    _ = Assets;
    _ = Pak;
    _ = Paks;
    _ = Tiles;
}
