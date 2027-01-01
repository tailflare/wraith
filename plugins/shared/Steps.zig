//! Turns changes into undo steps when the mouse is released. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const W = wraith.Wraith;

const Steps = @This();

a: std.mem.Allocator,
api: W.Api,

/// The step to make. Empty if nothing changed.
title: lib_view.Text = .{},

pub fn deinit(s: *Steps) void {
    s.title.deinit();
}

pub fn did(s: *Steps, title: []const u8) void {
    s.title.set(s.a, title) catch {};
}

/// Call each frame.
pub fn follow(s: *Steps) void {
    if (!s.api.windows().mouse().buttons.left) s.finish();
}

/// Makes the step now, even in the middle of a drag.
pub fn finish(s: *Steps) void {
    if (s.title.get().len == 0) return;
    s.api.history().step(s.title.get());
    s.title.clear();
}
