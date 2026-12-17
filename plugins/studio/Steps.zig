//! Turns changes made in Studio into undo steps when the mouse is released. The window's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const W = wraith.Wraith;

const Steps = @This();

a: std.mem.Allocator,
api: W.Api,

/// Empty for nothing.
title: lib_view.Text = .{},

pub fn deinit(s: *Steps) void {
    s.title.deinit();
}

pub fn did(s: *Steps, title: []const u8) void {
    s.title.set(s.a, title) catch {};
}

/// Each frame.
pub fn follow(s: *Steps) void {
    if (s.title.get().len == 0 or s.api.windows().mouse().buttons.left) return;
    s.api.history().step(.from(s.title.get()));
    s.title.clear();
}
