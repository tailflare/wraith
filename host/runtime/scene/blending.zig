//! Applies a `BlendShapesOverride` to the game's weights.

const std = @import("std");
const W = @import("wraith").Wraith;

/// Sets each overridden shape's weight in `weights`, a toggle's to 0 or 1. False if nothing changed.
pub fn apply(shapes: []const W.BlendShape, edits: []const W.BlendShapeOverride, weights: []f64) bool {
    if (shapes.len != weights.len) return false;
    var any = false;
    var next: usize = 0;
    for (edits) |e| {
        // They're mostly in the shapes' order
        const i = find(shapes, e.shape, next) orelse continue;
        next = i + 1;
        if (!std.math.isFinite(e.weight)) continue;
        const to: f64 = if (shapes[i].toggle) (if (e.weight >= 0.5) 1 else 0) else e.weight;
        if (weights[i] == to) continue;
        weights[i] = to;
        any = true;
    }
    return any;
}

/// From `start` on, then round.
fn find(shapes: []const W.BlendShape, id: W.PartId, start: usize) ?usize {
    for (shapes[start..], start..) |x, i| if (x.id == id) return i;
    for (shapes[0..start], 0..) |x, i| if (x.id == id) return i;
    return null;
}

fn shape(id: u64, toggle: bool) W.BlendShape {
    return .{ .id = @fromBackingInt(id), .name = .empty, .mesh = .empty, .toggle = toggle };
}

const tests = struct {
    const testing = std.testing;

    fn edit(id: u64, weight: f64) W.BlendShapeOverride {
        return .{ .shape = @fromBackingInt(id), .weight = weight };
    }

    test "overridden weights are set, a toggle's to on or off, and the rest stay the game's" {
        const shapes = [_]W.BlendShape{ shape(1, false), shape(2, true), shape(3, false) };
        var weights = [_]f64{ 0.25, 0, 0.5 };
        try testing.expect(apply(&shapes, &.{ edit(2, 0.8), edit(1, 0.75), edit(99, 1) }, &weights));
        try testing.expectEqual([_]f64{ 0.75, 1, 0.5 }, weights);
    }

    test "nothing to change is said" {
        const shapes = [_]W.BlendShape{ shape(1, false), shape(2, true) };
        var weights = [_]f64{ 0.5, 1 };
        try testing.expect(!apply(&shapes, &.{}, &weights));
        try testing.expect(!apply(&shapes, &.{ edit(1, 0.5), edit(2, 0.9) }, &weights));
        try testing.expect(!apply(&shapes, &.{edit(1, std.math.nan(f64))}, &weights));
        try testing.expect(!apply(shapes[0..1], &.{edit(1, 1)}, &weights));
        try testing.expectEqual([_]f64{ 0.5, 1 }, weights);
    }
};

test {
    _ = tests;
}
