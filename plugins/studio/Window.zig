//! Studio's window: views of cameras in the middle, the scene on the left and details on the right. All on its own thread except `create`, `open`, `close`, `destroy`, `focus` and `settingsChanged`.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Abouts = @import("plugins_shared").Abouts;
const AssetViews = @import("plugins_shared").AssetViews;
const Common = @import("plugins_shared").Common;
const Camera = @import("Camera.zig");
const CameraViews = @import("plugins_shared").CameraViews;
const Cast = @import("Cast.zig");
const Commands = @import("Commands.zig");
const Mover = @import("Mover.zig");
const Details = @import("Details.zig");
const Flight = @import("plugins_shared").Flight;
const Handles = @import("plugins_shared").Handles;
const Marks = @import("plugins_shared").Marks;
const Notices = @import("Notices.zig");
const Speed = @import("Speed.zig");
const SettingsPage = @import("shared_settings");
const gizmo = @import("plugins_shared").gizmo;
const pose = @import("plugins_shared").pose;
const Steps = @import("plugins_shared").Steps;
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

common: Common = undefined,
asset_views: AssetViews.All = undefined,

views: CameraViews,

cast: Cast = undefined,
notices: Notices = undefined,
details: Details = undefined,
abouts: Abouts = undefined,

/// The dialog's, until it's next built.
asking: std.heap.ArenaAllocator,
game_panel: W.DockPanel = .none,

/// What plugins add here, and Studio's own.
added: W.ToolDetails = .none,

hud: Skry.Owned = .none,

/// `added`'s toggles, as last shown.
toggled: u64 = 0,

settings_page: SettingsPage = undefined,
settings_panel: W.DockPanel = .none,

/// Counts the changes to the player's settings, which the views and the Settings panel show.
settings: atomic.Value(u32) = .init(0),

/// What it was built with.
shown: ?Shown = null,

const Shown = struct { state: Flight.State, flies: bool, can: bool, orbits: bool, for_orbit: bool, active: ?W.EntityId, settings: u32 };

const io = @import("shared_builtin").io;

/// Call `destroy` once nothing can `focus` it.
pub fn create(a: std.mem.Allocator, api: W.Api, mover: *Mover, camera: *Camera, speed: *Speed, steps: *Steps, marks: *Marks, handles: *Handles) !*Window {
    const w = try a.create(Window);
    w.* = .{ .a = a, .api = api, .mover = mover, .camera = camera, .speed = speed, .steps = steps, .marks = marks, .handles = handles, .commands = .{ .a = a, .api = api, .selection = .none, .flights = &mover.flights, .views = &w.views, .steps = steps, .actions = .init(a, api, steps), .changes = .{ .a = a, .api = api }, .keys = .init(a), .makings = .init(a) }, .views = .{ .a = a, .api = api, .flights = &mover.flights, .marks = marks, .handles = handles, .given = .{ .ctx = w, .tool = "studio", .toolOf = toolOf, .add = addCamera, .can_add = canAdd, .buttons = buttons, .pressed = pressed, .face = faceKeys, .commands = flying, .changes = keyChanges } }, .asking = .init(a) };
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
        for (w.asset_views) |one| one.drop();
        w.views.close();
        w.cast.close();
        w.abouts.close();
        w.details.close();
        w.game_panel.drop();
        w.hud.drop();
        w.hud = .none;
        w.settings_panel.drop();
        w.settings_page.deinit();
        w.common.deinit();
    }
    w.made = false;
}

pub fn destroy(w: *Window) void {
    w.commands.deinit();
    w.asking.deinit();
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
    _ = w.marks.follow(seen);
    w.handles.seen_from.store(w.mover.flights.now().camera() orelse W.game_entity, .release);
    w.handles.follow(seen);
    if (!seen) {
        w.details.hide();
        return w.common.hide();
    }
    w.common.follow();
    w.cast.follow();
    const toggled = w.added.toggleChanges();
    if (toggled != w.toggled) {
        w.toggled = toggled;
        if (w.game_panel.table != null) w.game_panel.changed();
    }
    if (w.commands.look()) for ([_]W.DockPanel{ w.cast.panel, w.details.panel }) |one| if (one.table != null) one.changed();
    const flight = w.mover.flights.now();
    const shown: Shown = .{
        .state = flight.state(),
        .flies = flight.flies(),
        .can = flight.isPossible(),
        .orbits = flight.orbits(),
        .for_orbit = w.marks.isFor(&w.mover.flights),
        .active = flight.camera(),
        .settings = w.settings.load(.acquire),
    };
    const new_settings = if (w.shown) |was| was.settings != shown.settings else true;
    if (new_settings) {
        w.commands.keys.read(w.api);
        w.notices.read();
        w.details.readSettings();
        for ([_]W.DockPanel{ w.cast.panel, w.details.panel, w.settings_panel }) |one| if (one.table != null) one.changed();
    }
    _ = w.notices.follow();
    const is_same = if (w.shown) |was| std.meta.eql(was, shown) else false;
    if (!is_same and w.details.is_cameras and w.details.panel.table != null) w.details.panel.changed();
    w.shown = shown;
    w.abouts.follow();
    if (w.cast.panel.table != null and w.cast.panel.isUsed()) w.details.use();
    w.details.follow();
}

/// Makes its contents, the first time it's shown.
fn make(w: *Window) void {
    w.commands.selection = w.mover.flights.selection;
    w.common = .init(w.a, w.api, w.tool);
    w.commands.tool = w.tool;
    w.asset_views = AssetViews.add(&w.common, "studio");
    w.views.open();
    w.cast.open(w.a, w.api, w.tool, w.mover.flights.selection, &w.commands);
    w.notices = .{ .api = w.api };
    w.notices.read();
    w.details.open(&w.common, w.mover.flights.selection, &w.cast, w.camera, &w.commands, w.speed, w.steps, w.marks);
    w.abouts = .{ .common = &w.common, .details = &w.details.shown_in, .picked = .{ .ctx = &w.details, .show = Details.used } };
    w.added = w.tool.details();
    w.hud = w.api.details().addToggle(W.Player, W.HideHud, -1);
    w.game_panel = w.tool.add(.{ .key = .from("game"), .title = .from("Game"), .icon = .from("gamepad-2") }, .init(w, theGame));
    w.settings_page = .init(w.a, w.api, "wraith.studio");
    w.settings_panel = w.tool.add(.{ .key = .from("settings"), .title = .from("Settings"), .icon = .from("settings"), .size = .{ .width = 560, .height = 420 } }, .init(&w.settings_page, SettingsPage.build));
    w.tool.bar(.init(w, bar));
    w.tool.status(.init(w, status));
    w.tool.mode("Studio", .init(w, arrange));
    w.tool.takes(.init(w, opened), .init(w, panelAdded));
    w.showGames();
    w.made = true;
}

fn opened(w: *Window, document: W.ToolDocument) void {
    w.abouts.add(document);
}

fn panelAdded(w: *Window, panel: W.ToolPart) void {
    w.abouts.addPanel(panel);
}

/// Once every view's closed.
fn nothingOpen(w: *Window, ui: Ui.View) void {
    ui.with(.{ .padding = 20 }).column().with(.{ .icon = .from("gamepad-2") }).button("Show the game", .init(w, showGames));
}

/// Its view is there from the start, till the player closes it.
fn showGames(w: *Window) void {
    w.views.showGames(w.tool);
}

// For `views`

fn of(ctx: *anyopaque) *Window {
    return @ptrCast(@alignCast(ctx));
}

fn toolOf(ctx: *anyopaque) W.Tool {
    return of(ctx).tool;
}

fn addCamera(ctx: *anyopaque, x: *Flight) void {
    of(ctx).commands.addIn(x);
}

fn canAdd(ctx: *anyopaque) bool {
    return of(ctx).commands.now.can_add;
}

fn buttons(ctx: *anyopaque, h: *Handles, a: std.mem.Allocator, ui: Ui.View) void {
    gizmo.modeButtons(h, a, ui, &of(ctx).commands.keys.now);
}

fn flying(ctx: *anyopaque, x: *Flight, ui: Ui.View) void {
    of(ctx).commands.flying(x, ui);
}

fn faceKeys(ctx: *anyopaque) []const Ui.Chord {
    return of(ctx).commands.keys.now.face.slice();
}

fn keyChanges(ctx: *anyopaque) u32 {
    return of(ctx).settings.load(.acquire);
}

fn pressed(ctx: *anyopaque, x: *Flight, d: Ui.Draw) void {
    const w = of(ctx);
    const keys = &w.commands.keys.now;
    if (d.pressed(keys.orbit.slice())) x.goAround();
    if (d.pressed(keys.face.slice())) x.face();
    if (d.pressed(keys.duplicate.slice())) w.commands.duplicate();
    if (d.pressed(keys.delete.slice())) w.commands.delete();
    if (w.handles.up.load(.acquire)) gizmo.heed(w.handles, keys, d, isPressed);
}

fn isPressed(d: Ui.Draw, all: []const Ui.Chord) bool {
    return d.pressed(all);
}

fn arrange(w: *Window, at: W.Layout) void {
    const all = at.across(0.18);
    put(all, "scene");
    const rest = all.across(0.7);
    const middle = rest.down(0.91);
    middle.documents(&.{}, .init(w, nothingOpen));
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
    // Over the whole window
    _ = w.asking.reset(.retain_capacity);
    w.details.new.build(w.asking.allocator(), ui) catch {};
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
    w.showGames();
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
