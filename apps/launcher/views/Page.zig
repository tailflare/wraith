//! What screens are built with: the model, click handlers and shared parts.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Model = @import("../model/Model.zig");
const words = @import("../model/words.zig");

const Ui = kit.Ui;

const Page = @This();

m: *Model,

/// Memory that lasts until the next build.
a: std.mem.Allocator,

/// Around a whole screen.
pub const edge = 40;

const Press = kit.handlers.Press;
const Toggled = kit.handlers.Toggled;
const Typed = kit.handlers.Typed;
const Searched = kit.handlers.Searched;
const Picked = kit.handlers.Picked;

pub fn print(p: Page, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(p.a, format, args);
}

pub fn upper(p: Page, text: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(p.a, text);
}

// `func` with `args`, then what the player gave

pub fn press(p: Page, comptime func: anytype, args: anytype) !Press {
    return kit.handlers.press(p.a, func, args);
}

pub fn toggled(p: Page, comptime func: anytype, args: anytype) !Toggled {
    return kit.handlers.toggled(p.a, func, args);
}

pub fn typed(p: Page, comptime func: anytype, args: anytype) !Typed {
    return kit.handlers.typed(p.a, func, args);
}

pub fn searched(p: Page, comptime func: anytype, args: anytype) !Searched {
    return kit.handlers.searched(p.a, func, args);
}

pub fn picked(p: Page, comptime func: anytype, args: anytype) !Picked {
    return kit.handlers.picked(p.a, func, args);
}

// Parts

/// Starts a page with a title. Returns the places for its content and for things beside the title.
pub fn titled(_: Page, ui: Ui.View, title: []const u8) struct { Ui.View, Ui.View } {
    const all = ui.with(.{ .padding = edge, .spacing = 18 }).column();
    const head = all.with(.{ .spacing = 14 }).flow();
    head.title(title);
    return .{ all, head };
}

/// Under `title`.
pub fn box(_: Page, ui: Ui.View, title: []const u8) Ui.View {
    const b = ui.with(.{ .spacing = 14 }).box();
    b.heading(title);
    return b;
}

pub fn note(_: Page, ui: Ui.View, text: []const u8) void {
    if (text.len > 0) ui.with(.{ .tone = .quiet }).text(text);
}

/// A detail line under a name.
pub fn fact(_: Page, ui: Ui.View, what: []const u8) Ui.View {
    const f = ui.with(.{ .spacing = 3 }).column();
    f.with(.{ .size = .small, .tone = .quiet }).text(what);
    return f;
}

/// On or off, with what that does.
pub fn setting(_: Page, ui: Ui.View, label: []const u8, on: ?bool, about: []const u8, tip: []const u8, changed: Toggled) void {
    const s = ui.with(.{ .spacing = 0 }).column();
    s.with(.{ .enabled = on != null, .tip = .from(tip) }).toggle(label, on orelse false, changed);
    if (about.len > 0) s.with(.{ .tone = .quiet }).text(about);
}

/// What detection found of a game, in its colours.
pub fn found(p: Page, tags: Ui.View, size: Ui.Size, engine: ?W.EngineInfo, anticheat: []const W.AntiCheat) !void {
    if (engine) |e| tags.with(.{ .size = size, .tone = .second }).tag(try p.upper(try words.detected(p.a, e)));
    for (anticheat) |one| tags.with(.{ .size = size, .tone = .danger }).tag(try p.upper(one.label.slice()));
}

/// One of several options, where `on` is the current one.
pub fn option(_: Page, ui: Ui.View, key: []const u8, tip: []const u8, on: bool, clicked: Press) Ui.View {
    const o = ui.with(.{ .key = .from(key), .tip = .from(tip), .padding = 10, .spacing = 14, .grow = 1 }).row();
    kit.parts.option(o, on, clicked);
    return o;
}
