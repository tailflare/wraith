//! The layout for facts about something: labels and values in collapsible sections.

const std = @import("std");
const lib_view = @import("lib_view");
const Common = @import("Common.zig");
const ids = @import("assets/ids.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Facts = @This();

ui: Ui.View,

/// For text and handlers, until the next build.
a: std.mem.Allocator,
common: *Common,
goes: ?Goes,

pub const Go = union(enum) {
    code: usize,
    hex: struct { address: usize, size: usize },
};

pub const Goes = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, go: Go) void,

    pub fn to(goes: Goes, go: Go) void {
        goes.func(goes.ctx, go);
    }
};

const column_w = 270;

/// Without `goes`, clicks go where they do in the rest of the tool.
pub fn init(ui: Ui.View, a: std.mem.Allocator, common: *Common, goes: ?Goes) Facts {
    return .{ .ui = ui, .a = a, .common = common, .goes = goes orelse common.goes };
}

fn in(f: *const Facts, ui: Ui.View) Facts {
    return .{ .ui = ui, .a = f.a, .common = f.common, .goes = f.goes };
}

/// Side by side if they fit.
pub fn halves(f: *const Facts) [2]Facts {
    const grid = f.ui.with(.{ .key = .from("halves") }).grid(column_w);
    return .{ f.in(grid.with(.{ .key = .from("first") }).column()), f.in(grid.with(.{ .key = .from("second") }).column()) };
}

/// A name with a line about it. Returns the place for tools on its right.
pub fn heading(f: *const Facts, about: []const u8, name: []const u8) Ui.View {
    const tools = f.ui.with(.{ .key = .from("name") }).subject(name);
    _ = f.ui.with(.{ .key = .from("about"), .size = .small }).subject(about);
    return tools;
}

/// Tools go in its `ui`'s corner, beside the title.
pub fn head(f: *const Facts, key: []const u8, label: []const u8) Facts {
    const part = f.ui.with(.{ .key = .from(key), .size = .small, .spacing = 4 }).section(label);
    // Push the tools to the right
    part.corner().with(.{ .key = .from("space"), .grow = 1 }).text("");
    return f.in(part);
}

/// Rows about the one above.
pub fn under(f: *const Facts, key: []const u8) Facts {
    return f.in(f.ui.with(.{ .key = .from(key), .spacing = 4, .padding = 6 }).column());
}

/// The space after `label`, for more than plain text.
pub fn room(f: *const Facts, label: []const u8) Ui.View {
    // Keep the space for an empty label
    return f.ui.with(.{ .spacing = 4 }).named(if (label.len > 0) label else " ");
}

/// Copied when clicked.
pub fn say(f: *const Facts, label: []const u8, tone: Ui.Tone, text: []const u8) void {
    if (text.len == 0) return;
    const r = f.room(label);
    r.with(.{ .tone = tone, .grow = 1, .cut = true }).text(text);
    r.press(lib_view.handlers.press(f.a, Common.copy, .{ f.common, text }) catch return);
}

/// Leads to `go` when clicked.
pub fn to(f: *const Facts, label: []const u8, text: []const u8, go: Go) void {
    f.link(f.room(label), text, go);
}

/// Opened by a click if it exists.
pub fn asset(f: *const Facts, label: []const u8, id: W.AssetId) void {
    const text = ids.textOf(f.a, id);
    const number = f.common.api.assets().withId(id) orelse return f.say(label, .plain, text);
    const r = f.room(label);
    r.with(.{ .tone = .main, .grow = 1, .cut = true, .tip = .from(text) }).text(if (id.kind == .path) std.fs.path.basenamePosix(text) else text);
    r.press(lib_view.handlers.press(f.a, openAsset, .{ f.common, number }) catch return);
}

fn openAsset(common: *Common, number: u32) void {
    common.tool.openDocument(.of(.{ .asset = .{ .asset = number, .item = .none } }));
}

/// All of `ui` leads to `go`.
pub fn link(f: *const Facts, ui: Ui.View, text: []const u8, go: Go) void {
    ui.with(.{ .key = .from("to"), .tone = .main, .grow = 1, .cut = true }).text(text);
    const goes = f.goes orelse return;
    ui.press(lib_view.handlers.press(f.a, Goes.to, .{ goes, go }) catch return);
}

/// Without a label, on as many lines as it needs.
pub fn note(f: *const Facts, tone: Ui.Tone, text: []const u8) void {
    f.ui.with(.{ .tone = tone }).text(text);
}
