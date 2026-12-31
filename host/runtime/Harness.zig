//! The game's display for tests, with plugins on it that are nothing else.

const std = @import("std");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const hook = @import("host_hook");
const wraith = @import("wraith");
const skry_rt = @import("skry_rt");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");
const Searches = @import("game/Searches.zig");
const Display = @import("Display.zig");
const Log = @import("shared_log");
const Api = @import("shared_units");
const Bridges = @import("Bridges.zig");
const Declared = @import("settings/Declared.zig");
const PluginSkry = @import("PluginSkry.zig");
const PluginSettings = @import("settings/PluginSettings.zig");
const Store = @import("settings/Store.zig");
const Chosen = @import("player/Chosen.zig");
const Frames = @import("graphics/Frames.zig");
const PluginPhases = @import("graphics/PluginPhases.zig").PluginPhases;
const Audio = @import("audio/Audio.zig");
const Input = @import("input/Input.zig");
const Windows = @import("ui/Windows.zig");
const Editors = @import("ui/Editors.zig");
const Panels = @import("ui/Panels.zig");
const Tools = @import("ui/Tools.zig");
const Bar = @import("overlay/Bar.zig");
const Overlay = @import("overlay/Overlay.zig");
const Toasts = @import("overlay/Toasts.zig");
const Tasks = @import("Tasks.zig");
const Pacing = @import("time/Pacing.zig");
const Things = @import("Things.zig");
const W = wraith.Wraith;

const Harness = @This();

const a = std.testing.allocator;

fibers: Fibers,
runtime: rt.Runtime,
api: Api,
bridges: Bridges,
display: Display,
log: Log,
chosen: Chosen,
settings: Store,
plugins: [2]Plugin,

pub const Plugin = struct {
    api: *const Api,
    bridges: *Bridges,
    tasks: Tasks,
    things: Things,
    settings: PluginSettings,
    tools_: Tools,
    unloaded: bool = false,

    pub fn unload(p: *Plugin) void {
        if (p.unloaded) return;
        p.unloaded = true;
        p.tasks.cancel();
        p.things.close();
        p.tasks.wait();
        p.things.deinit();
        p.settings.deinit();
    }

    /// Has it keep what the Skry library in `folder` says, and see what `depends` do.
    pub fn declare(p: *Plugin, io: std.Io, folder: []const u8, depends: []const *const PluginSettings) !void {
        var problem: []const u8 = "";
        defer a.free(problem);
        errdefer if (problem.len > 0) std.debug.print("{s}\n", .{problem});
        const checked = try p.check(io, folder);
        defer checked.unref();
        try p.settings.see(try Declared.create(a, p.things.id, "Example", checked, null, a, &problem), depends);
    }

    /// The Skry library in `folder`, the caller's to `unref`.
    pub fn check(p: *Plugin, io: std.Io, folder: []const u8) !*PluginSkry.Checked {
        var problem: []const u8 = "";
        defer a.free(problem);
        errdefer if (problem.len > 0) std.debug.print("{s}\n", .{problem});
        var skry: PluginSkry = .{ .id = p.things.id, .api = p.api, .bridges = p.bridges, .targets = null };
        defer skry.deinit();
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        var why: []const u8 = "";
        errdefer if (why.len > 0) std.debug.print("{s}\n", .{why});
        const name = (try lang.library.manifest(arena.allocator(), io, std.Io.Dir.cwd(), folder, &why)).name;
        const sources = try skry.read(io, &.{.{ .id = "", .name = name, .path = folder }}, null, a, &problem);
        defer sources.unref();
        return sources.check(null);
    }

    pub fn searches(p: *Plugin) W.Searches {
        return .from(@as(*Searches.Api, @ptrCast(&p.things)));
    }

    pub fn watches(p: *Plugin) W.Watches {
        return .from(@as(*@import("game/Watches.zig").Api, @ptrCast(&p.things)));
    }

    pub fn debugger(p: *Plugin) W.Debugger {
        return .from(@as(*@import("game/Debugger.zig").Api, @ptrCast(&p.things)));
    }

    pub fn phases(p: *Plugin) W.Phases {
        return .from(@as(*PluginPhases, @ptrCast(&p.things)));
    }

    pub fn drawing(p: *Plugin) W.Graphics {
        return .from(@as(*Frames.Drawing, @ptrCast(&p.things)));
    }

    pub fn frames(p: *Plugin) W.Frames {
        return .from(&p.things.display.graphics.loop);
    }

    pub fn pacing(p: *Plugin) W.Pacing {
        return .from(@as(*Pacing.PluginPacing, @ptrCast(&p.things)));
    }

    pub fn audio(p: *Plugin) W.Audio {
        return .from(@as(*Audio.Api, @ptrCast(&p.things)));
    }

    pub fn input(p: *Plugin) W.Input {
        return .from(@as(*Input.Api, @ptrCast(&p.things)));
    }

    pub fn windows(p: *Plugin) W.Windows {
        return .from(@as(*Windows.Api, @ptrCast(&p.things)));
    }

    pub fn tools(p: *Plugin) W.Tools {
        return .from(&p.tools_);
    }

    pub fn bar(p: *Plugin) W.Bar {
        return .from(@as(*Bar.Api, @ptrCast(&p.things)));
    }

    pub fn theme(_: *Plugin) W.Theme {
        return .neon;
    }

    pub fn toasts(p: *Plugin) W.Toasts {
        return .from(@as(*Toasts.Api, @ptrCast(&p.things)));
    }

    pub fn panels(p: *Plugin) W.Panels {
        return .from(@as(*Panels.Api, @ptrCast(&p.things)));
    }

    pub fn editors(p: *Plugin) W.Editors {
        return .from(@as(*Editors.Api, @ptrCast(&p.things)));
    }

    pub fn overlay(p: *Plugin) W.Overlay {
        return .from(@as(*Overlay.Api, @ptrCast(&p.things)));
    }
};

pub fn init(h: *Harness, on_fibers: bool) !void {
    h.runtime = .from(try skry_rt.Runtime.create(a));
    try h.fibers.init(a, .{ .workers = 2, .stack = 1 << 20 });
    h.api = try .init(a);
    h.bridges = .{ .a = a };
    h.display.init(.of(a), &h.fibers);
    try h.display.graphics.declare(&h.api.unit, h.api.variant, &h.bridges);
    h.log = .init(a);
    h.chosen = .{ .a = a, .fibers = &h.fibers, .log = &h.log };
    h.settings = .{ .a = a, .chosen = &h.chosen, .log = &h.log, .input = &h.display.input };
    for (&h.plugins, [_][]const u8{ "example.first", "example.second" }) |*p, id| p.* = .{
        .api = &h.api,
        .bridges = &h.bridges,
        .tasks = .{ .a = a, .things = &p.things, .fibers = &h.fibers, .runtime = h.runtime, .on_fibers = on_fibers, .time = try usage.timing.find(id, .task, "") },
        .things = .{ .display = &h.display, .id = id, .tasks = &p.tasks, .settings = &p.settings },
        .settings = .{ .store = &h.settings, .things = &p.things },
        .tools_ = .{ .things = &p.things },
    };
}

pub fn deinit(h: *Harness) void {
    // The second can depend on the first
    h.plugins[1].unload();
    h.plugins[0].unload();
    h.settings.deinit();
    h.chosen.flush();
    h.chosen.deinit();
    if (!h.display.deinit(null) or !hook.deinit()) @panic("a call never left a hook");
    h.fibers.deinit();
    h.bridges.deinit();
    h.api.deinit();
    h.log.deinit();
    Tasks.letGo();
    h.runtime.drop();
}

pub fn phases(h: *Harness) W.Phases {
    return h.plugins[0].phases();
}

/// A frame of the game's, up to showing it.
pub fn frame(h: *Harness) void {
    h.display.input.deliver();
    h.display.graphics.phases.beforePresent();
}

pub fn shown(h: *Harness) void {
    h.display.graphics.phases.afterPresent();
    h.display.input.shown();
}

pub fn present(h: *Harness) void {
    h.frame();
    h.shown();
}
