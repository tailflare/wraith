//! `wraith-setup.exe`: installs Wraith for this user, downloading its newest release. Each release has it as `Wraith.exe`,
//! which is what the Start menu runs: in an install it opens the launcher, and `--uninstall` takes it all out.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const kit = @import("lib_ui");
const gpu = @import("lib_gpu");
const c = @import("lib_imgui").c;
const core = @import("shared_core");
const resources = @import("shared_resources");
const installing = @import("shared_install");
const updating = @import("shared_updating");
const about = @import("shared_about");
const Picker = @import("lib_picker").Picker;
const Ui = @import("wraith_ui").Wraith.Ui;
const Setup = @import("Setup.zig");

const Install = installing.Install;
const HiDpi = os.sys.Win32.UI.HiDpi;
const M = os.sys.Win32.UI.WindowsAndMessaging;
const Com = os.sys.Win32.System.Com;
const paint = kit.paint;
const Rect = paint.Rect;
const atomic = os.atomic;

const log = std.log.scoped(.setup);

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = core;
}

const usage =
    \\usage: wraith-setup [--dir <folder>] [--no-path] [--no-desktop] [--quiet], once Wraith's installed only uninstalls
    \\       Wraith.exe [--uninstall [--dir <folder>] [--delete-data] [--quiet] | <the launcher's arguments>]
    \\
;

const title = "Wraith setup";

const Args = struct {
    uninstall: bool = false,
    delete_data: bool = false,
    quiet: bool = false,
    no_path: bool = false,
    no_desktop: bool = false,
    dir: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    _ = HiDpi.SetProcessDpiAwarenessContext(HiDpi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const args = try init.minimal.args.toSlice(arena);
    const self = try os.Library.pathAlloc(null, arena);
    const self_dir = std.fs.path.dirname(self) orelse ".";

    // In an install it's what opens the launcher, given anything but setup's own arguments
    const here: Install = .{ .dir = self_dir };
    const in_install = try here.version(arena, io) != null;
    if (in_install and (args.len < 2 or !std.mem.eql(u8, args[1], "--uninstall"))) return openLauncher(arena, io, here, args[1..]);

    var a: Args = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--uninstall")) {
            a.uninstall = true;
        } else if (std.mem.eql(u8, arg, "--delete-data")) {
            a.delete_data = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            a.quiet = true;
        } else if (std.mem.eql(u8, arg, "--no-path")) {
            a.no_path = true;
        } else if (std.mem.eql(u8, arg, "--no-desktop")) {
            a.no_desktop = true;
        } else if (std.mem.eql(u8, arg, "--dir") and i + 1 < args.len) {
            i += 1;
            a.dir = args[i];
        } else {
            message(arena, usage);
            return 2;
        }
    }

    _ = Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true }));
    defer Com.CoUninitialize();
    const places: Setup.Places = .{ .start_menu = try os.shell.folderAlloc(arena, .start_menu), .desktop = try os.shell.folderAlloc(arena, .desktop) };
    // The copy `handOff` made goes as it ends
    defer if (a.uninstall and std.mem.startsWith(u8, std.fs.path.basename(self), copy_prefix)) deleteLater(arena, self);
    var app: App = .{ .gpa = gpa, .io = io, .places = places, .delete_data = a.delete_data };
    defer app.deinit();
    if (a.uninstall) {
        const dir = a.dir orelse (if (in_install) self_dir else if (try Setup.registered(arena, io, places)) |found| found.dir else null) orelse {
            if (!a.quiet) message(arena, "Wraith isn't installed.");
            return 1;
        };
        // An exe can't delete itself, so a copy outside does it
        if (std.ascii.eqlIgnoreCase(self_dir, std.mem.trimEnd(u8, dir, "\\/"))) return handOff(arena, io, self, dir, a);
        app.mode = .uninstall;
        try app.setDir(dir);
    } else if (try Setup.registered(arena, io, places)) |found| {
        // The daemon updates Wraith, so setup only offers to take it out
        if (a.quiet) return 1;
        app.mode = .uninstall;
        app.installed = true;
        try app.setDir(found.dir);
    } else {
        try app.setDir(a.dir orelse try defaultDir(arena));
        app.on_path = !a.no_path;
        app.on_desktop = !a.no_desktop;
    }

    if (a.quiet) {
        app.run();
        return if (app.page.load(.acquire) == .done) 0 else 1;
    }
    try app.show(arena);
    app.join();
    if (app.open_after) {
        const entry = try (Install{ .dir = app.dirNow(arena) }).entry(arena);
        const started = os.process.spawn(arena, entry, &.{}, .{ .detached = true }) catch |err| {
            log.err("{s} didn't start: {t}", .{ entry, err });
            return 1;
        };
        started.close();
    }
    return if (app.page.load(.acquire) == .done) 0 else 1;
}

/// The current version's launcher, given `args`.
fn openLauncher(arena: std.mem.Allocator, io: std.Io, here: Install, args: []const []const u8) u8 {
    const bin = (here.bin(arena, io) catch null) orelse return 1;
    const exe = std.fs.path.join(arena, &.{ bin, "wraith-launcher.exe" }) catch return 1;
    const started = os.process.spawn(arena, exe, args, .{ .detached = true }) catch {
        message(arena, "Wraith's launcher can't be started. Run Wraith's setup again to repair it.");
        return 1;
    };
    started.close();
    return 0;
}

const copy_prefix = "wraith-uninstall-";

/// Deletes `self` once it's ended, through cmd, as an exe can't delete itself.
fn deleteLater(arena: std.mem.Allocator, self: []const u8) void {
    const cmd = (os.process.envAlloc(arena, "ComSpec") catch return) orelse return;
    // Two seconds, by pinging, as `timeout` needs a console
    const started = os.process.spawn(arena, cmd, &.{ "/c", "ping", "-n", "3", "127.0.0.1", ">", "nul", "&", "del", "/f", "/q", self }, .{ .detached = true }) catch return;
    started.close();
}

/// A copy of this exe in the temp folder runs the uninstall, so this one can go.
fn handOff(arena: std.mem.Allocator, io: std.Io, self: []const u8, dir: []const u8, a: Args) !u8 {
    const temp = try os.process.envAlloc(arena, "TEMP") orelse return error.Unexpected;
    const copy = try std.fmt.allocPrint(arena, "{s}\\{s}{d}.exe", .{ temp, copy_prefix, std.os.windows.GetCurrentProcessId() });
    try std.Io.Dir.cwd().copyFile(self, std.Io.Dir.cwd(), copy, io, .{});
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "--uninstall", "--dir", dir });
    if (a.delete_data) try args.append(arena, "--delete-data");
    if (a.quiet) try args.append(arena, "--quiet");
    const started = try os.process.spawn(arena, copy, args.items, .{ .detached = true });
    started.close();
    return 0;
}

fn defaultDir(arena: std.mem.Allocator) ![]const u8 {
    const local = try os.process.envAlloc(arena, "LOCALAPPDATA") orelse return error.Unexpected;
    return std.fs.path.join(arena, &.{ local, "Programs", "Wraith" });
}

fn message(arena: std.mem.Allocator, text: []const u8) void {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, text) catch return;
    _ = M.MessageBoxW(os.sys.none(window.Handle), wide, std.unicode.utf8ToUtf16LeStringLiteral(title), .{ .MB_ICONASTERISK = true });
}

const Page = enum(u8) { ask, busy, done, failed };

/// What the window shows, and the work, on its own thread while the window shows.
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    places: Setup.Places,
    mode: enum { install, uninstall } = .install,

    /// Setup was run with Wraith installed, so it offers to uninstall it.
    installed: bool = false,

    // The window's thread's, read by the work as it starts
    on_path: bool = true,
    on_desktop: bool = true,
    delete_data: bool,
    open_after: bool = false,

    /// Guards `dir`, which the work reads.
    lock: os.sync.Mutex = .{},
    dir: std.ArrayList(u8) = .empty,

    page: atomic.Value(Page) = .init(.ask),
    step: atomic.Value(Setup.Step) = .init(.finding),
    done: atomic.Value(u64) = .init(0),
    total: atomic.Value(u64) = .init(0),

    /// The work's, set before `page` says it's over.
    arena: ?std.heap.ArenaAllocator = null,
    version: []const u8 = "",
    why: []const u8 = "",
    thread: ?std.Thread = null,

    // The window's thread's, while the folder's picked
    picker: ?*Picker = null,
    picking: ?*kit.Panel = null,

    /// The picker has something new to show.
    picker_news: atomic.Value(bool) = .init(false),

    window: *kit.Window = undefined,
    logo: *gpu.Image = undefined,

    /// The window's, for the licences' too.
    surface: kit.Surface.Options = undefined,
    licenses: ?about.LicensesWindow = null,

    fn deinit(app: *App) void {
        if (app.licenses) |*l| l.deinit();
        app.dropPicker();
        app.join();
        if (app.arena) |*x| x.deinit();
        app.dir.deinit(app.gpa);
    }

    fn setDir(app: *App, dir: []const u8) !void {
        app.lock.lock();
        defer app.lock.unlock();
        app.dir.clearRetainingCapacity();
        try app.dir.appendSlice(app.gpa, dir);
    }

    fn dirNow(app: *App, a: std.mem.Allocator) []const u8 {
        app.lock.lock();
        defer app.lock.unlock();
        return a.dupe(u8, app.dir.items) catch "";
    }

    fn show(app: *App, arena: std.mem.Allocator) !void {
        var system: kit.fonts.System = .open(app.io);
        defer system.close(app.io);
        app.logo = try .read(app.gpa, resources.logo_png, .{ .width = 256, .height = 256 });
        defer app.logo.release();
        app.surface = .{ .system = &system, .theme = try .parse(arena, resources.themeCalled("neon").json) };
        // Closed while the fonts it uses are open
        defer if (app.licenses) |*l| {
            l.deinit();
            app.licenses = null;
        };
        app.window = try .open(app.gpa, .{
            .title = title,
            .width = 720,
            .height = 500,
            .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
            .surface = app.surface,
            .draw = .{ .ctx = app, .func = draw },
            .buttons = &.{ .minimize, .close },
            .visible = false,
        });
        defer app.window.close();
        try app.window.prepare();
        app.window.on.show(true);
        app.window.wait();
    }

    fn start(app: *App) void {
        app.page.store(.busy, .release);
        app.join();
        app.thread = std.Thread.spawn(.{}, onThread, .{app}) catch {
            app.why = "setup couldn't start its work";
            app.page.store(.failed, .release);
            return;
        };
    }

    fn onThread(app: *App) void {
        _ = Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true }));
        defer Com.CoUninitialize();
        app.run();
    }

    fn join(app: *App) void {
        const t = app.thread orelse return;
        t.join();
        app.thread = null;
    }

    fn run(app: *App) void {
        if (app.arena) |*old| old.deinit();
        app.arena = .init(app.gpa);
        const a = app.arena.?.allocator();
        app.done.store(0, .monotonic);
        app.total.store(0, .monotonic);
        var why: installing.Why = .{ .a = a };
        const dir = app.dirNow(a);
        const worked = switch (app.mode) {
            .install => if (Setup.install(a, app.io, .{ .dir = dir, .on_path = app.on_path, .on_desktop = app.on_desktop, .places = app.places }, .{
                .ctx = app,
                .step = stepped,
                .progress = .{ .ctx = app, .func = downloaded },
            }, &why)) |version| {
                app.version = version;
            } else |err| err,
            .uninstall => app.uninstall(a, dir, &why),
        };
        if (worked) |_| {
            app.page.store(.done, .release);
        } else |err| {
            app.why = if (err == error.OutOfMemory) "out of memory" else why.text;
            log.err("{s}", .{app.why});
            app.page.store(.failed, .release);
        }
    }

    fn uninstall(app: *App, a: std.mem.Allocator, dir: []const u8, why: *installing.Why) installing.Why.Error!void {
        var data: []const []const u8 = &.{};
        if (app.delete_data) {
            const roots = core.Roots.ofUser(a) catch return why.fail("Wraith's settings can't be found", .{});
            data = try a.dupe([]const u8, &.{ roots.roaming, roots.local });
        }
        try Setup.uninstall(a, app.io, .{ .dir = dir, .places = app.places, .data = data }, why);
    }

    fn stepped(ctx: ?*anyopaque, step: Setup.Step, version: []const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        if (version.len > 0) app.version = version;
        app.step.store(step, .release);
    }

    fn downloaded(ctx: ?*anyopaque, done: u64, total: u64) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        app.total.store(total, .monotonic);
        app.done.store(done, .monotonic);
    }

    // Picking the folder, on the window's thread

    fn startPicker(app: *App) !void {
        if (app.picker != null) return;
        const now = app.dirNow(app.gpa);
        defer app.gpa.free(now);
        app.picker = try .create(app.gpa, .{ .what = .folder, .start = std.fs.path.dirname(now) orelse "", .high = 200 }, .{ .ctx = app, .func = heardPicker });
        app.picking = kit.Panel.create(.{ .a = app.gpa, .build = .init(app, describePicker), .wake = .{ .ctx = app, .func = woken } }) catch |err| {
            app.dropPicker();
            return err;
        };
    }

    fn dropPicker(app: *App) void {
        if (app.picking) |p| p.destroy();
        app.picking = null;
        if (app.picker) |p| p.destroy();
        app.picker = null;
    }

    /// On its reader's thread.
    fn heardPicker(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.picker_news.store(true, .release);
    }

    fn woken(_: *anyopaque) void {}

    fn describePicker(app: *App, ui: Ui.View) void {
        const p = app.picker.?;
        p.build(ui.with(.{ .width = 660, .spacing = 10 }).dialog("INSTALL FOLDER", .init(p, Picker.cancel)));
    }

    /// Shows the picker, if it's open.
    fn pick(app: *App, ui: *kit.Widgets, all: Rect) void {
        const panel = app.picking orelse return;
        if (app.picker_news.swap(false, .acq_rel)) panel.changed();
        panel.run();
        const answer = app.picker.?.answer orelse return panel.show(ui, all);
        if (answer.path) |path| app.setPicked(path) catch |err| log.err("can't use {s}: {t}", .{ path, err });
        app.dropPicker();
    }

    /// A `Wraith` folder in `picked`, unless it's one already.
    fn setPicked(app: *App, picked: []const u8) !void {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(picked), "Wraith")) return app.setDir(picked);
        const dir = try std.fs.path.join(app.gpa, &.{ picked, "Wraith" });
        defer app.gpa.free(dir);
        try app.setDir(dir);
    }

    // The window's thread's

    fn draw(ctx: *anyopaque, s: *kit.Surface) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const ui = &s.ui;
        const all = s.room;
        c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
        c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
        _ = c.ImGui_Begin("Setup", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove);
        c.ImGui_PopStyleVar();
        defer c.ImGui_End();
        ui.begin();
        defer app.pick(ui, all);
        updating.backdrop(ui, all);
        const middle = all.x + all.w / 2;
        const side = 120;
        updating.mascot(ui, app.logo, .{ .x = middle, .y = all.y + 36 + side / 2 }, side);
        const top = all.y + 36 + side + 20;
        const foot: Rect = .{ .x = all.x + 40, .y = all.bottom() - 40 - kit.Widgets.button_h, .w = all.w - 80, .h = kit.Widgets.button_h };
        switch (app.page.load(.acquire)) {
            .ask => app.ask(ui, middle, top, foot),
            .busy => app.busy(ui, middle, top),
            .done, .failed => app.over(ui, middle, top, foot),
        }
    }

    /// What's used and whose, in a window beside this.
    fn showLicenses(app: *App) void {
        if (app.licenses == null) app.licenses = .init(app.gpa);
        app.licenses.?.show(app.surface) catch |err| log.err("the licences can't be shown: {t}", .{err});
    }

    /// Below the rest, in the middle of the foot.
    fn licensesButton(app: *App, ui: *kit.Widgets, foot: Rect) void {
        const w = 140;
        if (ui.button("licences", .{ .x = foot.x + (foot.w - w) / 2, .y = foot.y, .w = w, .h = foot.h }, .edge, "LICENCES")) app.showLicenses();
    }

    fn print(ui: *kit.Widgets, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(ui.scratch(), fmt, args) catch "";
    }

    fn ask(app: *App, ui: *kit.Widgets, middle: f32, top: f32, foot: Rect) void {
        const dir = app.dirNow(ui.scratch());
        app.licensesButton(ui, foot);
        if (app.mode == .uninstall) {
            var y = updating.heading(ui, middle, top, if (app.installed) "WRAITH IS INSTALLED" else "UNINSTALL WRAITH?");
            y = updating.line(ui, middle, y + 8, if (app.installed)
                print(ui, "Installed in {s}. Uninstalling removes it, its shortcuts and the wraith command.", .{dir})
            else
                print(ui, "Removes Wraith from {s}, with its shortcuts and the wraith command.", .{dir}));
            ticked(ui, "data", middle, y + 24, "Delete my settings, plugins and logs too", &app.delete_data);
            if (ui.button("uninstall", .{ .x = foot.right() - 180, .y = foot.y, .w = 180, .h = foot.h }, .danger, "UNINSTALL")) app.start();
            return;
        }
        var y = updating.heading(ui, middle, top, "INSTALL WRAITH");
        y = updating.line(ui, middle, y + 8, print(ui, "Installs to {s}. No admin rights needed.", .{dir}));
        ticked(ui, "desktop", middle, y + 24, "Put a shortcut on the desktop", &app.on_desktop);
        ticked(ui, "path", middle, y + 52, "Add the wraith command to PATH", &app.on_path);
        if (ui.button("folder", .{ .x = foot.x, .y = foot.y, .w = 180, .h = foot.h }, .plain, "CHANGE FOLDER")) app.startPicker() catch |err| log.err("can't pick a folder: {t}", .{err});
        if (ui.button("go", .{ .x = foot.right() - 180, .y = foot.y, .w = 180, .h = foot.h }, .main, "INSTALL")) app.start();
    }

    fn busy(app: *App, ui: *kit.Widgets, middle: f32, top: f32) void {
        const y = updating.heading(ui, middle, top, if (app.mode == .uninstall) "UNINSTALLING WRAITH" else "INSTALLING WRAITH");
        const total = app.total.load(.monotonic);
        const step = app.step.load(.acquire);
        const downloading = app.mode == .install and step == .downloading and total > 0;
        const done: ?f32 = if (downloading) @floatCast(@as(f64, @floatFromInt(app.done.load(.monotonic))) / @as(f64, @floatFromInt(total))) else null;
        const what = if (app.mode == .uninstall) "uninstalling" else switch (step) {
            .finding => "finding the newest version",
            .downloading => "downloading",
            .installing => "unpacking",
            .registering => "adding to Windows",
        };
        const w = 460;
        updating.progress(ui, .{ .x = middle - w / 2, .y = y + 40, .w = w, .h = 10 }, done, what);
    }

    fn over(app: *App, ui: *kit.Widgets, middle: f32, top: f32, foot: Rect) void {
        const ok = app.page.load(.acquire) == .done;
        const close: Rect = .{ .x = foot.right() - 180, .y = foot.y, .w = 180, .h = foot.h };
        if (!ok) {
            const y = updating.heading(ui, middle, top, if (app.mode == .uninstall) "UNINSTALL FAILED" else "INSTALL FAILED");
            _ = updating.line(ui, middle, y + 8, app.why);
            if (ui.button("again", .{ .x = foot.x, .y = foot.y, .w = 180, .h = foot.h }, .plain, "TRY AGAIN")) app.page.store(.ask, .release);
            if (ui.button("close", close, .edge, "CLOSE")) app.window.closed.set();
            return;
        }
        if (app.mode == .uninstall) {
            const y = updating.heading(ui, middle, top, "WRAITH IS UNINSTALLED");
            _ = updating.line(ui, middle, y + 8, "Thanks for trying Wraith.");
            if (ui.button("close", close, .edge, "CLOSE")) app.window.closed.set();
            return;
        }
        const y = updating.heading(ui, middle, top, "WRAITH IS INSTALLED");
        _ = updating.line(ui, middle, y + 8, print(ui, "Wraith {s} is installed in {s}.", .{ app.version, app.dirNow(ui.scratch()) }));
        if (ui.button("open", close, .main, "OPEN WRAITH")) {
            app.open_after = true;
            app.window.closed.set();
        }
    }

    /// A tick box with its label, centred on `middle`.
    fn ticked(ui: *kit.Widgets, id: [*:0]const u8, middle: f32, y: f32, label: []const u8, on: *bool) void {
        const s = ui.body(14).in(ui.theme.colors.soft);
        const w = kit.Widgets.tick_w + 10 + s.width(label);
        const r: Rect = .{ .x = middle - w / 2, .y = y, .w = w, .h = 22 };
        if (ui.press(id, r).clicked) on.* = !on.*;
        ui.paintTick(.{ .x = r.x, .y = r.y + (r.h - kit.Widgets.tick_w) / 2, .w = kit.Widgets.tick_w, .h = kit.Widgets.tick_w }, .of(on.*), 0);
        ui.p.textIn(s, .{ .x = r.x + kit.Widgets.tick_w + 10, .y = r.y, .w = w, .h = r.h }, .left, label);
    }
};

test {
    _ = Setup;
}
