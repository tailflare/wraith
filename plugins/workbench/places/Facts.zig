//! The Inspector's layout for facts: labels and values in collapsible sections.

const std = @import("std");
const lib_view = @import("lib_view");
const Shared = @import("../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Facts = @This();

ui: Ui.View,

/// For text and handlers, until the next build.
a: std.mem.Allocator,
shared: *Shared,
goes: Goes,

/// Where a click goes.
pub const Go = union(enum) {
    code: usize,
    hex: struct { address: usize, size: usize },

    pub fn open(go: Go, shared: *Shared) void {
        shared.go = switch (go) {
            .code => |at| .{ .in = .disassembly, .address = at },
            .hex => |x| .{ .in = .hex, .address = x.address, .size = x.size },
        };
    }
};

/// Handles clicks.
pub const Goes = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, go: Go) void,

    pub fn to(goes: Goes, go: Go) void {
        goes.func(goes.ctx, go);
    }

    /// The views of memory last used.
    pub fn usual(shared: *Shared) Goes {
        return .{ .ctx = shared, .func = struct {
            fn open(ctx: *anyopaque, go: Go) void {
                go.open(@ptrCast(@alignCast(ctx)));
            }
        }.open };
    }
};

/// Each with at least this.
const column_w = 270;

pub fn init(ui: Ui.View, a: std.mem.Allocator, shared: *Shared, goes: ?Goes) Facts {
    return .{ .ui = ui, .a = a, .shared = shared, .goes = goes orelse .usual(shared) };
}

fn in(f: *const Facts, ui: Ui.View) Facts {
    return .{ .ui = ui, .a = f.a, .shared = f.shared, .goes = f.goes };
}

/// As many as fit side by side.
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

/// A part of it, with the rest of its title for tools, in its `ui`'s corner.
pub fn head(f: *const Facts, key: []const u8, label: []const u8) Facts {
    const part = f.ui.with(.{ .key = .from(key), .size = .small, .spacing = 4 }).section(label);
    // Its tools go at the right
    part.corner().with(.{ .key = .from("space"), .grow = 1 }).text("");
    return f.in(part);
}

/// Rows about the one above.
pub fn under(f: *const Facts, key: []const u8) Facts {
    return f.in(f.ui.with(.{ .key = .from(key), .spacing = 4, .padding = 6 }).column());
}

/// The space after `label`, for more than plain text.
pub fn room(f: *const Facts, label: []const u8) Ui.View {
    // One without has its room still
    return f.ui.with(.{ .spacing = 4 }).named(if (label.len > 0) label else " ");
}

/// Copied when it's clicked.
pub fn say(f: *const Facts, label: []const u8, tone: Ui.Tone, text: []const u8) void {
    if (text.len == 0) return;
    const r = f.room(label);
    r.with(.{ .tone = tone, .grow = 1, .cut = true }).text(text);
    r.press(lib_view.handlers.press(f.a, Shared.copy, .{ f.shared, text }) catch return);
}

/// Somewhere to go, which a click does.
pub fn to(f: *const Facts, label: []const u8, text: []const u8, go: Go) void {
    f.link(f.room(label), text, go);
}

/// Makes all of `ui` a link there.
pub fn link(f: *const Facts, ui: Ui.View, text: []const u8, go: Go) void {
    ui.with(.{ .key = .from("to"), .tone = .main, .grow = 1, .cut = true }).text(text);
    ui.press(lib_view.handlers.press(f.a, Goes.to, .{ f.goes, go }) catch return);
}

/// With no label, in as many lines as it takes.
pub fn note(f: *const Facts, tone: Ui.Tone, text: []const u8) void {
    f.ui.with(.{ .tone = tone }).text(text);
}
