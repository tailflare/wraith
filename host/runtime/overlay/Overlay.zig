//! Everything over the game: the bar, panels, toasts and drawings. Uses the plugin API as the host's plugin.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Plugin = @import("../Plugin.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Bar = @import("Bar.zig");
const Hides = @import("Hides.zig");
const Layers = @import("Layers.zig");
const PanelWindows = @import("PanelWindows.zig");
const PictureDrawings = @import("PictureDrawings.zig");
const Screen = @import("Screen.zig");
const Toasts = @import("Toasts.zig");
const W = wraith.Wraith;

const Overlay = @This();

a: std.mem.Allocator,
bar: Bar,
toasts: Toasts,
panels: PanelWindows,
layers: Layers,
pictures: PictureDrawings,
hides: Hides,

/// The player's, for its windows and every tool.
opacity: os.atomic.Value(f32) = .init(1),

/// The host's plugin, from `start`.
place: ?*Plugin = null,

screen: ?*Screen = null,

pub fn init(a: std.mem.Allocator) Overlay {
    return .{ .a = a, .bar = .{ .a = a }, .toasts = .init(a), .panels = .{ .a = a }, .layers = .{ .a = a }, .pictures = .{ .a = a }, .hides = .{ .a = a } };
}

/// Once it's stopped and no plugin's left.
pub fn deinit(o: *Overlay) void {
    o.bar.deinit();
    o.toasts.deinit();
    o.panels.deinit();
    o.layers.deinit();
    o.pictures.deinit();
    o.hides.deinit();
}

/// Shows it as `p`, the host's plugin, before any other's loaded. Should it fail, nothing's over the game.
pub fn start(o: *Overlay, p: *Plugin) !void {
    o.place = p;
    errdefer o.place = null;
    o.pictures.start(p.lifetime.things.api);
    errdefer o.pictures.stop();
    var opening: Opening = .{ .of = o };
    p.lifetime.tasks.runHere(&opening, Opening.run);
    o.screen = try opening.result;
}

const Opening = struct {
    of: *Overlay,
    result: anyerror!*Screen = error.Failed,

    fn run(x: *Opening) void {
        defer Tasks.letGo();
        x.result = Screen.open(x.of, x.of.place.?.lifetime.things.api);
    }
};

/// Once every other plugin's unloaded, before the host's is. In a task, or on a thread that may block.
pub fn stop(o: *Overlay) void {
    const p = o.place orelse return;
    if (o.screen) |s| p.lifetime.tasks.runHere(s, struct {
        fn run(x: *Screen) void {
            defer Tasks.letGo();
            x.close();
        }
    }.run);
    o.screen = null;
    o.pictures.stop();
    o.place = null;
    o.panels.forget();
}

/// `things`' plugin is unloading.
pub fn leave(o: *Overlay, things: *Things) void {
    o.toasts.leave(things);
}

/// The player's opened the bar, which ends what hides it.
pub fn toggleBar(o: *Overlay) void {
    if (o.hides.end()) o.bar.openWith(.main) else o.bar.change(Bar.Shown.toggled);
}

pub fn toggleDeveloperBar(o: *Overlay) void {
    if (o.hides.end()) o.bar.openWith(.both) else o.bar.change(Bar.Shown.developerToggled);
}

/// A plugin's `Things`, as its `Wraith.Overlay`.
pub const Api = opaque {
    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    pub fn add(x: *Api, layer: W.OverlayLayer, function: Layers.Draw) wraith.Skry.Owned {
        return Layers.addDrawer(x.things(), layer, function);
    }

    pub fn world(x: *Api, options: W.WorldDrawingOptions, function: Layers.WorldDrawing.Draw) W.WorldDrawing {
        return Layers.addWorld(x.things(), options, function);
    }

    pub fn gizmo(x: *Api, options: W.GizmoOptions, moved: Layers.Gizmo.Moved) W.Gizmo {
        return Layers.addGizmo(x.things(), options, moved);
    }

    pub fn hide(x: *Api, ended: Tasks.Work) wraith.Skry.Owned {
        return Hides.add(x.things(), ended);
    }

    pub fn putWindowsBack(x: *Api) void {
        const t = x.things();
        t.display.places.reset(t.settings.store.chosen);
    }
};

test {
    _ = Bar;
    _ = Hides;
    _ = Layers;
    _ = PanelWindows;
    _ = PictureDrawings;
    _ = Screen;
    _ = Toasts;
    _ = @import("DevBar.zig");
    _ = @import("tests.zig");
}
