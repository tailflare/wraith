//! What a draw or a step is, in words.

const std = @import("std");
const stepping = @import("stepping.zig");
const units = @import("plugins_shared").units;
const Taken = @import("Taken.zig");
const W = @import("wraith").Wraith;

const Line = std.ArrayList([]const u8);

/// What a step is and costs, like `Color, 2560 x 1440, 43 draws`.
pub fn ofStep(a: std.mem.Allocator, t: *const Taken, i: u32) ![]const u8 {
    const s = &t.steps[i];
    var out: Line = .empty;
    try out.append(a, s.name);
    if (s.size.width > 0) try out.append(a, units.say(a, "{d} x {d}", .{ s.size.width, s.size.height }));
    if (s.draws > 0) try out.append(a, counted(a, s.draws, "draw", "draws"));
    if (s.nanos) |ns| try out.append(a, share(a, t.nanos, ns));
    return std.mem.join(a, ", ", out.items);
}

/// Everything known of a draw.
pub fn ofDraw(a: std.mem.Allocator, c: *const W.DrawnCommand, state: ?W.DrawState, whole: u64) ![]const u8 {
    var out: Line = .empty;
    try out.append(a, c.name.slice());
    if (c.count > 0) try out.append(a, units.say(a, "{s} {s}", .{ units.count(a, c.count), partsOf(c) }));
    if (c.instances > 1) try out.append(a, units.say(a, "{s} instances", .{units.count(a, c.instances)}));
    if (c.pixels.get()) |n| try out.append(a, counted(a, n, "pixel", "pixels"));
    if (c.nanos.get()) |ns| try out.append(a, share(a, whole, ns));
    if (state) |s| {
        try out.append(a, switch (s.cull) {
            .none => "culls nothing",
            .front => "culls front faces",
            .back => "culls back faces",
            else => "unknown culling",
        });
        try out.append(a, if (s.depth.get()) |x| units.say(a, "depth {s}{s}", .{ comparison(x), if (s.writesDepth) " and written" else "" }) else "depth not tested");
        try out.append(a, if (s.blends) "blends" else "doesn't blend");
        if (s.stencil) try out.append(a, "stencil");
        if (s.wireframe) try out.append(a, "wireframe");
    }
    return std.mem.join(a, ", ", out.items);
}

pub fn partsOf(c: *const W.DrawnCommand) []const u8 {
    if (c.kind == .dispatch) return if (c.count == 1) "thread group" else "thread groups";
    const name = c.name.slice();
    const is_indexed = std.mem.find(u8, name, "Indexed") != null or std.mem.find(u8, name, "Elements") != null;
    return if (c.count == 1) (if (is_indexed) "index" else "vertex") else if (is_indexed) "indices" else "vertices";
}

fn counted(a: std.mem.Allocator, n: u64, one: []const u8, more: []const u8) []const u8 {
    return units.say(a, "{s} {s}", .{ units.count(a, n), if (n == 1) one else more });
}

/// `ns` on the GPU, and how much of the frame's that is.
fn share(a: std.mem.Allocator, whole: u64, ns: u64) []const u8 {
    if (whole == 0) return units.time(a, ns);
    return units.say(a, "{s} ({d:.1}% of the frame)", .{ units.time(a, ns), 100 * @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(whole)) });
}

/// What's drawn where its depth is this to what's there.
fn comparison(x: W.Comparison) []const u8 {
    return switch (x) {
        .never => "never",
        .less => "less",
        .equal => "equal",
        .lessEqual => "less or equal",
        .greater => "greater",
        .notEqual => "not equal",
        .greaterEqual => "greater or equal",
        .always => "always",
        else => "unknown",
    };
}

const tests = struct {
    const testing = std.testing;

    test ofDraw {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const c: W.DrawnCommand = .{ .kind = .draw, .name = .from("DrawIndexed"), .count = 1200, .pixels = .from(1), .nanos = .from(500) };
        try testing.expectEqualStrings("DrawIndexed, 1,200 indices, 1 pixel, 500 ns (50.0% of the frame)", try ofDraw(a, &c, null, 1000));
        try testing.expectEqualStrings("Draw, 3 vertices, culls nothing, depth not tested, blends", try ofDraw(a, &.{ .kind = .draw, .name = .from("Draw"), .count = 3 }, .{ .writesDepth = false, .blends = true }, 0));
    }
};

test {
    _ = tests;
}
