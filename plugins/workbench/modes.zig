//! The workbench's modes, and where their panels are until the player moves them.

const std = @import("std");
const wraith = @import("wraith");
const W = wraith.Wraith;
const String = wraith.skry.String;

/// Builds what's shown where documents go while there are none.
pub const Empty = @typeInfo(@TypeOf(W.Layout.documents)).@"fn".param_types[2].?;

/// Where panels are, by their keys.
const Plan = union(enum) {
    tabs: []const []const u8,

    /// Where documents go, after these.
    documents: []const []const u8,

    across: Pair,
    down: Pair,

    /// The first has `part` of it.
    const Pair = struct { part: f32, first: *const Plan, second: *const Plan };

    fn has(plan: *const Plan, key: []const u8) bool {
        return switch (plan.*) {
            .documents, .tabs => |keys| for (keys) |one| {
                if (std.mem.eql(u8, one, key)) break true;
            } else false,
            .across, .down => |pair| pair.first.has(key) or pair.second.has(key),
        };
    }
};

pub const Mode = struct {
    label: [:0]const u8,
    plan: Plan,

    /// It's where the panel called `key` is.
    pub fn has(m: *const Mode, key: []const u8) bool {
        return m.plan.has(key);
    }

    /// With `empty` where documents go while there are none.
    pub fn arrange(m: *const Mode, at: W.Layout, empty: Empty) void {
        put(&m.plan, at, empty);
    }
};

fn put(plan: *const Plan, at: W.Layout, empty: Empty) void {
    switch (plan.*) {
        .documents, .tabs => |keys, kind| {
            var copy: [most]String = undefined;
            for (keys, copy[0..keys.len]) |key, *to| to.* = .from(key);
            const these: []const String = copy[0..keys.len];
            if (kind == .documents) at.documents(these, empty) else at.tabs(these);
        },
        .across, .down => |pair, axis| {
            const in = if (axis == .across) at.across(pair.part) else at.down(pair.part);
            put(pair.first, in, empty);
            put(pair.second, in, empty);
        },
    }
}

/// How many are together at most.
const most = most: {
    var n: usize = 0;
    for (all) |m| n = @max(n, mostIn(&m.plan));
    break :most n;
};

fn mostIn(plan: *const Plan) usize {
    return switch (plan.*) {
        .documents, .tabs => |keys| keys.len,
        .across, .down => |pair| @max(mostIn(pair.first), mostIn(pair.second)),
    };
}

/// For things that are written and saved.
pub const workspace = 0;

/// What the game has, which nothing saves.
pub const explore = 1;

/// The game's drawing.
pub const rendering = 2;

pub const all = [_]Mode{
    .{ .label = "WORKSPACE", .plan = work },
    .{ .label = "EXPLORE", .plan = looking },
    .{ .label = "RENDERING", .plan = drawing },
    .{ .label = "DIAGNOSTICS", .plan = diagnostics },
};

/// Documents in the middle, lists on the left, details on the right and output below.
const work: Plan = .{ .across = .{
    .part = 0.22,
    .first = &.{ .tabs = &.{ "project", "search", "declarations" } },
    .second = &.{ .across = .{
        .part = 0.7,
        .first = &.{ .down = .{ .part = 0.68, .first = &.{ .documents = &.{} }, .second = &.{ .tabs = &.{ "addresses", "console", "history", "sessions", "log", "breakpoints", "watches", "stopped" } } } },
        .second = &.{ .tabs = &.{ "inspector", "registers" } },
    } },
} };

/// The scene and files on the left, documents in the middle, and a wider Inspector on the right for values.
const looking: Plan = .{ .across = .{
    .part = 0.22,
    .first = &.{ .tabs = &.{ "scene", "assets" } },
    .second = &.{ .across = .{ .part = 0.6, .first = &.{ .documents = &.{} }, .second = &.{ .tabs = &.{ "inspector", "history" } } } },
} };

/// The frame, textures and shaders are tabs, with the Inspector and the live game at their right and the steps along the bottom.
const drawing: Plan = .{ .down = .{
    .part = 0.64,
    .first = &.{ .across = .{ .part = 0.75, .first = &.{ .documents = &.{ "frame", "textures", "shaders" } }, .second = &.{ .down = .{ .part = 0.66, .first = &.{ .tabs = &.{"inspector"} }, .second = &.{ .tabs = &.{"game"} } } } } },
    .second = &.{ .tabs = &.{"steps"} },
} };

/// Frames on the left with timings, memory, threads and the log below. Activity on the right at full height, as its lists are long.
const diagnostics: Plan = .{ .across = .{
    .part = 0.5,
    .first = &.{ .down = .{ .part = 0.46, .first = &.{ .tabs = &.{"frames"} }, .second = &.{ .tabs = &.{ "timings", "memory", "threads", "log" } } } },
    .second = &.{ .tabs = &.{ "game_files", "asset_use", "input", "modules", "claims", "phases", "scene_debug", "environment", "game" } },
} };

const tests = struct {
    test "each panel's in the modes it's for" {
        try std.testing.expect(all[0].has("addresses") and !all[3].has("addresses"));
        try std.testing.expect(all[3].has("claims") and !all[0].has("claims"));
        try std.testing.expect(all[explore].has("scene") and !all[workspace].has("scene"));
        try std.testing.expect(all[0].has("log") and all[3].has("log"));
        try std.testing.expect(all[explore].has("history") and all[workspace].has("history"));
        try std.testing.expect(all[rendering].has("steps") and all[rendering].has("frame") and all[rendering].has("game"));
        try std.testing.expect(all[explore].has("inspector") and all[workspace].has("inspector"));
    }
};

test {
    _ = tests;
}
