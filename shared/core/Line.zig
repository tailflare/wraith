//! skry_rpc over a pipe, read on its own thread. Add services and clients, then `start`.

const std = @import("std");
const os = @import("lib_os");
const Peer = @import("skry_rpc").Peer;
const rt = @import("skry_rt_zig");
const Unit = @import("shared_units");

const Line = @This();

gpa: std.mem.Allocator,
conn: os.pipe.Connection,
peer: *Peer,
out: std.Io.Writer,
buffer: [4096]u8 = undefined,
thread: ?os.thread.Thread = null,

/// An incomplete line.
pending: std.ArrayList(u8) = .empty,

/// Set once the other end's gone or broke the protocol.
gone: os.atomic.Value(bool) = .init(false),

/// Heard, on the line's thread, once it's gone.
on_gone: ?struct { context: *anyopaque, call: *const fn (*anyopaque) void } = null,

/// Promises for its calls come from `runtime`.
pub fn create(gpa: std.mem.Allocator, io: std.Io, runtime: rt.Runtime, conn: os.pipe.Connection, unit: *const Unit) error{OutOfMemory}!*Line {
    const l = try gpa.create(Line);
    errdefer gpa.destroy(l);
    l.* = .{ .gpa = gpa, .conn = conn, .peer = undefined, .out = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    l.out.buffer = &l.buffer;
    l.peer = try Peer.create(gpa, io, runtime, &unit.unit, unit.variant, &l.out);
    return l;
}

/// Starts reading on its own thread.
pub fn start(l: *Line) error{SystemResources}!void {
    l.thread = try os.thread.spawn("Wraith link", l, run);
}

/// Closes it, fails pending calls and waits for its thread.
pub fn destroy(l: *Line) void {
    l.conn.shutdown();
    if (l.thread) |t| t.join();
    l.peer.destroy();
    l.conn.deinit();
    l.pending.deinit(l.gpa);
    l.gpa.destroy(l);
}

fn run(l: *Line) void {
    defer {
        l.peer.close();
        l.gone.store(true, .release);
        if (l.on_gone) |g| g.call(g.context);
    }
    l.peer.hello() catch return;
    while (true) l.step() catch return;
}

/// Waits for messages and handles them, if the line isn't started. Once it fails, it always will.
pub fn step(l: *Line) error{Gone}!void {
    const p = &l.pending;
    var chunk: [4096]u8 = undefined;
    const n = l.conn.read(&chunk) catch return error.Gone;
    p.appendSlice(l.gpa, chunk[0..n]) catch return error.Gone;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, p.items, from, '\n')) |end| : (from = end + 1) {
        l.peer.receive(p.items[from..end]) catch return error.Gone;
    }
    const rest = p.items.len - from;
    std.mem.copyForwards(u8, p.items[0..rest], p.items[from..]);
    p.items.len = rest;
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const l: *Line = @fieldParentPtr("out", w);
    l.conn.writeAll(w.buffered()) catch return error.WriteFailed;
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |d| {
        l.conn.writeAll(d) catch return error.WriteFailed;
        n += d.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| {
        l.conn.writeAll(last) catch return error.WriteFailed;
        n += last.len;
    }
    return n;
}
