//! An image from a file, with mipmaps, that any `Drawer` can make a texture of. Reference counted. Any thread.

const std = @import("std");
const os = @import("lib_os");
const texzel = @import("texzel");
const math = @import("lib_math");
const Pixels = @import("drawing.zig").Pixels;

const Rgba = texzel.pixel_formats.RGBA8U;
const Raw = texzel.core.RawImageData(Rgba);
const mips = texzel.core.mips;

const Image = @This();

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),

/// Biggest first, what `Drawer.create` takes.
levels: []Pixels,

/// All of theirs.
pixels: []u8,

/// Called once when a plugin's holder drops it, instead of `release`.
dropped: ?Dropped = null,

pub const Dropped = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void };

/// `file` is a PNG, a JPEG or anything else texzel reads. Scaled down to what's needed if it's never drawn bigger than `most`.
pub fn read(a: std.mem.Allocator, file: []const u8, most: ?math.Size) error{ OutOfMemory, Unreadable }!*Image {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const whole = texzel.readFile(arena.allocator(), Rgba, file, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
    // Clear pixels get mixed in at edges, so give them their neighbors' color
    mips.bleed(arena.allocator(), Rgba, whole, .{}) catch return error.OutOfMemory;
    const below = mips.generate(arena.allocator(), Rgba, whole, .{ .srgb = true }) catch return error.OutOfMemory;
    var used = try std.mem.concat(arena.allocator(), *Raw, &.{ &.{whole}, below.levels });
    if (most) |m| while (used.len > 1 and used[1].dimensions.width >= m.width and used[1].dimensions.height >= m.height) {
        used = used[1..];
    };

    var sum: usize = 0;
    for (used) |raw| sum += raw.asBuffer().len;
    const image = try a.create(Image);
    errdefer a.destroy(image);
    const levels = try a.alloc(Pixels, used.len);
    errdefer a.free(levels);
    image.* = .{ .a = a, .levels = levels, .pixels = try a.alloc(u8, sum) };
    var rest = image.pixels;
    for (levels, used) |*l, raw| {
        l.* = .{ .width = raw.dimensions.width, .height = raw.dimensions.height, .data = rest.ptr };
        @memcpy(rest[0..raw.asBuffer().len], raw.asBuffer());
        rest = rest[raw.asBuffer().len..];
    }
    return image;
}

/// One of every level's RGBA8 pixels, the biggest first with no gaps, which are copied.
pub fn fromPixels(a: std.mem.Allocator, width: u32, height: u32, levels: u32, pixels: []const u8) error{OutOfMemory}!*Image {
    const image = try a.create(Image);
    errdefer a.destroy(image);
    const all = try a.alloc(Pixels, levels);
    errdefer a.free(all);
    image.* = .{ .a = a, .levels = all, .pixels = try a.dupe(u8, pixels) };
    var at: usize = 0;
    for (all, 0..) |*l, i| {
        l.* = .{ .width = @max(width >> @intCast(i), 1), .height = @max(height >> @intCast(i), 1), .data = image.pixels[at..].ptr };
        at += @as(usize, l.width) * l.height * 4;
    }
    std.debug.assert(at == pixels.len);
    return image;
}

/// `Wraith.Ui.Picture`'s.
pub fn drop(image: *Image) void {
    if (image.dropped) |d| d.func(d.ctx) else image.release();
}

pub fn retain(image: *Image) void {
    image.refs.retain();
}

pub fn release(image: *Image) void {
    if (!image.refs.release()) return;
    image.a.free(image.pixels);
    image.a.free(image.levels);
    image.a.destroy(image);
}

/// The size of the biggest level.
pub fn size(image: *const Image) math.Vec2f {
    return .{ .x = @floatFromInt(image.levels[0].width), .y = @floatFromInt(image.levels[0].height) };
}

pub const tests = struct {
    const testing = std.testing;

    /// A PNG, its left half red and its right blue.
    pub fn testFile(width: u32, height: u32) ![]u8 {
        const raw = try Raw.init(testing.allocator, .{ .width = width, .height = height });
        defer raw.deinit();
        for (raw.data, 0..) |*p, i| p.* = if (i % width < width / 2) .{ .r = 255 } else .{ .b = 255 };
        return texzel.writeFile(testing.allocator, .png, Rgba, raw, .{});
    }

    test "kept no bigger than it's drawn, and nothing without the memory" {
        const file = try testFile(64, 32);
        defer testing.allocator.free(file);
        const image = try read(testing.allocator, file, .{ .width = 16, .height = 5 });
        defer image.release();
        try testing.expectEqual(math.Vec2f{ .x = 16, .y = 8 }, image.size());
        try testing.expectEqual(5, image.levels.len);
        try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, image.levels[1].data[0..4].*);
        try testing.expectError(error.Unreadable, read(testing.allocator, "nothing", null));
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn go(a: std.mem.Allocator, bytes: []const u8) !void {
                (try read(a, bytes, .{ .width = 16, .height = 8 })).release();
            }
        }.go, .{file});
    }
};

test {
    _ = tests;
}
