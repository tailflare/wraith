//! How the GPU has each part of one texture, as the game's barriers say.

const std = @import("std");
const gpu = @import("lib_gpu");

const States = @This();
const State = gpu.State;

/// Its levels, layers and planes.
levels: u32,

layers: u32,
planes: u32 = 1,
all: State,

/// Those in another.
others: std.ArrayList(gpu.States.Other) = .empty,

/// What some of it is in isn't known.
is_lost: bool = false,

/// Every part of it.
pub const whole = 0xFFFF_FFFF;

/// Some of its parts. `levels` of 0 is only the one at `first`, or `whole`.
pub const Range = struct {
    first: u32 = whole,
    levels: u32 = 0,
    layer: u32 = 0,
    layers: u32 = 1,
    plane: u32 = 0,
    planes: u32 = 1,

    pub const Plane = struct { at: u32 = 0, layers: u32 = 0 };

    /// Whether `level` of `layer` is one of them. `plane` is that and how many layers there are, for any but the first.
    pub fn has(r: Range, levels: u32, level: u32, layer: u32, plane: Plane) bool {
        if (r.first == whole) return true;
        if (r.levels == 0) return r.first == level + (layer + plane.at * plane.layers) * levels;
        return plane.at >= r.plane and plane.at - r.plane < r.planes and level >= r.first and level - r.first < r.levels and layer >= r.layer and layer - r.layer < r.layers;
    }
};

pub fn deinit(s: *States, a: std.mem.Allocator) void {
    s.others.deinit(a);
}

fn count(s: *const States) u32 {
    return s.levels * s.layers * s.planes;
}

pub fn set(s: *States, a: std.mem.Allocator, at: Range, to: State) void {
    if (at.levels == 0) {
        if (at.first == whole or s.count() == 1) s.setAll(to) else s.setOne(a, at.first, to);
    } else if (at.levels >= s.levels and at.layers >= s.layers and at.planes >= s.planes) {
        s.setAll(to);
    } else for (at.plane..at.plane + at.planes) |plane| {
        for (at.layer..at.layer + at.layers) |layer| {
            for (at.first..at.first + at.levels) |level| s.setOne(a, @intCast(level + (layer + plane * s.layers) * s.levels), to);
        }
    }
}

fn setAll(s: *States, to: State) void {
    s.all = to;
    s.others.clearRetainingCapacity();
    s.is_lost = false;
}

fn setOne(s: *States, a: std.mem.Allocator, index: u32, to: State) void {
    const found = for (s.others.items, 0..) |o, i| {
        if (o.index == index) break i;
    } else null;
    if (std.meta.eql(to, s.all)) {
        if (found) |i| _ = s.others.swapRemove(i);
        return;
    }
    if (found) |i| {
        s.others.items[i].state = to;
    } else s.others.append(a, .{ .index = index, .state = to }) catch {
        s.is_lost = true;
        return;
    };
    // As it is once each has been moved by itself
    if (s.others.items.len < s.count()) return;
    for (s.others.items) |o| if (!std.meta.eql(o.state, to)) return;
    s.setAll(to);
}

/// As they are now, in `a`. Null if that isn't known.
pub fn copy(s: *const States, a: std.mem.Allocator) error{OutOfMemory}!?gpu.States {
    if (s.is_lost) return null;
    return .{ .all = s.all, .others = try a.dupe(gpu.States.Other, s.others.items) };
}

const tests = struct {
    test Range {
        const has = Range.has;
        try std.testing.expect(has(.{}, 3, 2, 1, .{}) and has(.{ .first = 5 }, 3, 2, 1, .{}) and !has(.{ .first = 5 }, 3, 1, 1, .{}));
        const some: Range = .{ .first = 1, .levels = 2, .layer = 1 };
        try std.testing.expect(has(some, 3, 2, 1, .{}) and !has(some, 3, 0, 1, .{}) and !has(some, 3, 2, 0, .{}) and !has(some, 3, 2, 2, .{}));
        const second: Range.Plane = .{ .at = 1, .layers = 2 };
        try std.testing.expect(!has(some, 3, 2, 1, second) and has(.{ .levels = 3, .first = 0, .layers = 2, .planes = 2 }, 3, 2, 1, second) and has(.{ .first = 11 }, 3, 2, 1, second));
    }

    test "parts change alone, together, and are one again once they're the same" {
        const a = std.testing.allocator;
        var s: States = .{ .levels = 3, .layers = 2, .all = .{ .access = 0 } };
        defer s.deinit(a);
        s.set(a, .{ .first = 4 }, .{ .access = 4 });
        var now = (try s.copy(a)).?;
        try std.testing.expectEqual(State{ .access = 4 }, now.of(4));
        try std.testing.expectEqual(State{ .access = 0 }, now.of(3));
        a.free(now.others);

        // The last two levels of the second layer
        s.set(a, .{ .first = 1, .levels = 2, .layer = 1 }, .{ .layout = 7 });
        now = (try s.copy(a)).?;
        try std.testing.expectEqual(State{ .layout = 7 }, now.of(4));
        try std.testing.expectEqual(State{ .layout = 7 }, now.of(5));
        try std.testing.expectEqual(2, now.others.len);
        a.free(now.others);

        for (0..6) |i| s.set(a, .{ .first = @intCast(i) }, .{ .access = 0x80 });
        try std.testing.expectEqual(0, s.others.items.len);
        try std.testing.expectEqual(State{ .access = 0x80 }, s.all);
        s.set(a, .{ .first = 2 }, .{ .access = 4 });
        s.set(a, .{ .first = 0, .levels = 3, .layers = 2 }, .{ .access = 8 });
        try std.testing.expectEqual(0, s.others.items.len);
        s.set(a, .{ .first = 2 }, .{ .access = 4 });
        s.set(a, .{}, .{ .access = 8 });
        try std.testing.expectEqual(0, s.others.items.len);
    }
};

test {
    _ = tests;
}
