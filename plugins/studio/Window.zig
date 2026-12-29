//! Studio's window: the picture in the middle, the scene on the left and details on the right. All on its own thread except `create`, `open`, `close`, `destroy`, `focus` and `settingsChanged`.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Camera = @import("Camera.zig");
const Cast = @import("Cast.zig");
const Commands = @import("Commands.zig");
const Mover = @import("Mover.zig");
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
const Skry = wraith.Skry;

const Window = @This();

a: std.mem.Allocator,
api: W.Api,
mover: *Mover,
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
game_panel: W.DockPanel = .none,

/// What plugins add here, and Studio's own.
added: W.Details = .none,

hud: Skry.Owned = .none,

/// `added`'s toggles, as last shown.
toggled: u64 = 0,

settings_page: SettingsPage = undefined,
settings_panel: W.DockPanel = .none,

/// Counts the changes to the player's settings, which the camera's sheet and the Settings panel show.
settings: atomic.Value(u32) = .init(0),

/// What it was built with.
shown: ?Shown = null,

const Shown = struct { state: Mover.State, flies: bool, can: bool, orbits: bool, picking: bool, for_orbit: bool, up: bool, gizmo: W.GizmoMode, alignment: Handles.Align, around: bool, snaps: bool, active: ?W.EntityId, picked: ?W.EntityId, can_show: bool, cameras: u64, settings: u32 };

const io = @import("shared_builtin").io;

/// Call `destroy` once nothing can `focus` it.
pub fn create(a: std.mem.Allocator, api: W.Api, mover: *Mover, camera: *Camera, speed: *Speed, steps: *Steps, marks: *Marks, handles: *Handles) !*Window {
    const w = try a.create(Window);
    w.* = .{ .a = a, .api = api, .mover = mover, .camera = camera, .speed = speed, .steps = steps, .marks = marks, .handles = handles, .commands = .{ .a = a, .api = api, .picker = .none, .camera = camera, .speed = speed, .steps = steps, .keys = .init(a) } };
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
        w.game_panel.drop();
        w.hud.drop();
        w.hud = .none;
        w.settings_panel.drop();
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
    if (seen) w.steps.follow() else w.steps.finish();
    w.mover.setOpen(seen);
    if (!seen) w.marks.setPicking(false);
    w.marks.follow(seen);
    w.handles.follow(seen);
    if (!seen) return w.picture.letGo();
    w.cast.follow();
    const toggled = w.added.toggleChanges();
    if (toggled != w.toggled) {
        w.toggled = toggled;
        if (w.game_panel.table != null) w.game_panel.changed();
    }
    if (w.commands.look()) for ([_]W.DockPanel{ w.cast.panel, w.picture.panel, w.details.panel }) |one| if (one.table != null) one.changed();
    const shown: Shown = .{
        .state = w.mover.state(),
        .flies = w.mover.flies.load(.acquire),
        .can = w.mover.isPossible(),
        .orbits = w.mover.orbits.load(.acquire),
        .for_orbit = w.marks.for_orbit.load(.acquire),
        .picking = w.marks.picking.load(.acquire),
        .up = w.handles.up.load(.acquire),
        .gizmo = w.handles.mode.load(.acquire),
        .alignment = w.handles.alignment.load(.acquire),
        .around = w.handles.around.load(.acquire),
        .snaps = w.handles.snaps.load(.acquire),
        .active = w.mover.pictured(),
        .picked = w.mover.pickedCamera(),
        .can_show = w.api.cameras().canShow(),
        .cameras = w.camerasNow(),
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
    const new_cameras = if (w.shown) |was| was.cameras != shown.cameras or was.active != shown.active else true;
    if (new_cameras and w.picture.panel.table != null) w.picture.views.changed();
    if (!is_same and w.details.is_cameras and w.details.panel.table != null) w.details.panel.changed();
    w.shown = shown;
    w.details.follow();
}

/// Which there are.
fn camerasNow(w: *Window) u64 {
    const v = w.api.scene().view();
    if (v.table == null) return 0;
    defer v.drop();
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(v.having(W.Camera)));
}

/// Makes its contents, the first time it's shown.
fn make(w: *Window) void {
    w.commands.picker = w.mover.picker;
    w.cast.open(w.a, w.api, w.tool, w.mover.picker, &w.commands);
    w.notices = .{ .api = w.api };
    w.notices.read();
    w.picture.open(w.api, w.tool, w.mover, w.camera, &w.commands, w.marks, w.handles);
    w.details.open(w.a, w.api, w.tool, w.mover.picker, &w.cast, w.camera, &w.commands, w.speed, w.steps, w.marks);
    w.added = w.api.details(Details.name);
    w.hud = w.added.addToggle(W.HideHud, -1);
    w.game_panel = w.tool.add(.{ .key = .from("game"), .title = .from("Game"), .icon = .from("gamepad-2") }, .init(w, theGame));
    w.settings_page = .init(w.a, w.api, "wraith.studio");
    w.settings_panel = w.tool.add(.{ .key = .from("settings"), .title = .from("Settings"), .icon = .from("settings"), .size = .{ .width = 560, .height = 420 } }, .init(&w.settings_page, SettingsPage.build));
    w.tool.bar(.init(w, bar));
    w.tool.status(.init(w, status));
    w.tool.mode("Studio", .init(w, arrange));
    w.made = true;
}

fn arrange(_: *Window, at: W.Layout) void {
    const all = at.across(0.18);
    put(all, "scene");
    const rest = all.across(0.7);
    const middle = rest.down(0.91);
    put(middle, "picture");
    put(middle, "game");
    put(rest, "details");
}

/// What's for the whole game: its speed and what's on.
fn theGame(w: *Window, ui: Ui.View) void {
    const all = ui.with(.{ .padding = 8 }).flow();
    w.speed.build(all.with(.{ .key = .from("speed"), .grow = 1 }).column());
    w.added.showToggles(all);
}

fn put(at: W.Layout, key: []const u8) void {
    at.tabs(&[_]wraith.skry.String{.from(key)});
}

fn bar(w: *Window, ui: Ui.View) void {
    const row = ui.with(.{ .spacing = 0 }).row();
    w.tool.commands(row.menu("Edit"));
    const menu = row.menu("Window");
    w.tool.panels(menu);
    menu.line();
    menu.command("Reset layout", &.{}, .init(w, putBack));
    menu.with(.{ .key = .from("notices"), .enabled = w.notices.isAnyClosed() }).command("Show hidden notices", &.{}, .init(&w.notices, Notices.showAll));
    menu.command("Close", &.{}, .init(w, hide));
    row.with(.{ .key = .from("left"), .grow = 1 }).text("");
    row.with(.{ .key = .from("on game"), .size = .small, .icon = .from("eye"), .on = w.marks.on_game.load(.acquire), .tip = .from("Draw the same markers over the game") }).button("Show in game", .init(w, toggleOnGame));
    const settings = w.settings_panel;
    row.with(.{ .key = .from("settings"), .icon = .from("settings"), .tone = .quiet, .on = settings.table != null and settings.isSeen(), .tip = .from("Settings") }).button("", .init(w, toggleSettings));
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
    w.notices.build(row);
    const posed = w.posedCount();
    if (posed > 0) row.with(.{ .key = .from("posed") }).text(std.fmt.bufPrint(&text, "{d} {s} posed", .{ posed, if (posed == 1) "bone" else "bones" }) catch "");
    row.with(.{ .key = .from("space"), .grow = 1 }).text("");
    row.with(.{ .key = .from("fps"), .tone = .soft }).text(std.fmt.bufPrint(&text, "Game {d:.0} fps", .{w.api.time().frames().stats().fps}) catch "");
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
