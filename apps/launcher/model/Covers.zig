//! Game pictures, tall for cards and wide for game pages. Loaded when first drawn, and dropped when enough others have been.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const Image = @import("lib_gpu").Image;
const C = @import("shared_commands").Commands;

const Covers = @This();

/// Any thread's.
a: std.mem.Allocator,

/// Signaled when one is needed, on the thread drawing it.
bell: *os.sync.Signal,

/// Guards everything here.
lock: os.sync.Mutex = .{},
all: std.array_hash_map.Custom(Key, *Cover, Key.Context, true) = .empty,
frame: u64 = 1,

/// The display scale, for how big to load them.
scale: f32 = 1,

/// How many to keep loaded.
const max_covers = 128;

pub const Shape = C.Shape;

const Key = struct {
    id: []const u8,
    shape: Shape,

    const Context = struct {
        pub fn hash(_: Context, k: Key) u32 {
            return std.array_hash_map.hashString(k.id) +% @as(u32, @intCast(@backingInt(k.shape)));
        }

        pub fn eql(_: Context, x: Key, y: Key, _: usize) bool {
            return x.shape == y.shape and std.mem.eql(u8, x.id, y.id);
        }
    };
};

/// A game's, for as long as `Covers` is.
pub const Cover = struct {
    covers: *Covers,
    id: []const u8,
    shape: Shape,
    state: enum { unseen, wanted, asked, here, none } = .unseen,
    image: ?*Image = null,

    /// It's changed since it was asked for.
    stale: bool = false,

    /// The last frame it was drawn in.
    seen: u64 = 0,

    /// The picture, or null if it isn't loaded or doesn't exist. The caller releases it.
    pub fn look(x: *Cover) ?*Image {
        const c = x.covers;
        c.lock.lock();
        defer c.lock.unlock();
        x.seen = c.frame;
        if (x.state == .unseen) {
            x.state = .wanted;
            c.bell.set();
        }
        if (x.image) |i| i.retain();
        return x.image;
    }
};

/// With nothing drawing or fetching them.
pub fn deinit(c: *Covers) void {
    for (c.all.values()) |x| {
        if (x.image) |i| i.release();
        c.a.free(x.id);
        c.a.destroy(x);
    }
    c.all.deinit(c.a);
}

/// Game `id`'s.
pub fn of(c: *Covers, id: []const u8, shape: Shape) error{OutOfMemory}!*Cover {
    c.lock.lock();
    defer c.lock.unlock();
    if (c.all.get(.{ .id = id, .shape = shape })) |x| return x;
    try c.all.ensureUnusedCapacity(c.a, 1);
    const x = try c.a.create(Cover);
    errdefer c.a.destroy(x);
    x.* = .{ .covers = c, .id = try c.a.dupe(u8, id), .shape = shape };
    c.all.putAssumeCapacity(.{ .id = x.id, .shape = shape }, x);
    return x;
}

/// Before each frame is drawn, at the display's `scale`.
pub fn begin(c: *Covers, scale: f32) void {
    c.lock.lock();
    defer c.lock.unlock();
    c.frame += 1;
    c.scale = scale;
}

/// The next one to load: the most recently seen, then the first requested.
pub fn next(c: *Covers) ?*Cover {
    c.lock.lock();
    defer c.lock.unlock();
    var best: ?*Cover = null;
    for (c.all.values()) |x| {
        if (x.state == .wanted and (best == null or x.seen > best.?.seen)) best = x;
    }
    if (best) |x| x.state = .asked;
    return best;
}

/// What `next`'s file is, read here, or null if it has none.
pub fn give(c: *Covers, x: *Cover, file: ?[]const u8) void {
    c.lock.lock();
    const scale = c.scale;
    c.lock.unlock();
    // The biggest they're drawn
    const most: math.Size = if (x.shape == .wide) .{ .width = 1920, .height = 1080 } else .{ .width = @ceil(240 * scale), .height = @ceil(320 * scale) };
    const image = if (file) |f| Image.read(c.a, f, most) catch null else null;
    c.lock.lock();
    defer c.lock.unlock();
    x.image = image;
    x.state = if (image == null) .none else .here;
    if (x.stale) c.drop(x);
    c.trim();
}

/// Game `id`'s have changed, so they're requested again as they're next drawn.
pub fn forget(c: *Covers, id: []const u8) void {
    c.lock.lock();
    defer c.lock.unlock();
    for ([_]Shape{ .wide, .tall }) |shape| {
        const x = c.all.get(.{ .id = id, .shape = shape }) orelse continue;
        if (x.state == .asked) x.stale = true else c.drop(x);
    }
}

/// Under the lock.
fn drop(_: *Covers, x: *Cover) void {
    if (x.image) |i| i.release();
    x.image = null;
    x.state = .unseen;
    x.stale = false;
}

/// The request failed, so it's requested again when it's next drawn.
pub fn unasked(c: *Covers, x: *Cover) void {
    c.lock.lock();
    defer c.lock.unlock();
    x.state = .unseen;
}

/// Frees the one seen longest ago, if there are too many and it's not on the screen.
fn trim(c: *Covers) void {
    var count: usize = 0;
    var oldest: ?*Cover = null;
    for (c.all.values()) |x| if (x.image != null) {
        count += 1;
        if (oldest == null or x.seen < oldest.?.seen) oldest = x;
    };
    const x = oldest orelse return;
    if (count <= max_covers or x.seen + 1 >= c.frame) return;
    c.drop(x);
}

const tests = struct {
    test "fetched as they're seen, the newest first, and the oldest let go" {
        const a = std.testing.allocator;
        var bell: os.sync.Signal = .{};
        var c: Covers = .{ .a = a, .bell = &bell };
        defer c.deinit();
        const file = try Image.tests.testFile(8, 8);
        defer a.free(file);
        const one = try c.of("one", .tall);
        const two = try c.of("two", .tall);
        try std.testing.expectEqual(one, try c.of("one", .tall));
        try std.testing.expectEqual(null, c.next());
        try std.testing.expectEqual(null, one.look());
        try std.testing.expect(bell.wait(0));
        c.begin(1);
        try std.testing.expectEqual(null, two.look());
        try std.testing.expectEqual(two, c.next().?);
        try std.testing.expectEqual(one, c.next().?);
        try std.testing.expectEqual(null, c.next());
        try std.testing.expect(one != try c.of("one", .wide));
        c.give(two, null);
        try std.testing.expectEqual(null, two.look());
        try std.testing.expectEqual(null, c.next());
        c.give(one, file);
        one.look().?.release();

        // Changed once it's here, and as it's asked for
        c.forget("one");
        try std.testing.expectEqual(null, one.look());
        try std.testing.expectEqual(one, c.next().?);
        c.forget("one");
        c.give(one, file);
        try std.testing.expectEqual(null, one.look());
        try std.testing.expectEqual(one, c.next().?);
        c.give(one, file);
        one.look().?.release();

        for (0..max_covers) |i| {
            c.begin(1);
            var buf: [8]u8 = undefined;
            const x = try c.of(try std.fmt.bufPrint(&buf, "{d}", .{i}), .tall);
            _ = x.look();
            c.give(c.next().?, file);
        }
        try std.testing.expectEqual(null, one.look());
        try std.testing.expectEqual(one, c.next().?);
    }
};

test {
    _ = tests;
}
