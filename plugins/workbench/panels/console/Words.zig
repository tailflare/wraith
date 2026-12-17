//! Completions for the word at the prompt, from the script it runs in.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Words = @This();

/// The last asked for, if it hasn't come.
asked: ?struct { from: Suggested, to: rt.Resolver } = null,

const Result = skry.Result(W.ScriptError, skry.Slice(skry.String));
const Suggested = wraith.Skry.Promise(Result);
pub const Completions = wraith.Skry.Promise(skry.Slice(Ui.Completion));

pub fn deinit(x: *Words) void {
    const asked = x.asked orelse return;
    x.asked = null;
    _ = asked.from.cancel();
    asked.to.fail(.cancelled);
}

/// Replaces the old completions, or clears them if there are none.
pub fn ask(x: *Words, runtime: rt.Runtime, session: W.ScriptSession, word: []const u8) Completions {
    x.deinit();
    const from = session.suggest(.from(word));
    if (from.table == null) return .none;
    const pair = rt.make(runtime, Completions) catch {
        _ = from.cancel();
        return .none;
    };
    x.asked = .{ .from = from, .to = pair.resolver };
    return pair.promise;
}

/// Each frame, as the script answers.
pub fn follow(x: *Words) void {
    const asked = x.asked orelse return;
    if (!asked.from.settled()) return;
    x.asked = null;
    defer asked.from.drop();
    const all: []Ui.Completion = taken(asked.from, rt.holding(&asked.to)) catch &.{};
    rt.resolve(asked.to, skry.Slice(Ui.Completion).from(all));
}

fn taken(from: Suggested, a: std.mem.Allocator) ![]Ui.Completion {
    var out: Result = undefined;
    try from.take(&out).check();
    const got = (try out.get()).slice();
    const all = try a.alloc(Ui.Completion, got.len);
    for (all, got) |*to, name| to.* = .{ .text = .from(try a.dupe(u8, name.slice())) };
    return all;
}
