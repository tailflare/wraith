//! A search over its passes. Tool thread only.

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

/// For the next new search. The current one doesn't change.
options: W.SearchOptions = .{ .kind = .i32, .ignoreCase = true },

/// Set from the first pass.
search: W.Search = .none,
compare: W.SearchCompare = .equal,
value: Text = .{},
to: Text = .{},

state: W.SearchState = .{},
pass: Promise = .none,

problem: Text = .{},

const Promise = Skry.Promise(skry.Result(W.SearchError, u64));

pub fn deinit(f: *Finding) void {
    f.leave();
    f.value.deinit();
    f.to.deinit();
    f.problem.deinit();
}

fn leave(f: *Finding) void {
    f.pass.drop();
    f.search.drop();
    f.pass = .none;
    f.search = .none;
    f.state = .{};
    f.problem.clear();
}

/// The first pass is done, so the type can't change.
pub fn begun(f: *const Finding) bool {
    return f.state.passes > 0;
}

pub fn running(f: *const Finding) bool {
    return f.pass.table != null or f.state.running;
}

/// Clears the results, but not the options.
pub fn restart(f: *Finding) void {
    f.leave();
    f.settle();
}

/// Makes sure the chosen comparison is available.
pub fn settle(f: *Finding) void {
    if (!ways.fits(f.compare, f.options.kind, f.begun())) f.compare = .equal;
}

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

/// Call each frame. True if the results changed.
pub fn follow(f: *Finding) bool {
    if (f.search.table == null) return false;
    f.state = f.search.state();
    if (f.pass.table == null) {
        if (!f.state.running) f.unbegin();
        return false;
    }
    const got = lib_view.answered(&f.pass) orelse return false;
    const first = f.state.passes == 1;
    _ = got catch |err| {
        f.problem.set(f.shared.a, f.shared.why(err)) catch {};
        f.unbegin();
        return false;
    };
    // The first pass had no value, so next look for what changed
    if (first and f.compare == .unknown) f.compare = .changed;
    return true;
}

/// Lets the type change again, without a finished first pass.
fn unbegin(f: *Finding) void {
    if (f.begun()) return;
    f.search.drop();
    f.search = .none;
    f.state = .{};
}

/// Leaves the previous results.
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
