//! Wraith's version and updates. The daemon installs them, or only offers them while a game has Wraith.

const std = @import("std");
const os = @import("lib_os");
const C = @import("shared_commands").Commands;
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Updates = @This();

m: *Model,

/// The daemon's last answer, one at most.
now: Cached(C.Updates, "Wraith.Commands.Updates") = .{},

/// Asked for here, and running.
asked: bool = false,

/// Set by the window thread.
wanted: os.atomic.Value(bool) = .init(false),

/// Set by the window thread.
check_wanted: os.atomic.Value(bool) = .init(false),

/// The player's check is running.
checking: bool = false,

/// The player's check finished.
looked: bool = false,

pub fn deinit(u: *Updates) void {
    u.now.clear();
}

pub fn info(u: *const Updates) ?*const C.Updates {
    return if (u.now.items.len == 1) &u.now.items[0] else null;
}

/// It takes over the window.
pub fn showing(u: *const Updates) bool {
    const x = u.info() orelse return u.asked;
    return u.asked or x.step == .downloading or x.step == .installing or x.step == .restarting;
}

pub fn offered(u: *const Updates) ?[]const u8 {
    const x = u.info() orelse return null;
    return if (x.step == .idle and x.canUpdate) x.newest.optional() else null;
}

pub fn ask(u: *Updates) void {
    const d = u.m.daemon orelse return;
    u.m.calls.askQuietly(d.updates(), u, heard);
}

fn heard(u: *Updates, answer: ?C.Updates) void {
    const x = answer orelse return;
    u.now.set(u.m.a, u.m.unit, &.{x});
    u.m.changed();
}

/// Any thread.
pub fn want(u: *Updates) void {
    u.wanted.store(true, .release);
    Model.bell.set();
}

/// Each model step. Does nothing without the daemon.
pub fn step(u: *Updates) void {
    if (u.wanted.swap(false, .acq_rel)) u.update();
    if (u.check_wanted.swap(false, .acq_rel)) u.check();
}

/// Any thread.
pub fn wantCheck(u: *Updates) void {
    u.check_wanted.store(true, .release);
    Model.bell.set();
}

/// A new version arrives through `changes`.
fn check(u: *Updates) void {
    const d = u.m.daemon orelse return;
    if (u.checking) return;
    u.checking = true;
    _ = u.m.calls.ask(d.checkUpdates(), u, checked);
    u.m.changed();
}

fn checked(u: *Updates, answer: ?void) void {
    u.checking = false;
    u.looked = answer != null;
    u.m.changed();
}

pub fn update(u: *Updates) void {
    const d = u.m.daemon orelse return;
    if (u.asked) return;
    u.asked = true;
    _ = u.m.calls.ask(d.updateWraith(), u, updated);
    u.m.changed();
}

fn updated(u: *Updates, answer: ?void) void {
    // The daemon and launcher restart, so leave `asked` set
    if (answer == null) u.asked = false;
    u.m.changed();
}
