//! The settings page: the account, theme, window and Windows integration.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Machine = @import("../model/Machine.zig");
const Model = @import("../model/Model.zig");
const Prefs = @import("../model/Prefs.zig");
const Page = @import("Page.zig");

pub fn show(p: Page, page: kit.Ui.View) !void {
    const m = p.m;
    const saved = &m.prefs.saved;
    const ui, _ = p.titled(page, "SETTINGS");
    const parts = ui.with(.{ .spacing = 20 }).grid(380);

    const look = p.box(parts, "LOOK");
    const themes = std.enums.values(W.Theme);
    const names = try p.a.alloc(kit.String, themes.len);
    var picked: u32 = 0;
    for (themes, names, 0..) |theme, *name, i| {
        const text = try p.a.dupe(u8, @tagName(theme));
        text[0] = std.ascii.toUpper(text[0]);
        name.* = .from(text);
        if (theme == saved.theme) picked = @intCast(i);
    }
    look.with(.{ .tip = .from("For the launcher, overlay and workbench."), .enabled = m.daemon != null }).choice("Theme", names, picked, try p.picked(setTheme, .{&m.machine}));
    p.setting(look, "Reduce motion", if (m.daemon != null) saved.reduceMotion else null, "Things stay still, and only fade in and out.", "For the launcher, overlay and workbench.", .init(&m.machine, Machine.setReduceMotion));
    look.slider("Window opacity", saved.opacity, .{ .min = 0.3, .max = 1, .step = 0.05 }, try kit.handlers.slid(p.a, setOpacity, .{m}));

    const window = p.box(parts, "WINDOW");
    p.setting(window, "Hide to the tray while playing", saved.trayWhilePlaying, "", "", .init(m, set(.trayWhilePlaying)));
    p.setting(window, "Close to the tray", saved.closeToTray, "If off, closing the window quits. Games keep running.", "", .init(m, set(.closeToTray)));
    p.setting(window, "Minimize to the tray", saved.minimizeToTray, "", "", .init(m, set(.minimizeToTray)));
    const startup = if (m.machine.startup.heard) &m.machine.startup.items[0] else null;
    p.setting(window, "Start with Windows", if (startup) |s| s.on else null, "Opens in the tray.", if (startup) |s| s.command.slice() else "", .init(&m.machine, Machine.setStartup));

    const shots = p.box(parts, "SCREENSHOTS");
    p.setting(shots, "Use Print Screen for screenshots", saved.screenshots, "Takes all monitors. With Ctrl, only the one your mouse is on. With Alt, only the front window. Supports HDR.", "Replaces the Windows one while the launcher is open.", .init(m, set(.screenshots)));

    const making = p.box(parts, "MAKING PLUGINS");
    p.setting(making, "Show the Develop page", saved.showDevelop, "For plugins you're building.", "", .init(m, set(.showDevelop)));
    const cli = if (m.machine.cli.heard) &m.machine.cli.items[0] else null;
    p.setting(making, "Add the wraith command to PATH", if (cli) |c| c.onPath else null, "Use Wraith from a terminal.", if (cli) |c| try p.print("Adds {s}. Open a new terminal to use it.", .{c.dir.slice()}) else "", .init(&m.machine, Machine.setCli));
}

fn setTheme(x: *Machine, n: u32) void {
    const all = std.enums.values(W.Theme);
    if (n < all.len) x.setTheme(all[n]);
}

fn setOpacity(m: *Model, to: f64) void {
    m.prefs.set(.opacity, @floatCast(to));
    m.changed();
}

fn set(comptime which: std.meta.FieldEnum(Prefs.Saved)) fn (*Model, bool) void {
    return struct {
        fn set(m: *Model, on: bool) void {
            m.prefs.set(which, on);
            m.changed();
        }
    }.set;
}
