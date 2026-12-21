//! Runs a model on its own thread, connected to the daemon. Reconnects if that's lost.

const std = @import("std");
const os = @import("lib_os");
const core = @import("shared_core");
const shared_commands = @import("shared_commands");
const Unit = @import("shared_units");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Model = @import("Model.zig");

const log = std.log.scoped(.launcher);

const Client = @This();

/// Any thread's.
a: std.mem.Allocator,
io: std.Io,
runtime: rt.Runtime,
unit: Unit,
thread: ?os.thread.Thread = null,
ending: os.atomic.Value(bool) = .init(false),

// Its thread's
m: *Model = undefined,
after: After = undefined,
line: ?*core.Line = null,
reaching: ?*Reaching = null,

/// When to try to reach the daemon again, in nanoseconds.
again: u64 = 0,

/// Run after each of the model's steps.
pub const After = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void };

pub fn init(a: std.mem.Allocator, io: std.Io) !Client {
    var unit = try shared_commands.unit(a);
    errdefer unit.deinit();
    return .{ .a = a, .io = io, .runtime = .from(try skry_rt.Runtime.create(a)), .unit = unit };
}

/// `m` belongs to the thread until `stop`.
pub fn start(c: *Client, m: *Model, after: After) !void {
    c.m = m;
    c.after = after;
    c.thread = try os.thread.spawn("Wraith client", c, run);
}

/// Waits for its thread.
pub fn stop(c: *Client) void {
    c.ending.store(true, .release);
    Model.bell.set();
    if (c.thread) |t| t.join();
    c.thread = null;
}

/// Once the model's gone.
pub fn deinit(c: *Client) void {
    c.runtime.drop();
    c.unit.deinit();
}

fn run(c: *Client) void {
    while (!c.ending.load(.acquire)) {
        c.connect();
        const more = c.m.step();
        c.after.func(c.after.ctx);
        if (!more) _ = Model.bell.wait(500);
    }
    c.leave();
    if (c.reaching) |r| r.letGo();
    skry_rt.letGo();
}

/// On another thread, as the daemon may have to start first.
fn connect(c: *Client) void {
    if (c.line) |l| if (l.gone.load(.acquire)) c.leave();
    const r = c.reaching orelse {
        if (c.line == null and os.time.nanos() >= c.again) c.reaching = Reaching.start() catch null;
        return;
    };
    if (!r.done.load(.acquire)) return;
    c.reaching = null;
    defer r.letGo();
    c.again = os.time.nanos() + std.time.ns_per_s;
    const conn = r.conn orelse return;
    r.conn = null;
    c.join(conn) catch |err| log.warn("lost the daemon: {t}", .{err});
}

fn join(c: *Client, conn: os.pipe.Connection) !void {
    const l = core.Line.create(c.a, c.io, c.runtime, conn, &c.unit) catch |err| {
        var dead = conn;
        dead.deinit();
        return err;
    };
    errdefer l.destroy();
    const pair = try l.peer.client(c.unit.decl("Wraith.Commands.Daemon"));
    l.on_gone = .{ .context = &Model.bell, .call = ring };
    try l.start();
    c.line = l;
    var copy = conn;
    c.m.daemon_pid = copy.serverPid();
    c.m.joined(.{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) });
}

/// Closes it, along with its calls.
fn leave(c: *Client) void {
    const l = c.line orelse return;
    c.line = null;
    c.again = os.time.nanos() + std.time.ns_per_s;
    c.m.left();
    l.destroy();
}

fn ring(_: *anyopaque) void {
    Model.bell.set();
}

/// For work that may finish after everything else is freed.
const alone = std.heap.page_allocator;

const Reaching = struct {
    refs: os.atomic.RefCount(u32) = .init(2),
    done: os.atomic.Value(bool) = .init(false),
    conn: ?os.pipe.Connection = null,

    fn start() !*Reaching {
        const r = try alone.create(Reaching);
        errdefer alone.destroy(r);
        r.* = .{};
        (try os.thread.spawn("Wraith client", r, go)).detach();
        return r;
    }

    fn go(r: *Reaching) void {
        r.conn = core.daemon.connect(alone) catch |err| none: {
            log.warn("can't reach the daemon: {t}", .{err});
            break :none null;
        };
        r.done.store(true, .release);
        Model.bell.set();
        r.letGo();
    }

    fn letGo(r: *Reaching) void {
        if (!r.refs.release()) return;
        if (r.conn) |*conn| conn.deinit();
        alone.destroy(r);
    }
};
