//! A search across its passes: what it's for, the running pass, and any error. Tool thread only.

const std = @import("std");
const wraith = @import("wraith");
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const ways = @import("ways.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Text = lib_view.Text;

const Finding = @This();

shared: *Shared,

/// The options for the next search. They don't change until there's a new one.
options: W.SearchOptions = .{ .kind = .i32, .ignoreCase = true },

/// From its first pass.
search: W.Search = .none,
compare: W.SearchCompare = .equal,
value: Text = .{},
to: Text = .{},

/// As of the last frame.
state: W.SearchState = .{},
pass: Promise = .none,

/// Why the last pass couldn't be.
problem: Text = .{},

const Result = skry.Result(W.SearchError, u64);
const Promise = Skry.Promise(Result);

pub fn deinit(f: *Finding) void {
    f.leave();
    f.value.deinit();
    f.to.deinit();
    f.problem.deinit();
}

fn leave(f: *Finding) void {
    if (f.pass.table != null) f.pass.drop();
    if (f.search.table != null) f.search.drop();
    f.pass = .none;
    f.search = .none;
    f.state = .{};
    f.problem.clear();
}

/// It's had its first pass, so its type can't change.
pub fn begun(f: *const Finding) bool {
    return f.state.passes > 0;
}

pub fn running(f: *const Finding) bool {
    return f.pass.table != null or f.state.running;
}

/// Goes back to nothing found, keeping the options.
pub fn restart(f: *Finding) void {
    f.leave();
    f.settle();
}

/// Makes sure the chosen comparison is available.
pub fn settle(f: *Finding) void {
    if (!ways.fits(f.compare, f.options.kind, f.begun())) f.compare = .equal;
}

/// Its first pass, or the next.
pub fn look(f: *Finding) void {
    if (f.running()) return;
    f.problem.clear();
    f.start() catch |err| f.problem.set(f.shared.a, f.shared.why(err)) catch {};
}

fn start(f: *Finding) !void {
    const first = !f.begun();
    if (f.search.table == null) f.search = try f.shared.api.searches().open(f.options);
    const value: skry.String = .from(f.value.get());
    const to: skry.String = .from(f.to.get());
    f.pass = if (first) f.search.first(f.compare, value.slice(), to.slice()) else f.search.next(f.compare, value.slice(), to.slice());
    if (f.pass.table == null) return error.OutOfMemory;
}

/// Each frame. True if it's found others than it had.
pub fn follow(f: *Finding) bool {
    if (f.search.table == null) return false;
    f.state = f.search.state();
    if (f.pass.table == null) {
        if (!f.state.running) f.unbegin();
        return false;
    }
    if (!f.pass.settled()) return false;
    const first = f.state.passes == 1;
    f.took() catch |err| {
        f.problem.set(f.shared.a, f.shared.why(err)) catch {};
        f.unbegin();
        return false;
    };
    // The old value wasn't known, so start from how it changes now
    if (first and f.compare == .unknown) f.compare = .changed;
    return true;
}

/// If the first pass didn't finish, the type can be changed again.
fn unbegin(f: *Finding) void {
    if (f.begun()) return;
    f.search.drop();
    f.search = .none;
    f.state = .{};
}

fn took(f: *Finding) !void {
    const p = f.pass;
    defer p.drop();
    f.pass = .none;
    var out: Result = undefined;
    try p.take(&out);
    _ = try out.get();
}

/// The pass under way, which leaves what there was.
pub fn cancel(f: *Finding) void {
    if (f.pass.table != null) _ = f.pass.cancel();
    f.pass = .none;
}

/// True if it went back to the previous results.
pub fn undo(f: *Finding) bool {
    if (f.running() or f.search.table == null or !f.search.undo()) return false;
    f.state = f.search.state();
    f.settle();
    f.problem.clear();
    return true;
}
