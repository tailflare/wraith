//! Textures for the images and live game pictures a surface shows, loaded while they're visible. Drawing uses them by `ref`.

const std = @import("std");
const c = @import("lib_imgui").c;
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const Ui = @import("wraith_ui").Wraith.Ui;

const Image = gpu.Image;
const Live = gpu.Live;

const Pictures = @This();

/// By where each is.
all: std.hash_map.Auto(usize, Shown) = .empty,

pub const Picture = union(enum) {
    image: *Image,
    live: Live.Taken,

    fn key(p: Picture) usize {
        return switch (p) {
            .image => |x| @intFromPtr(x),
            .live => |x| @intFromPtr(x.of),
        };
    }

    pub fn size(p: Picture) math.Vec2f {
        return switch (p) {
            inline else => |x| x.size(),
        };
    }

    fn release(p: Picture) void {
        switch (p) {
            inline else => |x| x.release(),
        }
    }
};

const Shown = struct {
    what: Picture,
    texture: gpu.Texture = 0,

    /// Whose `texture` is, for a live one.
    follower: gpu.d3d11.Follower = .{},

    /// The live frame it was painted with, till that's drawn.
    taken: ?Live.Newest = null,

    /// Since it was last drawn.
    frames: u32 = 0,

    /// `x`'s frame instead of the last.
    fn take(s: *Shown, x: Live.Taken) void {
        s.giveBack();
        const n = x.frame orelse return;
        if (x.of.takeAgain(&n)) s.taken = n;
    }

    fn giveBack(s: *Shown) void {
        if (s.taken) |*n| s.what.live.of.giveBack(n);
        s.taken = null;
    }

    fn letGo(s: *Shown, drawer: anytype) void {
        s.giveBack();
        if (s.what == .image) drawer.destroy(s.texture);
        s.follower.deinit();
        s.texture = 0;
    }
};

/// How many frames one outlasts being seen.
const lasts_for = 120;

/// What to draw `p` with, or null without the memory.
pub fn ref(t: *Pictures, a: std.mem.Allocator, p: Picture) ?c.ImTextureRef {
    const slot = t.all.getOrPut(a, p.key()) catch return null;
    if (!slot.found_existing) {
        switch (p) {
            inline else => |x| x.retain(),
        }
        slot.value_ptr.* = .{ .what = p };
    }
    slot.value_ptr.frames = 0;
    if (p == .live) slot.value_ptr.take(p.live);
    return .{ ._TexData = null, ._TexID = p.key() };
}

/// `ref`'s texture on the GPU, 0 if it's not there.
pub fn textureOf(t: *const Pictures, id: c.ImTextureID) gpu.Texture {
    return if (t.all.get(@intCast(id))) |s| s.texture else 0;
}

/// Call before drawing each frame. Uploads the ones it needs, and frees ones unused for a while.
pub fn upload(t: *Pictures, drawer: anytype) !void {
    var it = t.all.iterator();
    while (it.next()) |e| {
        const s = e.value_ptr;
        if (s.frames > lasts_for) {
            const p = s.what;
            s.letGo(drawer);
            t.all.removeByPtr(e.key_ptr);
            p.release();
            continue;
        }
        const drawn = s.frames == 0;
        s.frames += 1;
        switch (s.what) {
            .image => |p| if (s.texture == 0) {
                s.texture = try drawer.create(p.levels);
            },
            // Only our own windows show it, as the game already has it
            .live => |p| {
                defer s.giveBack();
                if (@TypeOf(drawer) != *gpu.d3d11.Drawer or !drawn) continue;
                p.of.ask();
                s.texture = drawer.follow(&s.follower, p.of, s.taken);
            },
        }
    }
}

/// Frees them from the GPU until they're drawn again.
pub fn forget(t: *Pictures, drawer: anytype) void {
    var it = t.all.valueIterator();
    while (it.next()) |s| s.letGo(drawer);
}

/// Gets ours from a `Wraith.Ui.Draw` picture, or null if it isn't one.
pub fn of(given: Ui.Picture) ?Picture {
    if (given.table == &Ui.Picture.Impl(Image).table) return .{ .image = @ptrCast(@alignCast(given.self)) };
    if (given.table == &Ui.Picture.Impl(Live.Taken).table) return .{ .live = @as(*const Live.Taken, @ptrCast(@alignCast(given.self))).* };
    return null;
}

/// With none left on a GPU.
pub fn deinit(t: *Pictures, a: std.mem.Allocator) void {
    var it = t.all.valueIterator();
    while (it.next()) |s| {
        s.giveBack();
        s.what.release();
    }
    t.all.deinit(a);
}

// Tests

const testing = std.testing;
const Surface = @import("../surface/Surface.zig");

test "drawn filling its room inside a shape, made again on another device, and let go once unseen" {
    const D3d = gpu.d3d11;
    const file = try Image.testFile(64, 32);
    defer testing.allocator.free(file);
    const p = try Image.read(testing.allocator, file, null);
    defer p.release();
    try testing.expectEqual(p, of(.from(p)).?.image);
    try testing.expectEqual(null, of(.none));
    var s: Surface = try .init(testing.allocator, Surface.test_options);
    defer s.deinit();
    for (0..2) |_| {
        const device: D3d.Device = try .create();
        defer device.release();
        var drawer: D3d.Drawer = try .init(device);
        defer drawer.deinit();
        var seen: D3d.Picture = try .init(device, 40, 40);
        defer seen.deinit();
        defer s.release(&drawer);
        s.begin(40, 40, 1, 0.01);
        s.ui.p = s.ui.painter(c.ImGui_GetForegroundDrawList().?);
        // A square, so its sides are cut off, without its bottom right corner
        s.ui.picture(s.ui.p, .{ .image = p }, &.{ .{ .x = 10, .y = 10 }, .{ .x = 30, .y = 10 }, .{ .x = 30, .y = 20 }, .{ .x = 20, .y = 30 }, .{ .x = 10, .y = 30 } }, .{ .x = 10, .y = 10, .w = 20, .h = 20 }, 0xFFFFFFFF, false);
        s.end();
        drawer.clear(seen.target, .{ 0, 0, 0, 1 });
        try s.draw(&drawer, seen.target);
        const pixels = try seen.read(testing.allocator);
        defer testing.allocator.free(pixels);
        // BGR
        for ([_][3]usize{ .{ 10, 10, 0x0000ff }, .{ 10, 29, 0x0000ff }, .{ 29, 10, 0xff0000 }, .{ 28, 28, 0 }, .{ 9, 10, 0 }, .{ 10, 30, 0 } }) |at| {
            const got = pixels[(at[1] * 40 + at[0]) * 4 ..][0..3];
            const want: [3]u8 = .{ @truncate(at[2] >> 16), @truncate(at[2] >> 8), @truncate(at[2]) };
            for (got, want) |g, w| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(w)), @as(f32, @floatFromInt(g)), 3);
        }
    }
    try testing.expectEqual(2, p.refs.holders());
    const device: D3d.Device = try .create();
    defer device.release();
    var drawer: D3d.Drawer = try .init(device);
    defer drawer.deinit();
    defer s.release(&drawer);
    for (0..lasts_for + 2) |_| try s.ui.pictures.upload(&drawer);
    try testing.expectEqual(1, p.refs.holders());
}
