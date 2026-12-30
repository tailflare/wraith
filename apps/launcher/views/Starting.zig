//! A game starting, over its picture: the ghost with the step it's on, then a glitch as Wraith attaches.

const std = @import("std");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Store = @import("shared_games").stores.Store;
const Model = @import("../model/Model.zig");
const colors = @import("colors.zig");
const Vec2f = @import("lib_math").Vec2f;

const Ui = kit.Ui;

const Starting = @This();

/// How long the ghost takes to come or go, then the glitch, in seconds.
const goes = 0.3;
const glitches = 0.4;

/// How long all of it takes once Wraith's in.
pub const ends_ms = @as(comptime_int, (goes + glitches) * 1000);

/// Of `ease`, unlike any its canvas has.
const there_id = 0x7374_6172_7401;
const in_id = 0x7374_6172_7402;

a: std.mem.Allocator,

/// The step, or empty if it's not starting.
says: []const u8 = "",

more: []const u8 = "",

/// Wraith's in it.
in: bool,

pub fn of(m: *const Model, g: *const W.Install) !Starting {
    const id = g.id.slice();
    const step = m.play.stepOf(id);
    var s: Starting = .{ .a = m.a, .in = step == .none and (m.play.enteredOf(id) != null or m.sessionOf(id) != null) };
    errdefer s.deinit();
    const store = storeOf(m, g);
    switch (step) {
        .none, .without => {},
        .waiting => s.says = try s.a.dupe(u8, "Waiting for it to start"),
        .checking => {
            s.says = try s.a.dupe(u8, "Checking its plugins");
            s.more = try s.a.dupe(u8, "Looking for updates first");
        },
        .starting => if (store) |name| {
            s.says = try std.fmt.allocPrint(s.a, "Starting it through {s}", .{name});
            s.more = try std.fmt.allocPrint(s.a, "{s} can take a moment", .{name});
        } else {
            s.says = try s.a.dupe(u8, "Starting it");
        },
        .attaching => s.says = try s.a.dupe(u8, "Attaching"),
    }
    return s;
}

pub fn deinit(s: *const Starting) void {
    s.a.free(s.says);
    s.a.free(s.more);
}

/// The store that starts it, if one does.
fn storeOf(m: *const Model, g: *const W.Install) ?[]const u8 {
    if (m.prefs.of(g.id.slice()).start != .usual) return null;
    switch (g.launch.start.get() orelse return null) {
        .store => {},
        else => return null,
    }
    const store = std.meta.stringToEnum(Store, g.store.slice()) orelse return g.store.slice();
    return store.label();
}

/// How it is this frame.
pub const Now = struct {
    /// From 0 to 1.
    there: f32,

    /// Null while the picture's still.
    jolt: ?Jolt,

    /// Draws the picture with `drawn`, cut in strips while it glitches.
    pub fn picture(n: Now, d: Ui.Draw, size: Vec2f, ctx: anytype, drawn: fn (@TypeOf(ctx), Ui.Draw) void) void {
        const j = n.jolt orelse return drawn(ctx, d);
        var from: f32 = 0;
        for ([_]f32{ j.cuts[0] * size.y, j.cuts[1] * size.y, size.y }, j.by) |to, by| {
            drawn(ctx, d.within(.{ .x = 0, .y = from }, .{ .x = size.x, .y = to - from }).within(.{ .x = by * size.x, .y = -from }, size));
            from = to;
        }
    }
};

const Jolt = struct {
    /// Where the strips meet, and how far each moves, as parts of its size.
    cuts: [2]f32,
    by: [3]f32,

    tint: enum { none, accent, second } = .none,
};

const jolts = [_]Jolt{
    .{ .cuts = .{ 0.3, 0.6 }, .by = .{ -0.02, 0.03, -0.012 }, .tint = .second },
    .{ .cuts = .{ 0.45, 0.7 }, .by = .{ 0.015, -0.02, 0.009 } },
    .{ .cuts = .{ 0.2, 0.8 }, .by = .{ -0.009, 0.012, -0.009 }, .tint = .accent },
    .{ .cuts = .{ 0.55, 0.75 }, .by = .{ 0, 0.007, 0 } },
};

pub fn now(s: *const Starting, d: Ui.Draw) Now {
    const there = d.ease(there_id, if (s.says.len > 0) 1 else 0, goes);
    const in = d.ease(in_id, if (s.in) 1 else 0, goes + glitches);
    return .{ .there = there, .jolt = if (s.in and !kit.motion.isReduced()) joltAt(in) else null };
}

/// `in` from 0 to 1, the first of it the ghost's going.
fn joltAt(in: f32) ?Jolt {
    const t = (in * (goes + glitches) - goes) / glitches;
    if (t < 0 or in >= 1) return null;
    return jolts[@min(jolts.len - 1, @as(usize, @intFromFloat(t * jolts.len)))];
}

/// Over the picture, inside `edge`, with the ghost around `middle` in `room` across.
pub fn draw(s: *const Starting, d: Ui.Draw, n: Now, edge: []const Vec2f, middle: Vec2f, room: f32, side: f32) void {
    const c = d.colors();
    if (n.jolt) |j| switch (j.tint) {
        .none => {},
        .accent => d.shape(edge, colors.fade(c.accent, 0.35)),
        .second => d.shape(edge, colors.fade(c.second, 0.35)),
    };
    if (n.there <= 0) return;
    d.shape(edge, colors.fade(c.bg, 0.55 * n.there));
    // Its size is how it comes and goes
    const grown: f32 = if (!kit.motion.isReduced()) n.there else if (s.says.len > 0) 1 else 0;
    if (grown > 0.05) d.mascot(middle, side * grown, .color, true);
    if (s.says.len == 0) return;
    const is_big = side > 120;
    const x = middle.x - room / 2;
    const y = middle.y + side / 2 + 14;
    const says: Ui.TextStyle = .{ .font = .heading, .size = if (is_big) 17 else 13, .color = colors.fade(c.text, n.there), .glow = 10, .glowColor = colors.fade(c.bg, n.there), .room = room, .@"align" = .center, .fit = .wrap };
    const tall = d.text(.{ .x = x, .y = y }, s.says, says).y;
    if (is_big and s.more.len > 0) _ = d.text(.{ .x = x, .y = y + tall + 6 }, s.more, .{ .size = 16, .color = colors.fade(c.soft, n.there), .glow = 8, .glowColor = colors.fade(c.bg, n.there), .room = room, .@"align" = .center, .fit = .wrap });
}

const tests = struct {
    test "it glitches once the ghost's gone, then it's still" {
        try std.testing.expectEqual(null, joltAt(0));
        try std.testing.expectEqual(null, joltAt(0.4));
        try std.testing.expectEqual(jolts[0], joltAt(0.45).?);
        try std.testing.expectEqual(jolts[3], joltAt(0.99).?);
        try std.testing.expectEqual(null, joltAt(1));
    }
};

test {
    _ = tests;
}
