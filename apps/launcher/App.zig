//! The launcher running: its model on one thread, its window on another, and its tray icon.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const window = @import("lib_window");
const Client = @import("model/Client.zig");
const Model = @import("model/Model.zig");
const Screens = @import("views/Screens.zig");
const Screenshots = @import("Screenshots.zig");
const Starting = @import("views/Starting.zig");
const about = @import("shared_about");

const M = os.sys.Win32.UI.WindowsAndMessaging;
const log = std.log.scoped(.launcher);

/// Hides the window once the game's cover has finished.
const hide_timer: usize = 0x5752_4849;

const App = @This();

/// Names the one running, which another hands over to.
pub const name = "WraithLauncher";

model: Model,
screens: Screens,
shown: *kit.Window,
screenshots: Screenshots,

/// The model's thread's, closed with it.
licenses: about.LicensesWindow,

// Its window's thread's
tray: ?window.Tray = null,
menu: ?*kit.PopupMenu = null,
icon: window.Icon,
system: *const kit.fonts.System,

// What the player's settings say of the tray, for the window's thread
to_tray: struct { closed: os.atomic.Value(bool) = .init(true), minimized: os.atomic.Value(bool) = .init(false) } = .{},

pub const Options = struct {
    icon: window.Icon,

    /// The player's settings file.
    settings: []const u8,

    /// Start in the tray.
    hidden: bool,

    /// The `wraith://` link or `.wrp` it was started with.
    link: ?[]const u8 = null,
};

/// Why it ended, if a newer version's to start in its place.
pub const Restart = struct {
    /// The daemon it had, which has to end first.
    daemon: ?u32,

    /// It was in the tray.
    hidden: bool,
};

/// Till the player quits it, or the daemon stops. `arena` outlives it.
pub fn run(a: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, options: Options) !?Restart {
    var system: kit.fonts.System = .open(io);
    defer system.close(io);
    var client: Client = try .init(a, io);
    defer client.deinit();
    const app = try arena.create(App);
    app.* = .{ .model = undefined, .screens = undefined, .shown = undefined, .licenses = .init(a), .screenshots = .{ .a = a, .io = io, .looks = .{ .surface = .{ .system = &system, .theme = undefined }, .theme = .{ .ctx = app, .func = themeNow } } }, .icon = options.icon, .system = &system };
    app.model.init(a, io, client.runtime, &client.unit, options.settings, .{ .ctx = app, .changed = changed, .moved = moved, .say = say, .hide = hide, .quit = quit, .licenses = showLicenses });
    defer app.model.deinit();
    try app.screens.init(a, &app.model, try .read(arena));
    defer app.screens.deinit();
    app.shown = try .open(a, .{
        .title = "Wraith",
        .width = Screens.width,
        .height = Screens.height,
        .icon = options.icon,
        .surface = .{ .system = &system, .theme = app.screens.themes.of(app.model.prefs.saved.theme).* },
        .draw = .{ .ctx = &app.screens, .func = Screens.draw },
        .visible = false,
        .events = .{ .ctx = app, .func = onMessage },
    });
    defer app.shown.close();
    defer app.licenses.deinit();
    defer app.screenshots.stop();
    app.screenshots.looks.surface.theme = themeNow(app).*;
    app.heed();
    if (options.link) |link| app.model.follow(link);
    const thread = app.shown.thread;
    try thread.run(app, addTray);
    defer thread.run(app, removeTray) catch {};
    try client.start(&app.model, .{ .ctx = app, .func = stepped });
    defer client.stop();
    window.Single.mark(app.shown.on.handle, name);
    if (!options.hidden or app.tray == null) app.shown.on.show(true);
    app.shown.wait();
    // Its thread's done with the model
    client.stop();
    if (!app.model.restarting) return null;
    return .{ .daemon = app.model.daemon_pid, .hidden = !window.isVisible(app.shown.on.handle) };
}

// Called on the model's thread

fn of(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn stepped(ctx: *anyopaque) void {
    of(ctx).screens.run();
    of(ctx).heed();
}

fn heed(app: *App) void {
    app.to_tray.closed.store(app.model.prefs.saved.closeToTray, .monotonic);
    app.to_tray.minimized.store(app.model.prefs.saved.minimizeToTray, .monotonic);
    app.screens.theme.store(app.model.prefs.saved.theme, .monotonic);
    kit.motion.reduce(app.model.prefs.saved.reduceMotion);
    app.shown.opacity.store(app.model.prefs.saved.opacity, .monotonic);
    app.screenshots.turn(app.model.prefs.saved.screenshots);
}

/// Any thread.
fn themeNow(ctx: *anyopaque) *const kit.Theme {
    return of(ctx).screens.themes.of(of(ctx).screens.theme.load(.monotonic));
}

fn changed(ctx: *anyopaque) void {
    of(ctx).screens.changed();
}

fn moved(ctx: *anyopaque) void {
    of(ctx).screens.panel.toTop();
}

fn say(ctx: *anyopaque, why: []const u8) void {
    of(ctx).screens.error_box.say(why);
}

fn hide(ctx: *anyopaque) void {
    of(ctx).shown.thread.post(of(ctx), hideSoon) catch {};
}

fn quit(ctx: *anyopaque) void {
    of(ctx).shown.closed.set();
}

fn showLicenses(ctx: *anyopaque) void {
    const app = of(ctx);
    app.licenses.show(.{ .system = app.system, .theme = themeNow(app).* }) catch |err| {
        const why = std.fmt.allocPrint(app.model.a, "The licences can't be shown: {t}", .{err}) catch return app.model.say("Out of memory.");
        defer app.model.a.free(why);
        app.model.say(why);
    };
}

// The window's thread's

fn addTray(app: *App) void {
    app.tray = window.Tray.add(app.shown.on.handle, app.icon.small, "Wraith") catch |err| no: {
        log.warn("can't add the tray icon: {t}", .{err});
        break :no null;
    };
}

fn removeTray(app: *App) void {
    if (app.tray) |*t| t.remove();
    app.tray = null;
    if (app.menu) |m| m.close();
    app.menu = null;
}

/// The tray icon's, at the mouse.
fn openMenu(app: *App) void {
    if (app.menu) |m| m.close();
    app.menu = kit.PopupMenu.open(app.model.a, .{
        .surface = .{ .system = app.system, .theme = themeNow(app).* },
        .source = .{ .ctx = app, .func = commands },
        .gone = .{ .ctx = app, .func = menuGone },
    }) catch |err| no: {
        log.warn("can't open the tray menu: {t}", .{err});
        break :no null;
    };
}

/// If it hasn't been opened again since.
fn closeMenu(app: *App) void {
    const m = app.menu orelse return;
    if (!m.left.load(.acquire)) return;
    m.close();
    app.menu = null;
}

// The menu's thread's

fn menuGone(ctx: *anyopaque) void {
    const app = of(ctx);
    app.shown.thread.post(app, closeMenu) catch {};
}

fn commands(ctx: *anyopaque, m: *kit.Menu) void {
    const app = of(ctx);
    if (m.command(.{ .label = "Open Wraith" })) app.open();
    m.line();
    if (m.command(.{ .label = "Quit" })) app.shown.closed.set();
}

// The window's thread's

fn hideSoon(app: *App) void {
    if (kit.motion.isReduced() or M.SetTimer(app.shown.on.handle, hide_timer, Starting.ends_ms, null) == 0) app.shown.on.hide();
}

fn open(app: *App) void {
    _ = M.KillTimer(app.shown.on.handle, hide_timer);
    app.shown.on.show(true);
    app.shown.on.focus();
}

fn onMessage(ctx: *anyopaque, on: *window.Window, m: *const window.Message) ?isize {
    const app = of(ctx);
    if (app.tray) |*t| {
        if (t.restarted(m)) return null;
        if (window.Tray.clickOf(m)) |click| {
            switch (click) {
                .select => app.open(),
                .menu => app.openMenu(),
            }
            return 0;
        }
    }
    if (m.msg == M.WM_TIMER and m.wparam == hide_timer) {
        _ = M.KillTimer(app.shown.on.handle, hide_timer);
        on.hide();
        return 0;
    }
    // Another was started, with a link if it had one
    if (window.Single.received(m)) |link| {
        if (link.len > 0) app.model.follow(link);
        app.open();
        return 1;
    }
    if (m.msg != M.WM_SYSCOMMAND or app.tray == null) return null;
    const tray = switch (m.wparam & 0xFFF0) {
        M.SC_CLOSE => &app.to_tray.closed,
        M.SC_MINIMIZE => &app.to_tray.minimized,
        else => return null,
    };
    if (!tray.load(.monotonic)) return null;
    on.hide();
    return 0;
}
