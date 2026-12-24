//! Completions for the word at the prompt, from the script it runs in.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Words = @This();

/// The last asked for, if it hasn't come.
asked: ?struct { from: Suggested, to: rt.Resolver } = null,

const Suggested = wraith.Skry.Promise(skry.Result(W.ScriptError, skry.Slice(skry.String)));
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
    const from = session.suggest(word);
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
    const asked = if (x.asked) |*one| one else return;
    const got = lib_view.answered(&asked.from) orelse return;
    const to = asked.to;
    x.asked = null;
    const all: []Ui.Completion = completions(rt.holding(&to), got) catch &.{};
    rt.resolve(to, skry.Slice(Ui.Completion).from(all));
}

fn completions(a: std.mem.Allocator, words: anyerror![]skry.String) ![]Ui.Completion {
    const got = try words;
    const all = try a.alloc(Ui.Completion, got.len);
    for (all, got) |*to, name| to.* = .{ .text = .from(try a.dupe(u8, name.slice())) };
    return all;
}
