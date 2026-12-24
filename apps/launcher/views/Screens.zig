//! The launcher's window: sidebar, page, log and errors. `run` and `changed` are for the model's thread, `draw` for the window's.

const std = @import("std");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const os = @import("lib_os");
const Themes = @import("shared_themes");
const W = @import("wraith").Wraith;
const Model = @import("../model/Model.zig");
const LogBox = @import("LogBox.zig");
const Nav = @import("Nav.zig");
const Update = @import("Update.zig");
const Page = @import("Page.zig");
const ErrorBox = @import("ErrorBox.zig");
const pages = @import("pages.zig");
const backdrop = @import("backdrop.zig");

const paint = kit.paint;
const Rect = paint.Rect;

const Screens = @This();

pub const width = 1200;
pub const height = 760;

m: *Model,
themes: Themes,

/// The current theme. Any thread.
theme: os.atomic.Value(W.Theme),

panel: *kit.Panel,
nav: Nav,
update: Update,
log_box: LogBox,
error_box: ErrorBox,

/// The page's memory, until the next build.
last: std.heap.ArenaAllocator,

/// In place, as its panel points at it.
pub fn init(s: *Screens, a: std.mem.Allocator, m: *Model, themes: Themes) !void {
    s.* = .{ .m = m, .themes = themes, .theme = .init(m.prefs.saved.theme), .panel = undefined, .nav = try .init(a, m), .update = undefined, .log_box = .init(a, m), .error_box = .{ .a = a }, .last = .init(a) };
    errdefer s.nav.deinit();
    s.update = try .init(a, m);
    errdefer s.update.deinit();
    s.panel = try .create(.{ .a = a, .build = .init(s, build), .wake = .{ .ctx = s, .func = wake } });
}

/// Call when neither thread is using it.
pub fn deinit(s: *Screens) void {
    s.panel.destroy();
    s.nav.deinit();
    s.update.deinit();
    s.log_box.deinit();
    s.error_box.deinit();
    s.last.deinit();
}

fn wake(_: *anyopaque) void {
    Model.bell.set();
}

pub fn changed(s: *Screens) void {
    s.nav.tell();
    s.update.tell();
    s.log_box.tell();
    s.panel.changed();
}

/// What the player did is done, and the page built again as it needs to be.
pub fn run(s: *Screens) void {
    s.log_box.run();
    s.panel.run();
}

fn build(s: *Screens, ui: kit.Ui.View) void {
    _ = s.last.reset(.retain_capacity);
    pages.show(.{ .m = s.m, .a = s.last.allocator() }, ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

/// A `kit.Window`'s.
pub fn draw(ctx: *anyopaque, surface: *kit.Surface) void {
    const s: *Screens = @ptrCast(@alignCast(ctx));
    const ui = &surface.ui;
    ui.theme = s.themes.of(s.theme.load(.monotonic)).*;
    s.m.covers.begin(surface.scale);
    const all = surface.room;
    const page: Rect = .{ .x = all.x + Nav.width, .y = all.y, .w = @max(all.w - Nav.width, 1), .h = all.h };
    const rest = s.log_box.room(page);
    {
        c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
        c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
        c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
        _ = c.ImGui_Begin("Wraith", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoBringToFrontOnFocus);
        c.ImGui_PopStyleVarEx(2);
        defer c.ImGui_End();
        ui.begin();
        // Nothing else while Wraith updates
        if (s.update.draw(ui, all)) return;
        backdrop.draw(ui, page);
        s.panel.show(ui, rest);
        s.nav.draw(ui, .{ .x = all.x, .y = all.y, .w = Nav.width, .h = all.h });
    }
    s.log_box.draw(ui, page);
    s.error_box.draw(ui, all);
    const over: paint.Painter = .{ .list = c.ImGui_GetForegroundDrawList().? };
    over.scanlines(all, paint.fade(paint.rgb(0), 0.08 * ui.theme.shadow), 3, 1);
}
