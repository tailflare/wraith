//! The runtime, `wraith_<arch>.dll`: the host, in the game.

const std = @import("std");

pub const std_options: std.Options = .{ .log_level = .info, .logFn = Log.fromStd };
pub const panic = @import("shared_crash").panic;

pub const Log = @import("shared_log");
pub const LogConsole = @import("LogConsole.zig");
pub const crash = @import("crash/handler.zig");
pub const Game = @import("game/Game.zig");
pub const Display = @import("Display.zig");
pub const Plugin = @import("Plugin.zig");
pub const Plugins = @import("Plugins.zig");
pub const Tasks = @import("Tasks.zig");
pub const Usage = @import("Usage.zig");
pub const Runtime = @import("Runtime.zig");

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("skry_dyn");
}

// What loads the runtime calls, by the names the link gives
comptime {
    const L = @import("shared_link").Link;
    @export(&Runtime.wraithInit, .{ .name = std.mem.span(L.initExport) });
    @export(&Runtime.wraithUnload, .{ .name = std.mem.span(L.unloadExport) });
}

test {
    _ = Log;
    _ = LogConsole;
    _ = crash;
    _ = Game;
    _ = Display;
    _ = Plugin;
    _ = @import("entry.zig");
    _ = Plugins;
    _ = @import("settings/Store.zig");
    _ = @import("collections/PluginLists.zig");
    _ = @import("scene/Animation.zig");
    _ = @import("scene/Scene.zig");
    _ = @import("scene/Space.zig");
    _ = @import("types/SkryTypes.zig");
    _ = @import("types/said.zig");
    _ = @import("audio/Audio.zig");
    _ = @import("time/Clocks.zig");
    _ = @import("files/Bytes.zig");
    _ = @import("files/GameFiles.zig");
    _ = @import("files/PluginGameFiles.zig");
    _ = @import("files/paths.zig");
    _ = @import("files/Picking.zig");
    _ = @import("assets/Names.zig");
    _ = @import("assets/Offers.zig");
    _ = @import("assets/PluginAssets.zig");
    _ = @import("files/record.zig");
    _ = @import("Saver.zig");
    _ = Tasks;
    _ = Usage;
    _ = Runtime;
    _ = @import("graphics/PictureCache.zig");
    _ = @import("ui/Choosers.zig");
    _ = @import("graphics/Shaders.zig");
}
