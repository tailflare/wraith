//! A frame's passes as steps, how they lie along a slider, and which of its draws made a spot.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Size = @FieldType(W.DrawnTarget, "size");

pub const Step = struct {
    /// The game's, or what it draws into.
    name: []const u8,

    /// Of what it draws into, or 0.
    size: Size = .{ .width = 0, .height = 0 },

    draws: u32 = 0,
    nanos: ?u64 = null,

    /// What its picture is of: its first color, or its depth.
    target: ?*const W.DrawnTarget = null,
};

/// Steps in a row with one name and size.
pub const Run = struct { first: u32, count: u32 };

pub fn all(a: std.mem.Allocator, passes: []const W.DrawnPass, commands: []const W.DrawnCommand) ![]const Step {
    const out = try a.alloc(Step, passes.len);
    for (passes, out) |*pass, *s| {
        const its = commands[pass.first..][0..pass.count];
        s.* = .{ .name = try nameOf(a, pass, its), .nanos = pass.nanos.get() };
        for (its) |*c| s.draws += @intFromBool(c.kind == .draw);
        const targets = pass.targets.slice();
        if (targets.len == 0) continue;
        s.target = for (targets) |*t| {
            if (!t.depth) break t;
        } else &targets[0];
        s.size = s.target.?.size;
    }
    return out;
}

/// The game's name for it, or what it draws into.
fn nameOf(a: std.mem.Allocator, pass: *const W.DrawnPass, commands: []const W.DrawnCommand) ![]const u8 {
    if (pass.name.slice().len > 0) return pass.name.slice();
    const targets = pass.targets.slice();
    if (targets.len > 0) {
        var colors: usize = 0;
        for (targets) |t| colors += @intFromBool(!t.depth);
        const depth = colors < targets.len;
        if (colors == 0) return "Depth";
        if (colors == 1) return if (depth) "Color and depth" else "Color";
        return std.fmt.allocPrint(a, "{d} colors{s}", .{ colors, if (depth) " and depth" else "" });
    }
    for (commands) |*c| switch (c.kind) {
        .dispatch => return "Compute",
        .rays => return "Ray tracing",
        else => {},
    };
    for (commands) |*c| switch (c.kind) {
        .copy, .resolve => return "Copies",
        .draw => return "Draws",
        .clear => return "Clears",
        else => {},
    };
    return "Unknown";
}

/// In order, with every step in one.
pub fn runs(a: std.mem.Allocator, steps: []const Step) ![]const Run {
    var out: std.ArrayList(Run) = .empty;
    for (steps, 0..) |*s, i| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            const one = &steps[last.first];
            if (std.mem.eql(u8, one.name, s.name) and std.meta.eql(one.size, s.size)) {
                last.count += 1;
                continue;
            }
        }
        try out.append(a, .{ .first = @intCast(i), .count = 1 });
    }
    return out.items;
}

/// The nearest of `count` places as wide as `each`, `x` along them.
pub fn placeAt(x: f32, each: f32, count: usize) usize {
    if (count == 0 or !(x > 0) or each <= 0) return 0;
    return @intFromFloat(@min(@floor(x / each), @as(f32, @floatFromInt(count - 1))));
}

/// Those of `all` that `pass` drew.
pub fn hitsIn(all_: []const Hit, pass: u32) []const Hit {
    const first = for (all_, 0..) |*h, i| {
        if (h.pass == pass) break i;
    } else return &.{};
    var end = first;
    while (end < all_.len and all_[end].pass == pass) end += 1;
    return all_[first..end];
}

/// The pass of the nearest one before `place`, or after it.
pub fn nextHit(all_: []const Hit, place: usize, forward: bool) ?u32 {
    var found: ?u32 = null;
    for (all_) |*h| {
        if (if (forward) h.pass <= place else h.pass >= place) continue;
        // The last are first
        if (!forward) return h.pass;
        found = h.pass;
    }
    return found;
}

/// A draw that made the spot.
pub const Hit = struct {
    command: u32,
    pass: u32,

    /// A later one of the same target's fully covers it there.
    is_over: bool,

    /// It drew all of its target, or more.
    is_whole: bool,
};

/// The last first, of `drew`'s for each command.
pub fn hits(a: std.mem.Allocator, frame: anytype, drew: []const W.Drew) ![]const Hit {
    const passes = frame.passes();
    const commands = frame.commands();
    var out: std.ArrayList(Hit) = .empty;
    const Into = struct { handle: u64, level: u32, layer: u32 };
    var covered: std.hash_map.Auto(Into, void) = .empty;
    var i = passes.len;
    while (i > 0) {
        i -= 1;
        const pass = &passes[i];
        const targets = pass.targets.slice();
        const into = for (targets) |*t| {
            if (!t.depth) break t;
        } else if (targets.len > 0) &targets[0] else continue;
        const key: Into = .{ .handle = into.handle, .level = into.level, .layer = into.layer };
        var n = pass.first + pass.count;
        while (n > pass.first) {
            n -= 1;
            const c = &commands[n];
            if (drew[n] != .yes) continue;
            const pixels = @as(u64, into.size.width) * into.size.height;
            try out.append(a, .{ .command = n, .pass = @intCast(i), .is_over = covered.contains(key), .is_whole = if (c.pixels.get()) |n_pixels| n_pixels >= pixels else false });
            const state = frame.state(n) orelse continue;
            if (if (into.depth) state.writesDepth else !state.blends) try covered.put(a, key, {});
        }
    }
    return out.items;
}

/// How many draws into pictures of the shape of any of `sizes` it's not known of.
pub fn unknown(passes: []const W.DrawnPass, commands: []const W.DrawnCommand, drew: []const W.Drew, sizes: []const Size) usize {
    var n: usize = 0;
    for (passes) |*pass| {
        const targets = pass.targets.slice();
        if (targets.len == 0 or !isShaped(targets[0].size, sizes)) continue;
        for (commands[pass.first..][0..pass.count], drew[pass.first..][0..pass.count]) |*c, is| n += @intFromBool(c.kind == .draw and is == .unknown);
    }
    return n;
}

/// Whether it's the shape of any of `sizes`.
pub fn isShaped(x: Size, sizes: []const Size) bool {
    for (sizes) |y| if (isLike(x, y)) return true;
    return false;
}

/// Within 2%, as smaller ones are rounded.
fn isLike(x: Size, y: Size) bool {
    if (x.height == 0 or y.height == 0 or y.width == 0) return false;
    const by = @as(f64, @floatFromInt(x.width)) * @as(f64, @floatFromInt(y.height)) / (@as(f64, @floatFromInt(x.height)) * @as(f64, @floatFromInt(y.width)));
    return @abs(by - 1) < 0.02;
}

fn target(handle: u64, wide: u32, depth: bool) W.DrawnTarget {
    return .{ .handle = handle, .size = .{ .width = wide, .height = wide }, .format = .from("R8_UNORM"), .depth = depth };
}

fn command(kind: W.DrawnKind) W.DrawnCommand {
    return .{ .kind = kind, .name = .from("") };
}

const tests = struct {
    const testing = std.testing;

    test all {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const depth = [_]W.DrawnTarget{target(1, 4, true)};
        const both = [_]W.DrawnTarget{ target(1, 4, true), target(2, 4, false) };
        const many = [_]W.DrawnTarget{ target(2, 4, false), target(3, 4, false), target(1, 4, true) };
        const draw = [_]W.DrawnCommand{command(.draw)};
        const copy = [_]W.DrawnCommand{command(.copy)};
        const mixed = [_]W.DrawnCommand{ command(.clear), command(.dispatch) };
        const cases = [_]struct { []const W.DrawnTarget, []const W.DrawnCommand, []const u8, ?u64 }{
            .{ &depth, &draw, "Depth", 1 },
            .{ &both, &draw, "Color and depth", 2 },
            .{ &many, &draw, "2 colors and depth", 2 },
            .{ &.{}, &copy, "Copies", null },
            .{ &.{}, &mixed, "Compute", null },
        };
        for (cases) |case| {
            const into, const its, const name, const handle = case;
            const got = try all(a, &.{.{ .first = 0, .count = @intCast(its.len), .targets = .from(into) }}, its);
            try testing.expectEqualStrings(name, got[0].name);
            try testing.expectEqual(handle, if (got[0].target) |t| t.handle else null);
        }
        const named = try all(a, &.{.{ .name = .from("Shadows"), .first = 0, .count = 1, .targets = .from(&depth) }}, &draw);
        try testing.expectEqualStrings("Shadows", named[0].name);
        try testing.expectEqual(1, named[0].draws);
    }

    test runs {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const big: Size = .{ .width = 8, .height = 8 };
        const small: Size = .{ .width = 4, .height = 4 };
        const steps = [_]Step{ .{ .name = "Depth", .size = big }, .{ .name = "Depth", .size = big }, .{ .name = "Depth", .size = small }, .{ .name = "Compute" }, .{ .name = "Compute" } };
        try testing.expectEqualSlices(Run, &.{ .{ .first = 0, .count = 2 }, .{ .first = 2, .count = 1 }, .{ .first = 3, .count = 2 } }, try runs(arena.allocator(), &steps));
    }

    test placeAt {
        for ([_]struct { f32, usize }{ .{ -4, 0 }, .{ 0, 0 }, .{ 9, 0 }, .{ 10, 1 }, .{ 29, 2 }, .{ 500, 2 } }) |case| try testing.expectEqual(case[1], placeAt(case[0], 10, 3));
    }

    test "the steps that drew the spot" {
        const one: Hit = .{ .command = 0, .pass = 0, .is_over = false, .is_whole = false };
        var its: [4]Hit = @splat(one);
        for (&its, [_]u32{ 9, 5, 5, 2 }) |*h, pass| h.pass = pass;
        try testing.expectEqual(2, hitsIn(&its, 5).len);
        try testing.expectEqual(0, hitsIn(&its, 4).len);
        try testing.expectEqual(9, nextHit(&its, 12, false));
        try testing.expectEqual(2, nextHit(&its, 5, false));
        try testing.expectEqual(null, nextHit(&its, 2, false));
        try testing.expectEqual(5, nextHit(&its, 2, true));
        try testing.expectEqual(9, nextHit(&its, 5, true));
        try testing.expectEqual(null, nextHit(&its, 9, true));
    }

    test hits {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const Made = struct {
            its: [2]W.DrawnPass,
            all: [5]W.DrawnCommand,

            fn passes(f: *const @This()) []const W.DrawnPass {
                return &f.its;
            }

            fn commands(f: *const @This()) []const W.DrawnCommand {
                return &f.all;
            }

            /// The fourth blends.
            fn state(_: *const @This(), i: u32) ?W.DrawState {
                return .{ .writesDepth = true, .blends = i == 3 };
            }
        };
        const depth = [_]W.DrawnTarget{target(1, 4, true)};
        const both = [_]W.DrawnTarget{ target(1, 4, true), target(2, 4, false) };
        var f: Made = .{ .its = .{ .{ .first = 0, .count = 1, .targets = .from(&depth) }, .{ .first = 1, .count = 4, .targets = .from(&both) } }, .all = @splat(command(.draw)) };
        f.all[2].pixels = .from(16);
        const got = try hits(arena.allocator(), &f, &.{ .yes, .yes, .yes, .yes, .no });
        try testing.expectEqualSlices(Hit, &.{
            .{ .command = 3, .pass = 1, .is_over = false, .is_whole = false },
            .{ .command = 2, .pass = 1, .is_over = false, .is_whole = true },
            .{ .command = 1, .pass = 1, .is_over = true, .is_whole = false },
            .{ .command = 0, .pass = 0, .is_over = false, .is_whole = false },
        }, got);
    }

    test unknown {
        const wide = [_]W.DrawnTarget{.{ .handle = 1, .size = .{ .width = 1920, .height = 1080 }, .format = .from("") }};
        const square = [_]W.DrawnTarget{target(2, 512, true)};
        const commands: [3]W.DrawnCommand = @splat(command(.draw));
        const passes = [_]W.DrawnPass{ .{ .first = 0, .count = 2, .targets = .from(&wide) }, .{ .first = 2, .count = 1, .targets = .from(&square) } };
        try testing.expectEqual(1, unknown(&passes, &commands, &.{ .no, .unknown, .unknown }, &.{.{ .width = 1280, .height = 720 }}));
        try testing.expectEqual(2, unknown(&passes, &commands, &.{ .no, .unknown, .unknown }, &.{ .{ .width = 1280, .height = 720 }, .{ .width = 64, .height = 64 } }));
    }
};

test {
    _ = tests;
}
