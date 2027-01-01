//! The player's windows and features besides the bar, like tweaks, plugins, settings, screenshots and muting.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const About = @import("About.zig");
const Log = @import("Log.zig");
const Freecam = @import("Freecam.zig");
const FrameLimit = @import("FrameLimit.zig");
const Fullscreen = @import("Fullscreen.zig");
const HudTweak = @import("HudTweak.zig");
const LicensesPage = @import("LicensesPage.zig");
const Looks = @import("Looks.zig");
const Muting = @import("Muting.zig");
const Pads = @import("Pads.zig");
const Page = @import("Page.zig").Page;
const PlayerTweaks = @import("PlayerTweaks.zig");
const PluginLicensesPage = @import("PluginLicensesPage.zig");
const PluginsPage = @import("PluginsPage.zig");
const Screenshots = @import("Screenshots.zig");
const SettingsPage = @import("SettingsPage.zig");
const SpeedTweak = @import("SpeedTweak.zig");
const TweaksPage = @import("TweaksPage.zig");
const Saved = @import("wraith_shell").Wraith.Shell;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const std_options: std.Options = .{ .log_level = .info, .logFn = builtin.logFn };
pub const panic = builtin.panic;

const Shell = struct {
    wraith: W.Api = .none,
    heaps: builtin.Heaps(enum { main }) = undefined,
    looks: Looks = undefined,
    muting: Muting = undefined,
    pads: Pads = undefined,
    fullscreen: Fullscreen = undefined,
    frame_limit: FrameLimit = undefined,
    hud: HudTweak = undefined,
    speed: SpeedTweak = undefined,
    freecam: Freecam = undefined,
    shots: Screenshots = undefined,
    wants: PlayerTweaks.Wants = .{},

    tweaks_page: ?*Page(TweaksPage) = null,
    plugin_licenses_page: ?*Page(PluginLicensesPage) = null,
    plugins_page: ?*Page(PluginsPage) = null,
    settings_page: ?*Page(SettingsPage) = null,
    log_page: ?*Page(Log) = null,
    licenses_page: ?*Page(LicensesPage) = null,
    about_page: ?*Page(About) = null,

    frames: Skry.Owned = .none,
    keys: W.InputContext = .none,
    changes: [3]Skry.Owned = @splat(.none),

    /// For `tweaks_page`, each frame.
    looks_again: Skry.Owned = .none,

    pub fn start(s: *Shell, given: W.Api) Skry.Promise(W.StartError) {
        s.wraith = given;
        s.heaps = .init(given);
        builtin.log_a = s.heaps.get(.main);
        builtin.log = given.log();
        builtin.tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
        const result: W.StartError.Error!void = if (s.open()) {} else |err| failed: {
            std.log.err("can't start: {t}", .{err});
            s.close();
            break :failed error.Failed;
        };
        return .ready(given.runtime(), result);
    }

    fn open(s: *Shell) !void {
        const api = s.wraith;
        const a = s.heaps.get(.main);
        s.looks.start(api, a);
        s.muting = .init(api);
        s.pads = .init(api);
        s.fullscreen = .{ .api = api };
        s.frame_limit = .{ .api = api };
        s.hud = .{ .api = api };
        s.speed = .{ .api = api };
        s.freecam = .{ .api = api };
        s.shots = .{ .a = a, .api = api };
        // First, as the game may be about to create its device
        try s.fullscreen.start();
        try s.frame_limit.start();
        s.frames = try PlayerTweaks.start(a, api, &s.wants);
        const ours = api.settings().of(Saved.Overlay);
        const wraiths = api.settings().of(W.OverlaySettings);
        s.follow(ours.get());
        s.followOverlay(wraiths.get());
        s.tweaks_page = try .open(a, api, TweaksPage.options, .init(a, api));
        s.plugin_licenses_page = try .open(a, api, PluginLicensesPage.options, .init(a, api));
        s.plugins_page = try .open(a, api, PluginsPage.options, .init(a, api, s.plugin_licenses_page.?));
        s.settings_page = try .open(a, api, SettingsPage.options, .{ .settings = .init(a, api, null) });
        s.log_page = try .open(a, api, Log.options, .{ .log = api.log(), .arena = .init(a) });
        s.licenses_page = try .open(a, api, LicensesPage.options, .{ .api = api });
        s.about_page = try .open(a, api, About.options, .{ .api = api, .log = s.log_page.?.panel, .licenses = s.licenses_page.?.panel });
        s.looks_again = api.phases().on(W.DrawUi, .init(s, lookAgain));
        if (s.looks_again.table == null) return error.Closing;
        s.changes = .{ api.settings().changed(.init(s, settingsChanged)), ours.changed(.init(s, follow)), wraiths.changed(.init(s, followOverlay)) };
        for (s.changes) |x| if (x.table == null) return error.Closing;
        try s.shots.start();
        try s.muting.start();
        try s.pads.start();
        try s.hud.attach();
        try s.speed.attach();
        try s.freecam.attach();
        s.keys = api.input().context(true);
        if (s.keys.table == null) return error.Closing;
        _ = try s.keys.bindKey(Saved.Screenshots, "take", .{ .inTools = false }, .init(&s.shots, whenPressed(Screenshots.take)));
        _ = try s.keys.bindKey(Saved.Audio, "mute", .{ .inTools = false }, .init(&s.muting, whenPressed(Muting.toggle)));
        s.keys.enable(true);
    }

    fn whenPressed(comptime function: anytype) fn (@typeInfo(@TypeOf(function)).@"fn".param_types[0].?, W.InputEvent) void {
        return struct {
            fn heard(x: @typeInfo(@TypeOf(function)).@"fn".param_types[0].?, e: W.InputEvent) void {
                if (e.what.get()) |what| if (what == .press) function(x);
            }
        }.heard;
    }

    fn lookAgain(s: *Shell) void {
        const p = s.tweaks_page.?;
        if (p.panel.isOpen() and p.of.isStale()) p.panel.changed();
        const plugins = s.plugins_page.?;
        if (plugins.panel.isOpen() and plugins.of.isStale()) plugins.panel.changed();
        const log = s.log_page.?;
        if (!log.panel.isOpen() and s.wraith.bar().isOpen()) log.of.look(log.panel);
    }

    fn settingsChanged(s: *Shell) void {
        s.settings_page.?.panel.changed();
        s.tweaks_page.?.panel.changed();
        s.log_page.?.panel.changed();
    }

    fn follow(s: *Shell, to: Saved.Overlay) void {
        s.wants.lists.store(to.tweaksOnScreen, .monotonic);
        s.wants.says.store(to.tweakToasts, .monotonic);
        s.wraith.log().setLimit(@as(u64, to.logSize) << 20);
    }

    fn followOverlay(s: *Shell, to: W.OverlaySettings) void {
        s.wants.opacity.store(to.opacity, .monotonic);
        s.wants.scale.store(to.scale, .monotonic);
    }

    pub fn stop(s: *Shell) Skry.Done {
        s.close();
        return .ready(s.wraith.runtime());
    }

    /// What can still be called is freed when the plugin unloads.
    fn close(s: *Shell) void {
        inline for (.{ &s.changes[0], &s.changes[1], &s.changes[2], &s.looks_again, &s.keys, &s.frames }) |x| {
            x.drop();
            x.* = .none;
        }
        // In order: About opens the log and licences, and Plugins a plugin's licences
        inline for (.{ &s.about_page, &s.licenses_page, &s.log_page, &s.settings_page, &s.plugins_page, &s.plugin_licenses_page, &s.tweaks_page }) |page| {
            if (page.*) |p| p.close();
            page.* = null;
        }
        s.hud.detach();
        s.speed.detach();
        s.freecam.detach();
        s.muting.stop();
        s.pads.stop();
        s.fullscreen.stop();
        s.frame_limit.stop();
        s.shots.stop();
    }
};

var shell: Shell = .{};

comptime {
    W.entry.give(&shell);
}

test {
    _ = About;
    _ = Log;
    _ = LicensesPage;
    _ = Looks;
    _ = PlayerTweaks;
    _ = @import("Rows.zig");
    _ = SettingsPage;
    _ = TweaksPage;
}
