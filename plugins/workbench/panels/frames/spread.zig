//! How many frames took about as long as each other.

const std = @import("std");
const label = @import("label.zig");
const scale = @import("scale.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

/// The first also counts everything shorter, and the last everything longer.
const bars = 16;

const Bins = struct {
    counts: [bars]u32 = @splat(0),
    from: f64,
    by: f64,

    /// `least` to `most` has nearly all of them.
    fn of(times: []const f64, least: f64, most: f64) Bins {
        const by = scale.step(bars - 2, @max(most - least, 0.1));
        var b: Bins = .{ .from = @floor(least / by) * by, .by = by };
        for (times) |time| b.counts[@min(@as(usize, @floor(@max((time - b.from) / by, 0))), bars - 1)] += 1;
        return b;
    }

    /// The shortest in the `i`th.
    fn start(b: Bins, i: usize) f64 {
        return b.from + b.by * @as(f64, @floatFromInt(i));
    }
};

pub fn draw(d: Ui.Draw, size: Vec2f, times: []const f64, stats: W.FrameStats) void {
    const plot: Vec2f = .{ .x = size.x, .y = size.y - 20 };
    if (stats.frames == 0 or plot.y < 20) return;
    const b: Bins = .of(times, @max(stats.shortest, stats.p50 - 1.5 * (stats.p99 - stats.p50)), stats.p99);
    const most: f32 = @floatFromInt(@max(std.mem.max(u32, &b.counts), 1));
    const each = plot.x / bars;
    var buf: [48]u8 = undefined;
    var number: [16]u8 = undefined;
    const mouse = d.grabIn(0, .{}, plot);
    const under: ?usize = if (mouse.hovered) @min(@as(usize, @floor(@max(mouse.at.x / each, 0))), bars - 1) else null;
    for (b.counts, 0..) |n, i| {
        const x = @round(each * @as(f32, @floatFromInt(i)));
        const wide = @max(@round(each * @as(f32, @floatFromInt(i + 1))) - x - 2, 1);
        // One is still seen
        const high = if (n == 0) 0 else @max(@round(@as(f32, @floatFromInt(n)) / most * plot.y), 2);
        d.rect(.{ .x = x, .y = plot.y - high }, .{ .x = wide, .y = high }, if (under == i) d.colors().text else d.colors().accent, 0, 0);
        const at: Vec2f = .{ .x = x, .y = plot.y + 4 };
        if (i + 1 == bars) {
            _ = label.put(d, .{ .y = at.y }, plot.x, .right, d.colors().dim, std.fmt.bufPrint(&buf, "over {s}", .{scale.say(&number, b.start(i), b.by)}) catch "");
        } else if (i % 5 == 0 and i < 10) {
            _ = label.put(d, at, 0, .left, d.colors().dim, std.fmt.bufPrint(&buf, "{s}{s}", .{ scale.say(&number, b.start(i), b.by), if (i == 0) " ms" else "" }) catch "");
        }
    }
    d.rect(.{ .y = plot.y }, .{ .x = plot.x, .y = 1 }, d.colors().line, 0, 0);

    const i = under orelse return;
    const n = b.counts[i];
    var number_2: [16]u8 = undefined;
    const start = scale.say(&number, b.start(i), b.by);
    const end = scale.say(&number_2, b.start(i + 1), b.by);
    label.note(d, plot, @round(mouse.at.x), 0, (if (i == 0) std.fmt.bufPrint(&buf, "{d} under {s} ms", .{ n, end }) else if (i + 1 == bars) std.fmt.bufPrint(&buf, "{d} over {s} ms", .{ n, start }) else std.fmt.bufPrint(&buf, "{d} from {s} to {s} ms", .{ n, start, end })) catch "", "");
}

const tests = struct {
    test "every time's in a bar" {
        const b: Bins = .of(&.{ 6.9, 7, 7.1, 8, 21.7 }, 6.9, 8);
        var sum: u32 = 0;
        for (b.counts) |n| sum += n;
        try std.testing.expectEqual(5, sum);
        try std.testing.expectEqual(1, b.counts[bars - 1]);
        try std.testing.expect(b.from <= 6.9 and b.from + b.by * (bars - 1) >= 8);
    }
};

test {
    _ = tests;
}
