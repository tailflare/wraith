//! Games running Wraith, and getting into others: one running now, one about to start, or an exe.

const std = @import("std");
const Calls = @import("Calls.zig");
const C = @import("shared_commands").Commands;
const Model = @import("Model.zig");
const words = @import("words.zig");

const Running = @This();

m: *Model,

/// How many games are being got into or out of.
busy: u32 = 0,

/// A game's name or path, or a folder, as typed.
watch_for: std.ArrayList(u8) = .empty,
watching: ?Watching = null,

/// An exe path and its arguments, as typed.
exe: std.ArrayList(u8) = .empty,

pub const Watching = struct { what: []const u8, call: ?*Calls.Call = null };

pub fn deinit(r: *Running) void {
    r.watch_for.deinit(r.m.a);
    r.exe.deinit(r.m.a);
    if (r.watching) |w| r.m.a.free(w.what);
}

/// Detaches and attaches the newest build.
pub fn reload(r: *Running, pid: u32) void {
    const d = r.m.daemon orelse return;
    r.busy += 1;
    _ = r.m.calls.ask(d.reload(pid), r, heardOut);
}

pub fn takeOut(r: *Running, pid: u32) void {
    const d = r.m.daemon orelse return;
    r.busy += 1;
    _ = r.m.calls.ask(d.unload(pid), r, heardOut);
}

/// Attaches, or reloads if already attached.
pub fn inject(r: *Running, pid: u32) void {
    r.enter(pid, r.m.prefs.saved.runningConsole);
}

/// As `inject`, with its console opened if it's asked for.
pub fn enter(r: *Running, pid: u32, console: bool) void {
    const d = r.m.daemon orelse return;
    var buf: [16]u8 = undefined;
    r.busy += 1;
    _ = r.m.calls.ask(d.inject(.from(std.fmt.bufPrint(&buf, "{d}", .{pid}) catch unreachable), console), r, heardIn);
}

pub fn launch(r: *Running) void {
    const d = r.m.daemon orelse return;
    const exe, const args = words.command(r.exe.items);
    if (exe.len == 0) return;
    r.busy += 1;
    _ = r.m.calls.ask(r.m.play.launch(d, exe, args, r.m.prefs.saved.runningConsole), r, heardIn);
}

fn heardIn(r: *Running, _: ?C.Injected) void {
    r.done();
}

fn heardOut(r: *Running, _: ?void) void {
    r.done();
}

fn done(r: *Running) void {
    r.busy -= 1;
    r.m.askSessions();
    r.m.changed();
}

pub fn setWatch(r: *Running, text: []const u8) void {
    r.m.write(&r.watch_for, text);
}

pub fn pickFolder(r: *Running) void {
    r.m.pick(.{ .title = "Wait for a game in this folder", .folder = true }, r, setWatch);
}

pub fn watch(r: *Running) void {
    const d = r.m.daemon orelse return;
    const what = std.mem.trim(u8, r.watch_for.items, " ");
    if (what.len == 0 or r.watching != null) return;
    r.watching = .{ .what = r.m.a.dupe(u8, what) catch return };
    const call = r.m.calls.ask(d.watch(.from(what), r.m.prefs.saved.runningConsole), r, heardWatched);
    if (r.watching) |*w| w.call = call;
}

fn heardWatched(r: *Running, _: ?C.Injected) void {
    if (r.watching) |w| r.m.a.free(w.what);
    r.watching = null;
    r.m.askSessions();
    r.m.changed();
}

pub fn stopWatching(r: *Running) void {
    if (r.watching) |w| if (w.call) |call| call.cancel();
}

pub fn setExe(r: *Running, text: []const u8) void {
    r.m.write(&r.exe, text);
}

pub fn browse(r: *Running) void {
    r.m.pick(.{ .title = "Launch an exe with Wraith attached", .filters = Model.programs }, r, pickedExe);
}

fn pickedExe(r: *Running, path: []const u8) void {
    const quoted = std.fmt.allocPrint(r.m.a, "\"{s}\"", .{path}) catch return;
    defer r.m.a.free(quoted);
    r.setExe(quoted);
}
