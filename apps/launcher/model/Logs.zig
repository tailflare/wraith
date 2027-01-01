//! The daemon's or a game's log, read while Develop is open. Model thread reads, window thread shows.

const std = @import("std");
const os = @import("lib_os");
const C = @import("shared_commands").Commands;
const W = @import("wraith").Wraith;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Logs = @This();

const Entries = Cached(W.LogEntry, "Wraith.LogEntry");

m: *Model,
asking: bool = false,

/// Where to read from next.
next: u64 = 0,

/// In nanoseconds.
asked: u64 = 0,

/// The `pick` that `next` belongs to.
reading: u32 = 0,

/// Guards the rest.
lock: os.sync.Mutex = .{},

/// Null for the daemon.
pid: ?u32 = null,

picks: u32 = 0,

/// Not shown yet. Reading pauses until taken.
read: Entries = .{},

/// When there's nothing new.
const pause = 300 * std.time.ns_per_ms;

pub fn deinit(x: *Logs) void {
    x.read.clear();
}

/// A new daemon starts a new log.
pub fn joined(x: *Logs) void {
    if (x.pid == null) x.next = 0;
}

pub fn step(x: *Logs) void {
    const d = x.m.daemon orelse return;
    if (x.asking or x.m.screen != .develop) return;
    const pid = pid: {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.read.items.len > 0) return;
        if (x.reading != x.picks) {
            x.reading = x.picks;
            x.next = 0;
            x.asked = 0;
        }
        break :pid x.pid;
    };
    const now = os.time.nanos();
    if (now -| x.asked < pause) return;
    x.asked = now;
    x.asking = true;
    x.m.calls.askQuietly(d.readLog(pid, x.next), Ask{ .x = x, .pick = x.reading }, Ask.heard);
}

const Ask = struct {
    x: *Logs,
    pick: u32,

    fn heard(ask: Ask, answer: ?Calls.Answer(@TypeOf(C.Daemon.readLog(undefined, undefined, undefined)))) void {
        const x = ask.x;
        x.asking = false;
        const page = answer orelse return;
        // Reloaded, so the log is new
        const restarted = page.next < x.next;
        x.next = if (restarted) 0 else page.next;
        const list = page.entries.slice();
        if (list.len > 0 or restarted) x.asked = 0;
        if (list.len == 0) return;
        x.lock.lock();
        defer x.lock.unlock();
        if (ask.pick == x.picks) x.read.set(x.m.a, x.m.unit, list);
    }
};

/// Null for the daemon's. From the start.
pub fn pick(x: *Logs, pid: ?u32) void {
    x.lock.lock();
    defer x.lock.unlock();
    x.pid = pid;
    x.picks +%= 1;
    x.read.clear();
    Model.bell.set();
}

/// Since the last call. The caller frees them.
pub fn take(x: *Logs) Entries {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.read.items.len == 0) return .{};
    defer x.read = .{};
    Model.bell.set();
    return x.read;
}
