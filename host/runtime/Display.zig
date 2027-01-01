//! The game's frames, sound and input, our windows and tools, and the overlay. One per game.

const std = @import("std");
const Fibers = @import("host_fibers").Fibers;
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const Audio = @import("audio/Audio.zig");
const Graphics = @import("graphics/Graphics.zig");
const Input = @import("input/Input.zig");
const Windows = @import("ui/Windows.zig");
const Editors = @import("ui/Editors.zig");
const Panels = @import("ui/Panels.zig");
const Places = @import("ui/Places.zig");
const Tools = @import("ui/Tools.zig");
const Aliases = @import("ui/Aliases.zig");
const Added = @import("ui/Added.zig");
const Overlay = @import("overlay/Overlay.zig");
const Drawers = @import("drawers/Drawers.zig");
const Details = @import("scene/Details.zig");
const Progress = @import("Progress.zig");
const Providers = @import("Providers.zig");

const Display = @This();

graphics: Graphics,
audio: Audio,
input: Input,
windows: Windows,
overlay: Overlay,
drawers: Drawers,
details: Details,
aliases: Aliases,

/// What plugins add to every tool.
added: Added,

editors: Editors,

/// Where the player leaves its windows.
places: Places,

/// What its plugins provide.
providers: Providers,

/// What its plugins are working on.
progress: Progress.All,

pub const Heaps = struct {
    graphics: std.mem.Allocator,
    audio: std.mem.Allocator,
    input: std.mem.Allocator,
    windows: std.mem.Allocator,
    overlay: std.mem.Allocator,

    /// The same for all of them.
    pub fn of(a: std.mem.Allocator) Heaps {
        return .{ .graphics = a, .audio = a, .input = a, .windows = a, .overlay = a };
    }
};

/// Don't move it after this. Hooks nothing until `start`.
pub fn init(d: *Display, heaps: Heaps, fibers: *Fibers) void {
    d.graphics.init(heaps.graphics, fibers);
    d.audio = .init(heaps.audio);
    d.input.init(heaps.input, fibers);
    d.windows = .{ .a = heaps.windows, .input = &d.input, .loops = .{ .a = heaps.windows } };
    d.overlay = .init(heaps.overlay);
    d.drawers = .init(heaps.overlay);
    d.details = .init(heaps.overlay);
    d.aliases = .init(heaps.overlay);
    d.added = .init(heaps.overlay);
    d.editors = .init(heaps.overlay);
    d.places = .{};
    d.providers = .{ .a = heaps.overlay };
    d.progress = .{};
    d.graphics.input = &d.input;
    d.graphics.layers = &d.overlay.layers;
}

/// Hooks the game's input, then its graphics, like `Graphics.start`.
pub fn start(d: *Display, early: bool, from: ?Reader) !void {
    d.input.start();
    try d.graphics.start(early, from);
}

/// Call once no plugins are left. Fills `out` for the next runtime. False if a call is stuck in a hook.
pub fn deinit(d: *Display, out: ?*Writer) bool {
    d.windows.deinit();
    d.overlay.deinit();
    d.drawers.deinit();
    d.details.deinit();
    d.aliases.deinit();
    d.added.deinit();
    d.editors.deinit();
    d.providers.deinit();
    const silent = d.audio.deinit();
    // Its frames deliver input, so they end first
    return d.graphics.deinit(out) and d.input.deinit() and silent;
}

test {
    _ = Graphics;
    _ = Input;
    _ = Windows;
    _ = Tools;
    _ = Added;
    _ = @import("ui/ToolViews.zig");
    _ = Panels;
    _ = Places;
    _ = Editors;
    _ = Overlay;
    _ = Drawers;
    _ = Providers;
    _ = Progress;
    _ = @import("drawers/PluginDrawers.zig");
}
