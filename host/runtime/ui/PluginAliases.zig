const wraith = @import("wraith");
const Aliases = @import("Aliases.zig");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginAliases = @This();

things: *Things,

fn everyones(p: *PluginAliases) *Aliases {
    return &p.things.display.aliases;
}

fn setOf(p: *PluginAliases, S: Skry.TypeId) ?[]const u8 {
    return ByType.marked(p.things, S, "Wraith.NameSet", "it isn't a NameSet", "aliases");
}

pub fn add(p: *PluginAliases, S: Skry.TypeId, aliases: skry.ConstSlice(W.Alias)) Skry.Owned {
    return .from(p.everyones().add(p.things, p.setOf(S) orelse return .none, aliases.slice()) catch |err| {
        if (err == error.OutOfMemory) p.things.say("out of memory for aliases of {s}", .{S.name.slice()});
        return .none;
    });
}

/// A set nobody added to has no aliases, so `S` isn't checked.
pub fn of(p: *PluginAliases, S: Skry.TypeId, name: skry.String) skry.String {
    return .from(p.everyones().find(Answers.fresh() catch return .empty, S.name.slice(), name.slice()) catch null);
}

pub fn changes(p: *PluginAliases) u64 {
    return p.everyones().changes.load(.acquire);
}
