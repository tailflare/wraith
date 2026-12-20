//! Studio's window: the picture in the middle, the scene on the left and details on the right. All on its own thread except `create`, `open`, `close`, `destroy`, `focus` and `settingsChanged`.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Camera = @import("Camera.zig");
const Cast = @import("Cast.zig");
const Commands = @import("Commands.zig");
const Freecam = @import("Freecam.zig");
const Details = @import("Details.zig");
const Handles = @import("Handles.zig");
const Marks = @import("Marks.zig");
const Notices = @import("Notices.zig");
const Picture = @import("Picture.zig");
const Speed = @import("Speed.zig");
const SettingsPage = @import("shared_settings");
const pose = @import("pose.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Window = @This();

a: std.mem.Allocator,
api: W.Api,
freecam: *Freecam,
camera: *Camera,
speed: *Speed,
steps: *Steps,
marks: *Marks,
handles: *Handles,
commands: Commands,

/// None until `open`. Its thread uses it until it ends.
tool: W.Tool = .none,

/// It's not to be asked for any more.
closing: bool = false,

/// For `tool` and `closing`, from other threads.
lock: std.Io.Mutex = .init,

/// Everything below exists, from the first frame.
made: bool = false,

cast: Cast = undefined,
picture: Picture = undefined,
notices: Notices = undefined,
details: Details = undefined,
speed_panel: W.DockPanel = .none,
settings_page: SettingsPage = undefined,
settings_panel: W.DockPanel = .none,

/// Counts the changes to the player's settings, which the camera's sheet and the Settings panel show.
settings: atomic.Value(u32) = .init(0),

/// What it was built with.
shown: ?Shown = null,

const Shown = struct { doing: Freecam.Doing, can: bool, orbits: bool, picking: bool, for_orbit: bool, up: bool, gizmo: W.GizmoMode, alignment: Handles.Align, around: bool, snaps: bool, active: ?W.EntityId, settings: u32 };

const io = @import("shared_builtin").io;

/// Call `destroy` once nothing can `focus` it.
pub fn create(a: std.mem.Allocator, api: W.Api, freecam: *Freecam, camera: *Camera, speed: *Speed, steps: *Steps, marks: *Marks, handles: *Handles) !*Window {
    const w = try a.create(Window);
    w.* = .{ .a = a, .api = api, .freecam = freecam, .camera = camera, .speed = speed, .steps = steps, .marks = marks, .handles = handles, .commands = .{ .a = a, .api = api, .picker = .none, .camera = camera, .speed = speed, .steps = steps, .keys = .init(a) } };
    return w;
}

/// Call once the camera is ready, and `close` before that stops.
pub fn open(w: *Window) !void {
    w.lock.lockUncancelable(io);
    defer w.lock.unlock(io);
    const tool = w.api.tools().add(.{ .key = .from("studio"), .title = .from("Studio"), .icon = .from("clapperboard"), .size = .{ .width = 1440, .height = 860 }, .open = false, .order = 10 }, .init(w, frame));
    if (tool.table == null) return error.Closing;
    w.tool = tool;
}

/// In a task.
pub fn close(w: *Window) void {
    {
        w.lock.lockUncancelable(io);
        defer w.lock.unlock(io);
        w.closing = true;
    }
    if (w.tool.table == null) return;
    // Its thread has ended after this
    w.tool.drop();
    w.tool = .none;
    if (w.made) {
        w.cast.close();
        w.picture.close();
        w.details.close();
        if (w.speed_panel.table != null) w.speed_panel.drop();
        if (w.settings_panel.table != null) w.settings_panel.drop();
        w.settings_page.deinit();
    }
    w.made = false;
}

pub fn destroy(w: *Window) void {
    w.commands.deinit();
    w.a.destroy(w);
}

pub fn focus(w: *Window) void {
    w.lock.lockUncancelable(io);
    defer w.lock.unlock(io);
    if (!w.closing and w.tool.table != null) w.tool.focus();
}

fn frame(w: *Window, seen: bool) void {
    if (!w.made) {
        if (!seen) return;
        // `open` may not have put the tool here yet
        w.lock.lockUncancelable(io);
        defer w.lock.unlock(io);
        w.make();
    }
    w.steps.follow();
    if (!seen) w.marks.setPicking(false);
    w.marks.follow();
    w.handles.follow(seen);
    if (!seen) return w.picture.letGo();
    w.cast.follow();
    if (w.commands.look()) for ([_]W.DockPanel{ w.cast.panel, w.picture.panel, w.details.panel }) |one| if (one.table != null) one.changed();
    const shown: Shown = .{
        .doing = w.freecam.doing.load(.acquire),
        .can = w.freecam.isPossible(),
        .orbits = w.freecam.orbits.load(.acquire),
        .for_orbit = w.marks.for_orbit.load(.acquire),
        .picking = w.marks.picking.load(.acquire),
        .up = w.handles.up.load(.acquire),
        .gizmo = w.handles.mode.load(.acquire),
        .alignment = w.handles.alignment.load(.acquire),
        .around = w.handles.around.load(.acquire),
        .snaps = w.handles.snaps.load(.acquire),
        .active = w.freecam.activeCamera(),
        .settings = w.settings.load(.acquire),
    };
    const new_settings = if (w.shown) |was| was.settings != shown.settings else true;
    if (new_settings) {
        w.commands.keys.read(w.api);
        w.notices.read();
        for ([_]W.DockPanel{ w.cast.panel, w.details.panel, w.settings_panel }) |one| if (one.table != null) one.changed();
    }
    const noticed = w.notices.follow();
    const is_same = if (w.shown) |was| std.meta.eql(was, shown) and !noticed else false;
    if (!is_same and w.picture.panel.table != null) w.picture.panel.changed();
    if (!is_same and w.details.is_cameras and w.details.panel.table != null) w.details.panel.changed();
    w.shown = shown;
    w.details.follow();
}

/// Makes its contents, the first time it's shown.
fn make(w: *Window) void {
    w.commands.picker = w.freecam.picker;
    w.cast.open(w.a, w.api, w.tool, w.freecam.picker, &w.commands);
    w.notices = .{ .api = w.api };
    w.notices.read();
    w.picture.open(w.api, w.tool, w.freecam, w.camera, &w.commands, w.marks, w.handles, &w.notices);
    w.details.open(w.a, w.api, w.tool, w.freecam.picker, &w.cast, w.camera, &w.commands, w.speed, w.steps, w.marks);
    w.speed_panel = w.tool.add(.{ .key = .from("speed"), .title = .from("Speed"), .icon = .from("gauge") }, .init(w.speed, Speed.build));
    w.settings_page = .init(w.a, w.api, "wraith.studio");
    w.settings_panel = w.tool.add(.{ .key = .from("settings"), .title = .from("Settings"), .icon = .from("settings"), .size = .{ .width = 560, .height = 420 } }, .init(&w.settings_page, SettingsPage.build));
    w.tool.bar(.init(w, bar));
    w.tool.status(.init(w, status));
    w.tool.mode(.from("Studio"), .init(w, arrange));
    w.made = true;
}

fn arrange(_: *Window, at: W.Layout) void {
    const all = at.across(0.18);
    put(all, "scene");
    const rest = all.across(0.7);
    const middle = rest.down(0.91);
    put(middle, "picture");
    put(middle, "speed");
    put(rest, "details");
}

fn put(at: W.Layout, key: []const u8) void {
    at.tabs(.from(&[_]wraith.skry.String{.from(key)}));
}

fn bar(w: *Window, ui: Ui.View) void {
    const row = ui.with(.{ .spacing = 0 }).row();
    w.tool.commands(row.menu(.from("Edit")));
    const menu = row.menu(.from("Window"));
    w.tool.panels(menu);
    menu.line();
    menu.command(.from("Reset layout"), .empty, .init(w, putBack));
    menu.with(.{ .key = .from("notices"), .enabled = w.notices.isAnyClosed() }).command(.from("Show hidden notices"), .empty, .init(&w.notices, Notices.showAll));
    menu.command(.from("Close"), .empty, .init(w, hide));
    row.with(.{ .key = .from("left"), .grow = 1 }).text(.empty);
    row.with(.{ .key = .from("on game"), .size = .small, .icon = .from("eye"), .on = w.marks.on_game.load(.acquire), .tip = .from("Draw the same markers over the game") }).button(.from("Show in game"), .init(w, toggleOnGame));
    const settings = w.settings_panel;
    row.with(.{ .key = .from("settings"), .icon = .from("settings"), .tone = .quiet, .on = settings.table != null and settings.isSeen(), .tip = .from("Settings") }).button(.empty, .init(w, toggleSettings));
}

/// Closed if they're seen.
fn toggleSettings(w: *Window) void {
    const p = w.settings_panel;
    if (p.table == null) return;
    if (p.isSeen()) p.setOpen(false) else p.focus();
}

fn toggleOnGame(w: *Window) void {
    w.marks.setOnGame(!w.marks.on_game.load(.acquire));
}

fn putBack(w: *Window) void {
    w.tool.putBack();
}

fn hide(w: *Window) void {
    w.tool.setOpen(false);
}

fn status(w: *Window, ui: Ui.View) void {
    const row = ui.with(.{ .spacing = 18 }).row();
    var text: [64]u8 = undefined;
    const posed = w.posedCount();
    if (posed > 0) row.with(.{ .key = .from("posed") }).text(.from(std.fmt.bufPrint(&text, "{d} {s} posed", .{ posed, if (posed == 1) "bone" else "bones" }) catch ""));
    row.with(.{ .key = .from("space"), .grow = 1 }).text(.empty);
    row.with(.{ .key = .from("fps"), .tone = .soft }).text(.from(std.fmt.bufPrint(&text, "Game {d:.0} fps", .{w.api.time().frames().stats().fps}) catch ""));
}

/// How many selected entities are posed.
fn posedCount(w: *const Window) usize {
    const scene = w.api.scene();
    const view = scene.view();
    if (view.table == null) return 0;
    defer view.drop();
    var out: usize = 0;
    for (w.details.picks, 0..) |pick, i| {
        const is_again = for (w.details.picks[0..i]) |x| {
            if (x.entity == pick.entity) break true;
        } else false;
        if (!is_again) out += pose.editsOf(scene, view, pick.entity).len + pose.chainsOf(scene, view, pick.entity).len;
    }
    return out;
}
