//! A graph of frame times, the newest at the right, with hitches marked.

const std = @import("std");
const label = @import("label.zig");
const scale = @import("scale.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

pub const Graph = struct {
    /// In milliseconds, oldest first.
    times: []const f64,

    /// Seconds from its left to its right.
    window: f64,

    /// Longer than this is a hitch.
    hitch: f64,

    /// The longest there is.
    most: f64,
};

/// For its line, used again each frame.
pub const Points = std.ArrayList(Vec2f);

/// `a` is what `points` are in.
pub fn draw(d: Ui.Draw, a: std.mem.Allocator, size: Vec2f, g: Graph, points: *Points) void {
    const plot: Vec2f = .{ .x = size.x - 48, .y = size.y - 20 };
    if (plot.x < 40 or plot.y < 30) return;
    const top = @max(g.most * 1.1, 1);
    const by = scale.step(3.5, top);
    var mark: f64 = 0;
    while (mark <= top) : (mark += by) {
        const y: f32 = @floatCast(@round(plot.y - mark / top * plot.y));
        d.rect(.{ .y = y }, .{ .x = plot.x, .y = 1 }, d.colors().line, 0, 0);
        var buf: [32]u8 = undefined;
        var number: [16]u8 = undefined;
        const said = std.fmt.bufPrint(&buf, "{s}{s}", .{ scale.say(&number, mark, by), if (mark > 0) " ms" else "" }) catch "";
        _ = label.put(d, .{ .x = plot.x + 6, .y = y - label.high / 2 }, 0, .left, d.colors().dim, said);
    }
    const at: Place = .{ .plot = plot, .top = top, .window = g.window };

    points.clearRetainingCapacity();
    points.ensureTotalCapacity(a, g.times.len) catch return;
    var ago: f64 = 0;
    var i = g.times.len;
    while (i > 0) {
        i -= 1;
        const now = at.of(ago, g.times[i]);
        if (now.x < 0) break;
        // If several share a pixel, show the longest
        const last = points.items.len;
        if (last > 0 and points.items[last - 1].x - now.x < 0.75) {
            points.items[last - 1].y = @min(points.items[last - 1].y, now.y);
        } else points.appendAssumeCapacity(now);
        ago += g.times[i] / 1000;
    }
    if (points.items.len > 1) d.path(.from(@as([]const Vec2f, points.items)), d.colors().accent, 2, false);

    var edge = std.math.inf(f32);
    ago = 0;
    i = g.times.len;
    while (i > 0) {
        i -= 1;
        defer ago += g.times[i] / 1000;
        if (g.times[i] <= g.hitch) continue;
        const p = at.of(ago, g.times[i]);
        if (p.x < 0) break;
        d.circle(p, 6, d.colors().panel, 0);
        d.circle(p, 4, d.colors().warn, 0);
        // Only if it doesn't overlap the next one
        if (edge - p.x < 44) continue;
        edge = p.x;
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:.1}", .{g.times[i]}) catch "";
        const wide = d.measure(.from(text), .{ .font = .code, .size = 11 }).x;
        _ = label.put(d, .{ .x = if (p.x + 9 + wide > plot.x) p.x - 9 - wide else p.x + 9, .y = p.y - label.high / 2 }, 0, .left, d.colors().soft, text);
    }

    var buf: [32]u8 = undefined;
    _ = label.put(d, .{ .y = plot.y + 4 }, plot.x, .left, d.colors().dim, std.fmt.bufPrint(&buf, "{d:.0} s ago", .{g.window}) catch "");
    _ = label.put(d, .{ .y = plot.y + 4 }, plot.x, .right, d.colors().dim, "now");
    hover(d, at, g);
}

const Place = struct {
    plot: Vec2f,
    top: f64,
    window: f64,

    fn of(p: Place, ago: f64, time: f64) Vec2f {
        return .{ .x = @floatCast(p.plot.x - ago / p.window * p.plot.x), .y = @floatCast(p.plot.y - @min(time / p.top, 1) * p.plot.y) };
    }
};

/// The frame under the mouse, and when it was.
fn hover(d: Ui.Draw, at: Place, g: Graph) void {
    const mouse = d.grabIn(0, .{}, at.plot);
    if (!mouse.hovered) return;
    const wanted = (at.plot.x - mouse.at.x) / at.plot.x * g.window;
    var ago: f64 = 0;
    var i = g.times.len;
    const time = while (i > 0) {
        i -= 1;
        const next = ago + g.times[i] / 1000;
        if (next >= wanted) break g.times[i];
        ago = next;
    } else return;
    const x = @round(mouse.at.x);
    d.rect(.{ .x = x }, .{ .x = 1, .y = at.plot.y }, d.colors().dim, 0, 0);
    d.circle(.{ .x = x, .y = at.of(ago, time).y }, 4, d.colors().accent, 0);
    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    label.note(d, at.plot, x, 10, std.fmt.bufPrint(&first, "{d:.2} ms", .{time}) catch "", std.fmt.bufPrint(&second, "{d:.1} s ago", .{ago}) catch "");
}
