//! What sizes a frame's picture was drawn in, as a game can stretch it to the screen's.

const std = @import("std");
const math = @import("lib_math");
const Frame = @import("Frame.zig");
const Point = @import("Point.zig");
const Textures = @import("Textures.zig");
const W = @import("wraith").Wraith;

const Size = math.Size;

/// Where a draw is looked at to tell whether it covers the picture.
pub const covering = [_][2]f32{ .{ 0.5, 0.5 }, .{ 0.05, 0.05 }, .{ 0.95, 0.05 }, .{ 0.05, 0.95 }, .{ 0.95, 0.95 } };

pub fn has(shapes: []const Size, size: Size) bool {
    for (shapes) |s| if (Point.isShaped(size, s)) return true;
    return false;
}

/// What the frame has of a texture.
const Known = struct { size: ?Size, first: usize };

/// The size of what's stretched to the finished picture, `shapes[0]`, if it's none of `shapes`. `covers` is whether each command drew all of one.
pub fn stretched(gpa: std.mem.Allocator, f: *const Frame, shapes: []const Size, covers: []const bool, seen: ?*Textures) error{OutOfMemory}!?Size {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var known: std.hash_map.Auto(u64, Known) = .empty;
    var finished: ?u64 = null;
    for (f.commands.items, 0..) |*c, i| {
        if (c.targets != Frame.none) for (f.targets.items[c.targets]) |*t| {
            const entry = try known.getOrPut(a, t.handle);
            if (!entry.found_existing) entry.value_ptr.* = .{ .size = t.size, .first = i };
            if (!t.depth and std.meta.eql(t.size, shapes[0])) finished = t.handle;
        };
        for (texturesOf(f, c)) |*t| if (t.written) {
            const entry = try known.getOrPut(a, t.handle);
            if (!entry.found_existing) entry.value_ptr.* = .{ .size = sizeOf(seen, t.handle), .first = i };
        };
    }
    const Next = struct { handle: u64, end: usize };
    var next: std.ArrayList(Next) = .empty;
    try next.append(a, .{ .handle = finished orelse return null, .end = f.commands.items.len });
    var followed: std.hash_map.Auto(u64, void) = .empty;
    while (next.pop()) |x| {
        if ((try followed.getOrPut(a, x.handle)).found_existing) continue;
        var n = x.end;
        while (n > 0) {
            n -= 1;
            const c = &f.commands.items[n];
            if (!writes(f, c, x.handle)) continue;
            // What was there before is gone
            if (c.it.kind == .clear) break;
            if (c.it.kind == .unknown or (c.it.kind == .draw and !covers[n])) continue;
            var largest: ?Size = null;
            var is_shaped = false;
            for (texturesOf(f, c)) |*t| {
                if (t.written or t.handle == x.handle) continue;
                const it = known.get(t.handle) orelse continue;
                const size = it.size orelse continue;
                if (it.first >= n) continue;
                if (has(shapes, size)) {
                    is_shaped = true;
                    try next.append(a, .{ .handle = t.handle, .end = n });
                } else if (largest == null or area(size) > area(largest.?)) largest = size;
            }
            // Only its shaders know all it reads if it picks
            if (!is_shaped and !c.it.picks) if (largest) |size| return size;
            const blends = c.it.kind == .draw and (if (c.state) |s| s.blends else true);
            if (!blends) break;
        }
    }
    return null;
}

fn texturesOf(f: *const Frame, c: *const Frame.Command) []const W.DrawnTexture {
    return f.textures.items[c.textures.first..][0..c.textures.count];
}

fn writes(f: *const Frame, c: *const Frame.Command, handle: u64) bool {
    if (c.targets != Frame.none) for (f.targets.items[c.targets]) |*t| if (t.handle == handle) return true;
    for (texturesOf(f, c)) |*t| if (t.written and t.handle == handle) return true;
    return false;
}

fn sizeOf(seen: ?*Textures, handle: u64) ?Size {
    const what, _ = (seen orelse return null).describe(handle) orelse return null;
    return if (what.shape == .flat) what.size else null;
}

fn area(s: Size) u64 {
    return @as(u64, s.width) * s.height;
}

const tests = struct {
    const testing = std.testing;

    test "what's stretched to the screen is found from the finished picture back" {
        const screen: Size = .{ .width = 256, .height = 144 };
        const wide: Size = .{ .width = 384, .height = 108 };
        const square: Size = .{ .width = 512, .height = 512 };
        const f: *Frame = try .create(testing.allocator);
        defer f.destroy();
        const Making = struct {
            f: *Frame,

            fn add(m: @This(), kind: W.DrawnKind, into: ?struct { u64, Size }, reads: []const u64, blends: bool) !void {
                const a = m.f.arena.allocator();
                const first: u32 = @intCast(m.f.textures.items.len);
                for (reads) |h| try m.f.textures.append(a, .{ .handle = h });
                const targets: []const W.DrawnTarget = if (into) |x| &.{.{ .handle = x[0], .size = x[1], .format = .from("") }} else &.{};
                try m.f.commands.append(a, .{ .it = .{ .kind = kind, .name = .from("") }, .targets = try m.f.intoOf(targets), .textures = .{ .first = first, .count = @intCast(reads.len) }, .state = .{ .blends = blends } });
            }
        };
        const m: Making = .{ .f = f };
        try m.add(.draw, .{ 1, square }, &.{}, false);
        try m.add(.draw, .{ 2, wide }, &.{ 1, 9 }, false);
        // A mirror's in the picture, which doesn't cover it
        try m.add(.draw, .{ 3, screen }, &.{1}, false);
        try m.add(.draw, .{ 3, screen }, &.{2}, false);
        // What's over it blends
        try m.add(.draw, .{ 4, screen }, &.{}, false);
        try m.add(.draw, .{ 3, screen }, &.{4}, true);
        const covers = [_]bool{ false, false, false, true, false, true };
        try testing.expectEqual(wide, try stretched(testing.allocator, f, &.{screen}, &covers, null));
        try testing.expectEqual(null, try stretched(testing.allocator, f, &.{screen}, &@as([6]bool, @splat(false)), null));
        // And no further, as the wide one isn't covered
        try testing.expectEqual(null, try stretched(testing.allocator, f, &.{ screen, wide }, &covers, null));
        try testing.expect(has(&.{ screen, wide }, .{ .width = 128, .height = 72 }));
        try testing.expect(!has(&.{ screen, wide }, square));
    }
};

test {
    _ = tests;
}
