//! Textures for images and game pictures, loaded while visible.

const std = @import("std");
const c = @import("lib_imgui").c;
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const Ui = @import("wraith_ui").Wraith.Ui;

const Image = gpu.Image;
const Views = gpu.Views;
const Viewer = gpu.d3d11.Viewer;

const Pictures = @This();

/// By address.
all: std.hash_map.Auto(usize, Shown) = .empty,

/// Made for the first game picture.
viewer: ?Viewer = null,

pub const Picture = union(enum) {
    image: *Image,

    shown: Views.Shown,
    cube: Views.ShownCube,

    fn key(p: Picture) usize {
        return switch (p) {
            .image => |x| @intFromPtr(x),
            .shown => |x| @intFromPtr(x.of),
            .cube => |x| @intFromPtr(x.sides[0]),
        };
    }

    pub fn size(p: Picture) math.Vec2f {
        return switch (p) {
            inline else => |x| x.size(),
        };
    }

    pub fn retain(p: Picture) void {
        switch (p) {
            .image => |x| x.retain(),
            .shown => |x| x.of.retain(),
            .cube => |x| for (x.sides) |view| view.retain(),
        }
    }

    pub fn release(p: Picture) void {
        switch (p) {
            .image => |x| x.release(),
            .shown => |x| x.of.release(),
            .cube => |x| for (x.sides) |view| view.release(),
        }
    }
};

const Shown = struct {
    what: Picture,
    texture: gpu.drawing.Texture = 0,

    /// Owns a game picture's `texture`, with the copies held until it's drawn.
    picture: Viewer.Picture = .{},

    cube: Viewer.CubePicture = .{},
    copies: [6]?*gpu.Shared = @splat(null),

    /// A cube's size, in pixels.
    to: [2]u32 = .{ 0, 0 },

    /// Since last drawn.
    frames: u32 = 0,

    fn drop(s: *Shown) void {
        for (s.copies) |copy| if (copy) |x| x.release();
        s.copies = @splat(null);
    }

    fn letGo(s: *Shown, drawer: anytype) void {
        s.drop();
        if (s.what == .image) drawer.destroy(s.texture);
        s.picture.deinit();
        s.cube.deinit();
        s.texture = 0;
    }
};

/// Frames to keep one after it was drawn.
const lasts_for = 120;

pub const Ref = struct { texture: c.ImTextureRef, size: math.Vec2f };

/// Over `room`, in pixels. Null if out of memory or not ready.
pub fn ref(t: *Pictures, a: std.mem.Allocator, p: Picture, room: math.Vec2f) ?Ref {
    const slot = t.all.getOrPut(a, p.key()) catch return null;
    if (!slot.found_existing) {
        p.retain();
        slot.value_ptr.* = .{ .what = p };
    }
    const s = slot.value_ptr;
    s.frames = 0;
    var size = p.size();
    if (p != .image) s.drop();
    // The look can change
    switch (p) {
        .image => {},
        .shown => |x| {
            s.what.shown.look = x.look;
            if (x.copy) |copy| copy.retain();
            s.copies[0] = x.copy orelse x.of.take() orelse return null;
        },
        .cube => |x| {
            s.what.cube = x;
            size = room;
            for (&s.to, [_]f32{ room.x, room.y }) |*to, n| to.* = @trunc(@ceil(std.math.clamp(n, 1, Viewer.most_side)));
            for (x.sides, &s.copies) |view, *to| to.* = view.take();
            if (std.mem.findScalar(?*gpu.Shared, &s.copies, null) != null) return null;
        },
    }
    return .{ .texture = .{ ._TexData = null, ._TexID = p.key() }, .size = size };
}

/// 0 if it isn't there.
pub fn textureOf(t: *const Pictures, id: c.ImTextureID) gpu.drawing.Texture {
    return if (t.all.get(@intCast(id))) |s| s.texture else 0;
}

/// Before each frame. Uploads what it needs, and frees what's unused for a while.
pub fn upload(t: *Pictures, a: std.mem.Allocator, drawer: anytype) !void {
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
            .shown => |*x| {
                defer s.drop();
                if (@TypeOf(drawer) != *gpu.d3d11.drawing.Drawer or !drawn) continue;
                x.of.level.store(x.look.level, .monotonic);
                x.of.ask();
                if (t.viewer == null) t.viewer = try .init(drawer.on);
                if (s.copies[0]) |copy| s.texture = s.picture.show(&t.viewer.?, a, x.of, copy, x.look);
            },
            .cube => |*x| {
                defer s.drop();
                if (@TypeOf(drawer) != *gpu.d3d11.drawing.Drawer or !drawn) continue;
                for (x.sides) |view| {
                    view.level.store(x.look.level, .monotonic);
                    view.ask();
                }
                if (t.viewer == null) t.viewer = try .init(drawer.on);
                var copies: [6]*gpu.Shared = undefined;
                const all = for (s.copies, &copies) |copy, *to| {
                    to.* = copy orelse break false;
                } else true;
                if (all) s.texture = s.cube.show(&t.viewer.?, a, x, copies, s.to);
            },
        }
    }
    if (t.viewer) |*v| v.tidy();
}

/// Until drawn again.
pub fn forget(t: *Pictures, a: std.mem.Allocator, drawer: anytype) void {
    var it = t.all.valueIterator();
    while (it.next()) |s| s.letGo(drawer);
    if (t.viewer) |*v| v.deinit(a);
    t.viewer = null;
}

pub fn of(given: Ui.Picture) ?Picture {
    if (given.table == &Ui.Picture.Impl(Image).table) return .{ .image = @ptrCast(@alignCast(given.self)) };
    if (given.table == &Ui.Picture.Impl(Views.Shown).table) return .{ .shown = @as(*const Views.Shown, @ptrCast(@alignCast(given.self))).* };
    if (given.table == &Ui.Picture.Impl(Views.ShownCube).table) return .{ .cube = @as(*const Views.ShownCube, @ptrCast(@alignCast(given.self))).* };
    if (given.table == &Ui.Picture.Impl(Views.View).table) return .{ .shown = .{ .of = @ptrCast(@alignCast(given.self)) } };
    return null;
}

/// Call `forget` first.
pub fn deinit(t: *Pictures, a: std.mem.Allocator) void {
    var it = t.all.valueIterator();
    while (it.next()) |s| {
        s.drop();
        s.what.release();
    }
    t.all.deinit(a);
}

const tests = struct {
    const testing = std.testing;
    const Surface = @import("../surface/Surface.zig");

    test "drawn filling its room inside a shape, made again on another device, and let go once unseen" {
        const D3d = gpu.d3d11.drawing;
        const file = try Image.tests.testFile(64, 32);
        defer testing.allocator.free(file);
        const p = try Image.read(testing.allocator, file, null);
        defer p.release();
        try testing.expectEqual(p, of(.from(p)).?.image);
        try testing.expectEqual(null, of(.none));
        var s: Surface = try .init(testing.allocator, Surface.test_options);
        defer s.deinit();
        for (0..2) |_| {
            const device: D3d.On = try .create();
            defer device.release();
            var drawer: D3d.Drawer = try .init(device);
            defer drawer.deinit();
            var seen: D3d.Picture = try .init(device, 40, 40);
            defer seen.deinit();
            defer s.release(&drawer);
            s.begin(40, 40, 1, 0.01);
            s.ui.p = s.ui.painter(c.ImGui_GetForegroundDrawList().?);
            // Cropped to a square, without its bottom right corner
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
        const device: D3d.On = try .create();
        defer device.release();
        var drawer: D3d.Drawer = try .init(device);
        defer drawer.deinit();
        defer s.release(&drawer);
        for (0..lasts_for + 2) |_| try s.ui.pictures.upload(testing.allocator, &drawer);
        try testing.expectEqual(1, p.refs.holders());
    }
};

test {
    _ = tests;
}
