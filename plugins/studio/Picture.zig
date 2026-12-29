//! The live game in Studio's window, from its camera or a picked one, with tools in its corners and the camera under it. Hold the right button on it to fly.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const tipped = @import("lib_view").keys.tipped;
const wraith = @import("wraith");
const Camera = @import("Camera.zig");
const Commands = @import("Commands.zig");
const Mover = @import("Mover.zig");
const Handles = @import("Handles.zig");
const Marks = @import("Marks.zig");
const Screen = @import("Screen.zig");
const Views = @import("Views.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const Picture = @This();

api: W.Api,
mover: *Mover,
camera: *Camera,
commands: *Commands,
marks: *Marks,
handles: *Handles,
tool: W.Tool,
panel: W.DockPanel,

screen: Screen,
views: Views,

/// The mouse, while the camera's flown with it.
held: W.HeldMouse = .none,

/// When it's still again after the wheel moved it with no button held, by `Time.real`.
scrolls_till: ?f64 = null,

pub fn open(p: *Picture, api: W.Api, tool: W.Tool, mover: *Mover, camera: *Camera, commands: *Commands, marks: *Marks, handles: *Handles) void {
    p.* = .{ .api = api, .mover = mover, .camera = camera, .commands = commands, .marks = marks, .handles = handles, .tool = tool, .screen = .{ .a = commands.a, .api = api }, .views = .{ .a = commands.a, .api = api, .tool = tool }, .panel = tool.add(.{ .key = .from("picture"), .title = .from("View"), .icon = .from("monitor") }, .init(p, build)) };
}

/// Once nothing's drawn any more.
pub fn close(p: *Picture) void {
    p.letGo();
    p.panel.drop();
    p.screen.close();
    p.views.close();
}

fn build(p: *Picture, all: Ui.View) void {
    if (p.screen.open("picture")) {
        p.marks.showIn(p.screen.live);
        if (p.handles.gizmo.table != null) p.screen.live.show(p.handles.gizmo.asWorldDrawing(), true);
    }
    const both = all.with(.{ .spacing = 0 }).column();
    // So the corners' contents don't cover the camera's line
    const ui = both.with(.{ .key = .from("picture"), .spacing = 0 }).column();
    ui.canvas(0, .init(p, draw));
    const corner = ui.with(.{ .key = .from("tools"), .spacing = 6 }).over(.topLeft).row();
    p.tools(corner.with(.{ .key = .from("buttons"), .spacing = 2 }).column());
    const seen = ui.with(.{ .key = .from("seen") }).over(.topRight).row();
    p.from(seen);
    seen.with(.{ .key = .from("fps") }).live(1, .init(p, rate));
    if (p.screen.live.table != null) p.screen.live.drawings(seen.with(.{ .key = .from("shown"), .icon = .from("eye"), .tip = .from("What to draw in the picture") }).menu("Shown"));
    if (p.handles.up.load(.acquire)) p.axes(ui.with(.{ .key = .from("axes") }).over(.bottomLeft).row());
    const line = both.with(.{ .key = .from("camera"), .padding = 6, .spacing = 8 }).flow();
    p.camera.strip(line);
    p.commands.flying(line);
}

/// Which camera it's from. The game's own is there as "Game".
fn from(p: *Picture, ui: Ui.View) void {
    if (!p.api.cameras().canShow()) return;
    const choice = ui.with(.{ .key = .from("camera"), .width = 160, .tip = .from("The camera to look through and move") });
    p.screen.list(choice, p.mover.pickedCamera(), if (p.commands.now.can_add) "New camera" else null, p, choose) catch std.log.warn("out of memory for the list of cameras", .{});
    ui.with(.{ .key = .from("new view"), .icon = .from("picture-in-picture-2"), .tip = .from("Open this camera in a new window") }).button("", .init(p, addView));
}

fn choose(p: *Picture, at: u32) void {
    switch (p.screen.choiceAt(at)) {
        .game => p.mover.choose(null),
        .camera => |x| p.mover.choose(x),
        .last => p.commands.addShown(),
    }
}

fn addView(p: *Picture) void {
    p.views.add(p.mover.pickedCamera()) catch |err| std.log.warn("can't open another view: {t}", .{err});
}

fn tools(p: *Picture, ui: Ui.View) void {
    ui.with(.{ .key = .from("pick"), .icon = .from("crosshair"), .on = p.marks.picking.load(.acquire) and !p.marks.for_orbit.load(.acquire), .marked = true, .tip = .from("Click something in the picture or the game to select it. [[key:Ctrl]] adds or removes. [[key:Escape]] stops. Turn off to select bones") }).button("", .init(p, pick));
    if (!p.handles.up.load(.acquire)) return;
    const mode = p.handles.mode.load(.acquire);
    var said: std.heap.ArenaAllocator = .init(p.commands.a);
    defer said.deinit();
    const now = &p.commands.keys.now;
    inline for (modes) |m| ui.with(.{ .key = .from(m.icon), .icon = .from(m.icon), .on = mode == m.mode, .marked = true, .tip = .from(tipped(said.allocator(), m.tip, @field(now, m.key).slice()) catch m.tip) }).button("", .init(p, m.pick));
}

const modes = .{
    .{ .mode = W.GizmoMode.move, .key = "move", .icon = "move-3d", .pick = sets(.move), .tip = "Move" },
    .{ .mode = W.GizmoMode.rotate, .key = "rotate", .icon = "rotate-3d", .pick = sets(.rotate), .tip = "Turn" },
    .{ .mode = W.GizmoMode.scale, .key = "scale", .icon = "scale-3d", .pick = sets(.scale), .tip = "Scale" },
};

fn sets(comptime mode: W.GizmoMode) fn (*Picture) void {
    return struct {
        fn set(p: *Picture) void {
            p.handles.mode.store(mode, .release);
        }
    }.set;
}

/// Chooses the gizmo's axes.
fn axes(p: *Picture, ui: Ui.View) void {
    const now = p.handles.alignment.load(.acquire);
    const joined = ui.with(.{ .key = .from("align"), .spacing = 0 }).row();
    inline for (.{
        .{ Handles.Align.world, "World", "Align the gizmo to the world" },
        .{ Handles.Align.local, "Local", "Align the gizmo to the selection" },
        .{ Handles.Align.parent, "Parent", "Align the gizmo to the parent" },
    }) |one| joined.with(.{ .key = .from(one[1]), .size = .small, .on = now == one[0], .tip = .from(one[2]) }).button(one[1], .init(p, aligns(one[0])));
    ui.with(.{ .key = .from("around"), .size = .small, .icon = .from("circle-dot"), .on = p.handles.around.load(.acquire), .tip = .from("Rotate and scale everything around its shared center") }).button("", .init(p, toggleAround));
    ui.with(.{ .key = .from("snap"), .size = .small, .icon = .from("magnet"), .on = p.handles.snaps.load(.acquire), .marked = true, .tip = .from("Snap. Hold [[key:Ctrl]] to switch") }).button("", .init(p, toggleSnap));
}

fn aligns(comptime to: Handles.Align) fn (*Picture) void {
    return struct {
        fn set(p: *Picture) void {
            p.handles.alignment.store(to, .release);
        }
    }.set;
}

fn toggleAround(p: *Picture) void {
    p.handles.around.store(!p.handles.around.load(.acquire), .release);
}

fn toggleSnap(p: *Picture) void {
    p.handles.snaps.store(!p.handles.snaps.load(.acquire), .release);
}

/// The game's, which is how often the picture's new.
fn rate(p: *Picture, ui: Ui.View) void {
    var text: [32]u8 = undefined;
    ui.with(.{ .tone = .success, .size = .small }).text(std.fmt.bufPrint(&text, "Live {d:.0} fps", .{p.api.time().frames().stats().fps}) catch "Live");
}

/// The camera's keys, and the gizmo's, except while the same keys fly.
fn keys(p: *Picture, d: Ui.Draw) void {
    if (p.held.table == null and d.pressed(p.commands.keys.now.orbit.slice())) p.commands.focus();
    if (p.held.table != null or !p.handles.up.load(.acquire)) return;
    inline for (modes) |m| if (d.pressed(@field(p.commands.keys.now, m.key).slice())) p.handles.mode.store(m.mode, .release);
    if (d.pressed(p.commands.keys.now.@"align".slice())) p.handles.alignment.store(switch (p.handles.alignment.load(.acquire)) {
        .world => .local,
        .local => .parent,
        .parent => .world,
    }, .release);
}

fn pick(p: *Picture) void {
    const is_on = p.marks.picking.load(.acquire) and !p.marks.for_orbit.load(.acquire);
    p.marks.for_orbit.store(false, .release);
    p.marks.setPicking(!is_on);
}

fn draw(p: *Picture, d: Ui.Draw, room: Vec2f) void {
    const shown = p.screen.draw(d, room, p.mover.pickedCamera()) orelse return p.letGo();
    const mouse = d.area(1, shown.at, shown.size);
    p.marks.ctrl.store(mouse.ctrl, .release);
    if (p.marks.picking.load(.acquire) and d.pressed(fixed("Escape").slice())) p.marks.setPicking(false);
    p.keys(d);
    p.look(mouse);
}

fn look(p: *Picture, mouse: Ui.Area) void {
    if (p.held.table == null) {
        if (!mouse.right) return p.scroll(mouse);
        p.held = p.api.windows().holdMouse();
        if (p.held.table == null) return;
        p.scrolls_till = null;
        p.mover.aim(true);
        return;
    }
    if (!p.api.windows().mouse().buttons.right) return p.letGo();
    const by = p.held.moved();
    p.mover.dragged(@floatFromInt(by.x), @floatFromInt(by.y), -mouse.wheel);
}

/// Closer and further with only the wheel, flown for as long as that takes.
fn scroll(p: *Picture, mouse: Ui.Area) void {
    const now = p.api.time().real();
    if (mouse.wheel != 0 and p.marks.step(mouse.wheel)) return;
    if (mouse.over and mouse.wheel != 0 and p.mover.isPossible()) {
        p.mover.aim(true);
        p.mover.scroll(-mouse.wheel);
        p.scrolls_till = now + p.mover.settles() + 0.1;
    } else if (p.scrolls_till) |till| if (now >= till) p.letGo();
}

/// It's parked where it is, unless it was flying already.
pub fn letGo(p: *Picture) void {
    if (p.held.table == null and p.scrolls_till == null) return;
    p.held.drop();
    p.held = .none;
    p.scrolls_till = null;
    p.mover.aim(false);
}
