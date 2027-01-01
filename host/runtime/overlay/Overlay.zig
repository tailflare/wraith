//! Everything over the game: the bar, panels, toasts and drawings. Uses the plugin API, as the host's plugin.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Plugin = @import("../Plugin.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Bar = @import("Bar.zig");
const Hides = @import("Hides.zig");
const Layers = @import("Layers.zig");
const OtherUi = @import("../input/Input.zig").OtherUi;
const PanelWindows = @import("PanelWindows.zig");
const PictureDrawings = @import("PictureDrawings.zig");
const Screen = @import("Screen.zig");
const Skeletons = @import("Skeletons.zig");
const Toasts = @import("Toasts.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Overlay = @This();

a: std.mem.Allocator,
bar: Bar,
toasts: Toasts,
panels: PanelWindows,
layers: Layers,
pictures: PictureDrawings,
skeletons: Skeletons,
hides: Hides,

/// For the player's windows and every tool.
opacity: os.atomic.Value(f32) = .init(1),

/// The host's plugin, set by `start`.
place: ?*Plugin = null,

screen: ?*Screen = null,

pub fn init(a: std.mem.Allocator) Overlay {
    return .{ .a = a, .bar = .{ .a = a }, .toasts = .init(a), .panels = .{ .a = a }, .layers = .{ .a = a }, .pictures = .{ .a = a }, .skeletons = .{ .a = a }, .hides = .{ .a = a } };
}

/// Call once stopped, with no plugins left.
pub fn deinit(o: *Overlay) void {
    o.bar.deinit();
    o.toasts.deinit();
    o.panels.deinit();
    o.layers.deinit();
    o.pictures.deinit();
    o.skeletons.deinit();
    o.hides.deinit();
}

/// Call before loading other plugins. `p` is the host's. If it fails, nothing is drawn over the game.
pub fn start(o: *Overlay, p: *Plugin) !void {
    o.place = p;
    errdefer o.place = null;
    o.pictures.start(p.lifetime.things.api);
    errdefer o.pictures.stop();
    o.skeletons.start(p.lifetime.things.api);
    errdefer o.skeletons.stop();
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

/// Call after every other plugin unloads, before the host's. In a task, or on a thread that may block.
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
    o.skeletons.stop();
    o.place = null;
    o.panels.forget();
}

/// Call when `things`' plugin unloads.
pub fn leave(o: *Overlay, things: *Things) void {
    o.toasts.leave(things);
}

/// For the player. Also ends what hides the bar.
pub fn toggleBar(o: *Overlay) void {
    if (o.hides.end()) o.bar.change(.none, .player) else o.bar.toggle();
}

/// A plugin's `Things`, for its `Wraith.Overlay`.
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

    pub fn drawWorld(x: *Api, on: Ui.Draw, size: math.Vec2f, view: math.Mat4d, projection: math.Mat4d, paint: Layers.Paint) void {
        defer paint.drop();
        var w: Layers.World = .init(&x.things().display.overlay.skeletons, on, size, .{ .view = view, .projection = projection });
        paint.call(.{W.WorldDraw.from(&w)});
    }

    pub fn boneShapes(x: *Api, ui: Ui.View) void {
        x.things().display.overlay.skeletons.list(ui);
    }

    pub fn gizmo(x: *Api, options: W.GizmoOptions, moved: Layers.Gizmo.Moved) W.Gizmo {
        return Layers.addGizmo(x.things(), options, moved);
    }

    pub fn hide(x: *Api, ended: Tasks.Work) wraith.Skry.Owned {
        return Hides.add(x.things(), ended);
    }

    pub fn share(x: *Api) W.OtherUi {
        return .from(OtherUi.create(x.things()) catch return .none);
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
    _ = Skeletons;
    _ = Toasts;
    _ = @import("tests.zig");
}
