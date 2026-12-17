//! The process list, for attaching to one.

const std = @import("std");
const os = @import("lib_os");
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Processes = @This();

m: *Model,

/// The player's picking one.
is_open: bool = false,

/// Include Windows' own and ones without a window.
all: bool = false,
list: Cached(C.Process, "Wraith.Commands.Process") = .{},
find: std.ArrayList(u8) = .empty,

/// Its pid.
chosen: ?u32 = null,

/// When it was last clicked, as a double click attaches.
clicked: u64 = 0,

pub const Found = struct { likely: []const *const C.Process, rest: []const *const C.Process };

pub fn deinit(p: *Processes) void {
    p.list.clear();
    p.find.deinit(p.m.a);
}

pub fn show(p: *Processes) void {
    p.is_open = true;
    p.chosen = null;
    p.setFind("");
    p.load();
}

pub fn close(p: *Processes) void {
    p.is_open = false;
    p.list.clear();
}

pub fn load(p: *Processes) void {
    const d = p.m.daemon orelse return;
    _ = p.m.calls.ask(d.processes(p.all), p, heard);
}

fn heard(p: *Processes, answer: ?Calls.Answer(@TypeOf(C.Daemon.processes(undefined, false)))) void {
    if (!p.is_open) return;
    p.list.set(p.m.a, p.m.unit, if (answer) |list| list.slice() else &.{});
    p.m.changed();
}

pub fn setAll(p: *Processes, on: bool) void {
    p.all = on;
    p.load();
}

pub fn setFind(p: *Processes, text: []const u8) void {
    p.m.write(&p.find, text);
}

/// Processes whose name, title or pid matches the search.
pub fn found(p: *const Processes, a: std.mem.Allocator) !Found {
    const typed = std.mem.trim(u8, p.find.items, " ");
    const pid = std.fmt.parseInt(u32, typed, 10) catch null;
    var likely: std.ArrayList(*const C.Process) = .empty;
    var rest: std.ArrayList(*const C.Process) = .empty;
    for (p.list.items) |*one| {
        if (typed.len > 0 and one.pid != pid and std.ascii.findIgnoreCase(one.name.slice(), typed) == null and std.ascii.findIgnoreCase(one.title.slice(), typed) == null) continue;
        try (if (one.likely) &likely else &rest).append(a, one);
    }
    return .{ .likely = likely.items, .rest = rest.items };
}

/// Whether Wraith is attached to it.
pub fn isIn(p: *const Processes, pid: u32) bool {
    for (p.m.sessions.items) |s| if (s.pid == pid) return true;
    return false;
}

pub fn choose(p: *Processes, pid: u32) void {
    const now = os.time.nanos();
    const twice = p.chosen == pid and now -| p.clicked < 400 * std.time.ns_per_ms;
    p.chosen = pid;
    p.clicked = now;
    if (twice) p.go();
}

/// Into the one chosen, asking about its anti-cheat first.
pub fn go(p: *Processes) void {
    const pid = p.chosen orelse return;
    const one = for (p.list.items) |*x| {
        if (x.pid == pid) break x;
    } else return;
    defer p.close();
    const title = one.title.slice();
    if (!p.m.play.guarded(one.anticheat.slice())) return p.m.running.inject(pid);
    p.m.play.guard(if (title.len > 0) title else one.name.slice(), one.anticheat.slice(), .{ .inject = pid });
}
