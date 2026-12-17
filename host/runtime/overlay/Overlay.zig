//! Everything over the game: the bar, panels, toasts and drawings. Uses the plugin API with an empty id.

const std = @import("std");
const wraith = @import("wraith");
const Plugin = @import("../Plugin.zig");
const PluginSkry = @import("../PluginSkry.zig");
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

/// Its entry among the plugins, from `start`. Every plugin can see its settings.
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

/// Shows it, before any plugin's loaded. Should it fail, nothing's over the game.
pub fn start(o: *Overlay, host: Plugin.Host) !void {
    const p = try load(host);
    errdefer p.unload();
    o.place = p;
    errdefer o.place = null;
    o.pictures.start(p.lifetime.things.api);
    errdefer o.pictures.stop();
    var opening: Opening = .{ .of = o };
    p.lifetime.tasks.runHere(&opening, Opening.run);
    o.screen = try opening.result;
}

fn load(host: Plugin.Host) !*Plugin {
    const a = host.a;
    var why: []const u8 = "";
    defer a.free(why);
    errdefer if (why.len > 0) host.log.write(.err, scope, why);
    var skry: PluginSkry = .{ .id = "", .targets = null };
    defer skry.deinit();
    const sources = try skry.read(host.fibers.io(), &.{}, null, a, &why);
    defer sources.unref();
    const checked = try sources.check(null);
    defer checked.unref();
    return Plugin.load(host, .{ .id = "", .title = "Wraith", .code = .none, .checked = checked, .problem = .{ a, &why } });
}

const scope = "wraith.overlay";

const Opening = struct {
    of: *Overlay,
    result: anyerror!*Screen = error.Failed,

    fn run(x: *Opening) void {
        defer Tasks.letGo();
        x.result = Screen.open(x.of, x.of.place.?.lifetime.things.api);
    }
};

/// Once every plugin's unloaded. In a task, or on a thread that may block.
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
    p.unload();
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
