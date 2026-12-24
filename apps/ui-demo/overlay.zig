//! The overlay over a fake game, with its bar, windows and toasts.

const std = @import("std");
const c = @import("lib_imgui").c;
const kit = @import("lib_ui");
const camera = @import("camera.zig");
const settings = @import("settings.zig");
const paint = kit.paint;
const Widgets = kit.Widgets;
const Windows = kit.Windows;
const Rect = paint.Rect;
const fade = paint.fade;
const icon = kit.icon.named;

const Page = enum { settings, tweaks, workbench, studio, console, drift, about, colour };

/// On the bar, in its order.
const on_bar = [_]Page{ .settings, .tweaks, .workbench, .studio, .console, .drift, .about };

var windows: Windows = undefined;
var bar: kit.Bar = undefined;
var dev_bar: kit.DevBar = .{};
var toasts: kit.Toasts = undefined;
var pages: std.EnumArray(Page, *Windows.Page) = undefined;
var shown = true;
var called = true;

/// The last toast's id.
var last: u32 = 0;

/// A toast about something still going, and how far it is.
var saving: ?struct { id: u32, from: ?f64 = null } = null;

pub fn open(a: std.mem.Allocator) !void {
    windows = .init(a);
    bar = .init(a);
    toasts = .init(a);
    try settings.open(a);
    const Like = struct { []const u8, ?u21, [2]f32, ?[2]f32, *const fn (*Widgets, Rect) void };
    for (std.enums.values(Page), [_]Like{
        .{ "Settings", icon("settings"), .{ 520, 470 }, null, settings.show },
        .{ "Tweaks", icon("sliders-horizontal"), .{ 640, 376 }, .{ 300, 150 }, tweaksPage },
        .{ "Workbench", icon("app-window"), .{ 760, 480 }, null, empty },
        .{ "Studio", icon("camera"), .{ 560, 640 }, null, camera.show },
        .{ "Console", icon("terminal"), .{ 520, 230 }, .{ 64, 52 }, console },
        .{ "Drift Trainer", null, .{ 420, 260 }, null, empty },
        .{ "About", icon("wraith"), .{ 380, 400 }, null, about },
        .{ "Colour", icon("palette"), .{ 300, 150 }, .{ 900, 60 }, colour },
    }) |page, like| pages.set(page, try windows.add(.{
        .title = like[0],
        .icon = like[1],
        .size = .{ .x = like[2][0], .y = like[2][1] },
        .at = if (like[3]) |at| .{ .x = at[0], .y = at[1] } else null,
        .fixed = page == .colour or page == .about,
        .draw = .{ .ctx = @constCast(like[4]), .func = run },
    }));
    for ([_]Page{ .colour, .console, .tweaks }) |page| try windows.open(pages.get(page));
    _ = push(.{ .kind = .success, .title = .from("Wraith is ready"), .text = .from("Press Insert to hide the bar."), .seconds = 12 });
    save();
    _ = push(.{ .kind = .warning, .title = .from("Boost hook missing"), .text = .from("Endless boost needs one this build doesn't have."), .seconds = 20 });
}

pub fn close() void {
    settings.close();
    windows.deinit();
    bar.deinit();
    toasts.deinit();
}

fn run(ctx: *anyopaque, w: *Widgets, r: Rect) void {
    const page: *const fn (*Widgets, Rect) void = @ptrCast(@alignCast(ctx));
    page(w, r);
}

pub fn draw(w: *Widgets, all: Rect) void {
    const back = w.p;
    w.p = w.painter(c.ImGui_GetBackgroundDrawList().?);
    world(w, all);
    w.p = back;

    if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Insert, false)) shown = !shown;
    if (shown) _ = windows.draw(w, all, true);
    var tiles: [on_bar.len]kit.Bar.Tile = undefined;
    for (&tiles, on_bar) |*to, page| to.* = tile(page);
    const facts = [_]kit.Ui.Fact{ .{ .value = .from("144 fps"), .tone = .main }, .{ .value = .from("6.9 ms") }, .{ .value = .from("D3D11") }, .{ .value = .from("x64") }, .{ .name = .from("pid"), .value = .from("18244") }, .{ .value = .from("21:07"), .tone = .second } };
    var listed: [12]kit.DevBar.Window = undefined;
    var n: usize = 0;
    for (std.enums.values(Page)) |page| {
        const of = pages.get(page);
        if (of.frame == null) continue;
        listed[n] = .{ .key = n, .title = of.title, .icon = of.of.icon, .focused = windows.inUse(of) };
        n += 1;
    }
    const others = n;
    for ([_][]const u8{ "Workbench", "Replay 12, laps and splits" }, 0..) |title, i| {
        listed[n] = .{ .key = 100 + n, .title = title, .icon = if (i == 0) icon("app-window") else null, .minimized = i == 1, .minimizes = true };
        n += 1;
    }
    const developer = settings.developer;
    const tools = [_]kit.Bar.Tile{tile(.workbench)};
    if (dev_bar.draw(w, all, .{ .tiles = &tools, .windows = listed[0..n], .facts = &facts, .place = developer orelse .top, .show = shown and developer != null })) |pressed| switch (pressed) {
        .tile => |id| windows.toggle(pages.get(@fromBackingInt(@intCast(id)))) catch {},
        .window => |x| if (x.which < others) {
            var at: usize = 0;
            for (std.enums.values(Page)) |page| if (pages.get(page).frame != null) {
                if (at == x.which) {
                    if (x.what == .close) windows.close(pages.get(page)) else windows.open(pages.get(page)) catch {};
                    break;
                }
                at += 1;
            };
        },
    };
    const rest = if (developer) |place| dev_bar.rest(all, place) else all;
    if (bar.draw(w, rest, .{ .tiles = &tiles, .show = shown, .place = settings.bar })) |id| {
        const page: Page = @fromBackingInt(@intCast(id));
        if (page == .drift) called = false;
        windows.toggle(pages.get(page)) catch {};
    }
    going(w.time);
    toasts.draw(w, rest, settings.toasts, bar.base.rect);
}

fn tile(page: Page) kit.Bar.Tile {
    const of = pages.get(page);
    return .{
        .id = @backingInt(page),
        .label = of.title,
        .icon = of.of.icon,
        .group = switch (page) {
            .settings, .tweaks => 0,
            .about => 2,
            else => 1,
        },
        .state = .{ .open = of.frame != null, .focused = windows.inUse(of), .attention = page == .drift and called },
    };
}

pub fn push(toast: kit.Ui.Toast) u32 {
    last += 1;
    toasts.push(last, toast);
    return last;
}

/// As a plugin would while it saves something.
pub fn save() void {
    if (saving == null) saving = .{ .id = push(.{ .title = .from("Saving replay"), .text = .from("Lap 3 of 5, 48 MB"), .seconds = 0, .progress = .from(0) }) };
}

fn going(time: f64) void {
    const s = if (saving) |*s| s else return;
    s.from = s.from orelse time;
    const part: f32 = @floatCast((time - s.from.?) / 6);
    if (part < 1) {
        _ = toasts.update(s.id, .{ .title = .from("Saving replay"), .text = .from("Lap 3 of 5, 48 MB"), .seconds = 0, .progress = .from(part) });
        return;
    }
    _ = toasts.update(s.id, .{ .kind = .success, .title = .from("Replay saved"), .text = .from("laps-12.replay") });
    saving = null;
}

/// Something bright and busy, to test that text stays readable.
fn world(w: *Widgets, r: Rect) void {
    const p = w.p;
    const horizon = r.h * 0.62;
    p.down(.{ .x = 0, .y = 0, .w = r.w, .h = horizon }, &.{ .{ .at = 0, .color = paint.rgb(0x24356b) }, .{ .at = 0.6, .color = paint.rgb(0xc9668a) }, .{ .at = 1, .color = paint.rgb(0xffc27a) } });
    p.disc(.{ .x = r.w * 0.7, .y = horizon - 170, .w = 220, .h = 220 }, 0, 0.77, paint.rgb(0xfff0c4));
    p.down(.{ .x = 0, .y = horizon, .w = r.w, .h = r.h - horizon }, &.{ .{ .at = 0, .color = paint.rgb(0x4c6b52) }, .{ .at = 1, .color = paint.rgb(0x1d2f2a) } });
    var x: f32 = 0;
    var i: u32 = 1;
    while (x < r.w) : (i += 1) {
        const n: f32 = @floatFromInt((i * 7919) % 97);
        const wide = 34 + @mod(n * 3, 50);
        const high = 60 + n * 2.1;
        p.fill(.{ .x = x, .y = horizon - high, .w = wide, .h = high + 12 }, paint.mix(paint.rgb(0x2c2f4f), paint.rgb(0x5a4668), n / 97));
        x += wide + 6;
    }
}

// The windows' contents

const Tweak = struct { id: [*:0]const u8, name: []const u8, note: []const u8, on: bool = false, value: ?f32 = null, unit: []const u8 = "", most: f32 = 1 };
var tweaks = [_]Tweak{
    .{ .id = "fov", .name = "Field of view", .note = "How wide the camera sees.", .on = true, .value = 0.55, .unit = "°", .most = 140 },
    .{ .id = "speed", .name = "Game speed", .note = "Everything at once, physics too.", .value = 0.25, .unit = "x", .most = 4 },
    .{ .id = "hud", .name = "Hide the HUD", .note = "For screenshots.", .on = true },
    .{ .id = "fuel", .name = "Endless boost", .note = "Boost never runs out.", .on = true },
};

fn tweaksPage(w: *Widgets, r: Rect) void {
    for (&tweaks, 0..) |*one, i| tweakRow(w, .{ .x = r.x + 17, .y = r.y + 16 + @as(f32, @floatFromInt(i)) * 74, .w = r.w - 34, .h = 64 }, one);
}

fn tweakRow(w: *Widgets, r: Rect, one: *Tweak) void {
    const t = &w.theme.colors;
    const p = w.p;
    w.card(r, one.on);
    if (one.on) p.fill(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, t.accent);
    const room = r.w - 36 - Widgets.switch_w - if (one.value != null) @as(f32, 250) else 16;
    p.textWithin(w.strong(17), r.x + 18, r.y + 10, room, one.name);
    p.textWithin(w.body(14).in(t.dim), r.x + 18, r.y + 34, room, one.note);
    if (one.value) |*v| {
        const track: Rect = .{ .x = r.right() - 300, .y = r.y + 18, .w = 150, .h = 28 };
        _ = w.track(one.id, track, v);
        var buf: [32]u8 = undefined;
        const n = v.* * one.most;
        const text = (if (one.most > 10) std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ n, one.unit }) else std.fmt.bufPrint(&buf, "{d:.2}{s}", .{ n, one.unit })) catch unreachable;
        p.textIn(w.mono(14).in(t.accent), .{ .x = track.right(), .y = r.y, .w = 66, .h = r.h }, .right, text);
    }
    c.ImGui_PushID("switch");
    defer c.ImGui_PopID();
    _ = w.toggle(one.id, r.right() - 18 - Widgets.switch_w, r.y + 19, &one.on, false);
}

fn console(w: *Widgets, r: Rect) void {
    const t = &w.theme.colors;
    for ([_]struct { []const u8, paint.Color }{
        .{ "12:04:11  drift   attached to the car", t.soft },
        .{ "12:04:11  studio  ready, F8 opens it", t.soft },
        .{ "12:04:38  drift   no boost hook here", t.warn },
        .{ "12:05:02  lua     main.lua reloaded", t.accent },
        .{ "12:05:09  drift   laps saved", t.soft },
    }, 0..) |line, i| w.p.textWithin(w.mono(14).in(line[1]), r.x + 18, r.y + 14 + @as(f32, @floatFromInt(i)) * 25, r.w - 36, line[0]);
}

fn colour(w: *Widgets, r: Rect) void {
    const t = &w.theme.colors;
    const chip: Rect = .{ .x = r.x + 18, .y = r.y + 18, .w = 72, .h = 72 };
    w.p.shade(paint.Shape.rect(chip).slice(), .{ .x = chip.x, .y = chip.y }, .{ .x = chip.right(), .y = chip.bottom() }, &w.theme.neonStops());
    _ = w.p.text(w.body(17), chip.right() + 14, r.y + 30, "Underglow");
    _ = w.p.text(w.mono(14).in(t.accent), chip.right() + 14, r.y + 56, "#3DF2FF");
}

fn about(w: *Widgets, r: Rect) void {
    const t = &w.theme.colors;
    const bob: f32 = @floatCast(4 * @sin(w.time * 2));
    w.icon(.{ .x = r.x, .y = r.y + 20 + bob, .w = r.w, .h = 200 }, 145, t.text, icon("wraith"));
    w.p.textIn(w.title(), .{ .x = r.x, .y = r.y + 236, .w = r.w, .h = 44 }, .center, "WRAITH");
    w.p.textIn(w.body(16).in(t.soft), .{ .x = r.x, .y = r.y + 286, .w = r.w, .h = 24 }, .center, "The UI demo, over a made-up game");
}

fn empty(w: *Widgets, r: Rect) void {
    w.p.textIn(w.body(16).in(w.theme.colors.dim), r, .center, "Nothing here yet");
}
