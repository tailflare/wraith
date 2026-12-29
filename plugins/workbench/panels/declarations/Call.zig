//! A function call to make on the chosen thread: its arguments, task and result. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Text = lib_view.Text;

const Call = @This();

a: std.mem.Allocator,
api: W.Api,

/// Its task's, so it's cancelled without any other.
group: W.TaskGroup,
source: []const u8,
name: []const u8,

args: []Arg,

/// The object filled in automatically, until it's typed over.
this: Text = .{},
job: ?*Job = null,
said: Text = .{},
failed: bool = false,

pub const Arg = struct {
    /// As typed.
    text: Text = .{},

    /// It has been given its starting value.
    begun: bool = false,
};

pub const State = enum(u8) {
    idle,

    /// For its thread, so it can be cancelled.
    waiting,
    calling,
    done,
};

/// Where it can be called.
pub const Place = enum(u32) {
    /// The game window's thread.
    window,

    /// Right before the game's update.
    game,

    /// Called each frame it's drawn.
    render,
    worker,
};

/// What its task has.
const Job = struct {
    api: W.Api,
    arena: std.heap.ArenaAllocator,
    place: Place,
    source: []const u8,
    name: []const u8,
    args: []skry.String,
    state: atomic.Value(State) = .init(.waiting),

    /// What it gave, or why it didn't.
    said: []const u8 = "",
    failed: bool = false,

    fn run(j: *Job) void {
        defer j.state.store(.done, .release);
        const tasks = j.api.tasks();
        const moved = switch (j.place) {
            .window => tasks.withinWindow(.init(j, call)),
            .game => tasks.within(W.Update, .before, .init(j, call)),
            .render => tasks.within(W.DrawUi, .before, .init(j, call)),
            .worker => j.call(),
        };
        moved catch |err| return j.fail(switch (err) {
            error.NoFrames => "The game hasn't reached that thread yet.",
            error.Cancelled => "Cancelled.",
            else => @errorName(err),
        });
    }

    /// Where it's to be called.
    fn call(j: *Job) void {
        j.state.store(.calling, .release);
        const gave = j.api.types().call(j.source, j.name, j.args) catch |err| {
            const why = rt.explanation(j.api.runtime(), err);
            return j.fail(if (why.len > 0) why else @errorName(err));
        };
        j.said = j.copy(gave);
    }

    fn fail(j: *Job, why: []const u8) void {
        j.failed = true;
        j.said = j.copy(why);
    }

    fn copy(j: *Job, text: []const u8) []const u8 {
        return j.arena.allocator().dupe(u8, text) catch "Out of memory for the result.";
    }

    fn free(j: *Job, a: std.mem.Allocator) void {
        j.arena.deinit();
        a.destroy(j);
    }
};

/// Of the function called `name` in `source`, which takes `count`.
pub fn create(a: std.mem.Allocator, api: W.Api, source: []const u8, name: []const u8, count: usize) !*Call {
    const x = try a.create(Call);
    errdefer a.destroy(x);
    const source_copy = try a.dupe(u8, source);
    errdefer a.free(source_copy);
    const name_copy = try a.dupe(u8, name);
    errdefer a.free(name_copy);
    const args = try a.alloc(Arg, count);
    errdefer a.free(args);
    @memset(args, .{});
    const group = api.tasks().group();
    if (group.table == null) return error.Closing;
    x.* = .{ .a = a, .api = api, .group = group, .source = source_copy, .name = name_copy, .args = args };
    return x;
}

/// Cancels one that's waiting, and waits for one that's running.
pub fn destroy(x: *Call) void {
    const a = x.a;
    x.group.drop();
    if (x.job) |j| j.free(a);
    for (x.args) |*arg| arg.text.deinit();
    a.free(x.args);
    a.free(x.source);
    a.free(x.name);
    x.said.deinit();
    x.this.deinit();
    a.destroy(x);
}

/// Calls it as a method of the object at `this`.
pub fn on(x: *Call, this: []const u8) !void {
    if (std.mem.eql(u8, x.this.get(), this)) return;
    const first = &x.args[0].text;
    if (std.mem.eql(u8, first.get(), x.this.get())) try first.set(x.a, this);
    try x.this.set(x.a, this);
}

/// Where it's got to, with what came of it taken.
pub fn state(x: *Call) State {
    const j = x.job orelse return .idle;
    const now = j.state.load(.acquire);
    if (now != .done) return now;
    x.failed = j.failed;
    x.said.set(x.a, if (j.failed) j.said else if (j.said.len == 0) "Called" else j.said) catch {};
    x.job = null;
    j.free(x.a);
    return .idle;
}

/// Calls it at `place`, once the game gets there. Not while it's being called.
pub fn start(x: *Call, place: Place) void {
    if (x.state() != .idle) return;
    x.said.clear();
    x.begin(place) catch {
        x.failed = true;
        x.said.set(x.a, "Couldn't start it.") catch {};
    };
}

fn begin(x: *Call, place: Place) !void {
    const j = try x.a.create(Job);
    j.* = .{ .api = x.api, .arena = .init(x.a), .place = place, .source = x.source, .name = x.name, .args = &.{} };
    errdefer j.free(x.a);
    const a = j.arena.allocator();
    j.args = try a.alloc(skry.String, x.args.len);
    for (j.args, x.args) |*to, *arg| to.* = .from(try a.dupe(u8, arg.text.get()));
    if (!x.group.start(.init(j, Job.run))) return error.Closing;
    x.job = j;
}

/// Cancels one that's waiting for its thread.
pub fn cancel(x: *Call) void {
    if (x.state() == .waiting) x.group.cancel();
}
