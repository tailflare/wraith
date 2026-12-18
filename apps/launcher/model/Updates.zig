//! Wraith's version and its updates, which the daemon looks for: shown as it installs one, and offered while a game runs Wraith.

const std = @import("std");
const os = @import("lib_os");
const C = @import("shared_commands").Commands;
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Updates = @This();

m: *Model,

/// The daemon's last answer, one at most.
now: Cached(C.Updates, "Wraith.Commands.Updates") = .{},
watching: bool = false,

/// This launcher asked for an update that isn't over.
asked: bool = false,

/// The player asked for one, from the window's thread.
wanted: os.atomic.Value(bool) = .init(false),

/// The player asked the daemon to look now, from the window's thread.
check_wanted: os.atomic.Value(bool) = .init(false),

/// A look the player asked for isn't over.
checking: bool = false,

/// A look the player asked for is over.
looked: bool = false,

pub fn deinit(u: *Updates) void {
    u.now.clear();
}

pub fn joined(u: *Updates) void {
    u.watching = false;
    u.watch();
}

/// The daemon's last answer.
pub fn info(u: *const Updates) ?*const C.Updates {
    return if (u.now.items.len == 1) &u.now.items[0] else null;
}

/// Whether the whole window shows it.
pub fn showing(u: *const Updates) bool {
    const x = u.info() orelse return u.asked;
    return u.asked or x.step == .downloading or x.step == .installing or x.step == .restarting;
}

/// What can be offered, null if nothing is.
pub fn offered(u: *const Updates) ?[]const u8 {
    const x = u.info() orelse return null;
    return if (x.step == .idle and x.canUpdate) x.newest.optional() else null;
}

fn watch(u: *Updates) void {
    const d = u.m.daemon orelse return;
    if (u.watching) return;
    u.watching = true;
    u.m.calls.askQuietly(d.updates(if (u.info()) |x| x.change else 0), u, heard);
}

fn heard(u: *Updates, answer: ?C.Updates) void {
    u.watching = false;
    // Not again till it's back
    const x = answer orelse return;
    u.now.set(u.m.a, u.m.unit, &.{x});
    u.m.changed();
    u.watch();
}

/// From any thread.
pub fn want(u: *Updates) void {
    u.wanted.store(true, .release);
    Model.bell.set();
}

/// On each of the model's steps while the daemon's there.
pub fn step(u: *Updates) void {
    if (u.wanted.swap(false, .acq_rel)) u.update();
    if (u.check_wanted.swap(false, .acq_rel)) u.check();
}

/// From any thread.
pub fn wantCheck(u: *Updates) void {
    u.check_wanted.store(true, .release);
    Model.bell.set();
}

/// The daemon looks for a newer one now, whenever it last did. What it finds comes as it's watched.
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

/// Installs the newest version.
pub fn update(u: *Updates) void {
    const d = u.m.daemon orelse return;
    if (u.asked) return;
    u.asked = true;
    _ = u.m.calls.ask(d.update(), u, updated);
    u.m.changed();
}

fn updated(u: *Updates, answer: ?void) void {
    // Done, the daemon restarts, and so does this
    if (answer == null) u.asked = false;
    u.m.changed();
}
