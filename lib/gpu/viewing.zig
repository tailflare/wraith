//! For tests of what a game's `Views` show on a device of ours.

const std = @import("std");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const root = @import("root.zig");
const Shared = root.Shared;
const Views = root.Views;
const Viewer = root.d3d11.Viewer;
const On = root.d3d11.drawing.On;
const Drawer = root.d3d11.drawing.Drawer;

const testing = std.testing;
const a = testing.allocator;
const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;
const Viewing = @This();

/// The game's, which its maker destroys last.
game: *Game,

views: *Views,
device: ?root.Device = null,
ours: On,
drawer: Drawer,
viewer: Viewer,
picture: Viewer.Picture = .{},

/// What the game says of the texture that's shown.
texture: root.Texture = .{ .handle = 0, .states = .{ .all = .{ .access = 0 } } },

is_target: bool = false,
writes: u32 = 0,
frame_as: Shared.Frame = .{},

/// What each frame's painted.
color: [4]f32 = .{ 0, 0, 0, 1 },

pub fn init(game: *Game) !Viewing {
    const views: *Views = try .create(a);
    errdefer views.release();
    const ours: On = try .create();
    errdefer ours.release();
    var drawer: Drawer = try .init(ours);
    errdefer drawer.deinit();
    return .{ .game = game, .views = views, .ours = ours, .drawer = drawer, .viewer = try .init(ours) };
}

pub fn deinit(v: *Viewing) void {
    v.letGo();
    v.views.forget();
    v.views.release();
    v.picture.deinit();
    v.viewer.deinit(a);
    v.drawer.deinit();
    v.ours.release();
}

/// Before the game's device goes or is reset.
pub fn letGo(v: *Viewing) void {
    v.views.letGo();
    if (v.device) |d| d.release();
    v.device = null;
}

const OnTest = struct {
    of: *Viewing,

    pub fn device(o: OnTest) root.Failure!root.Device {
        if (o.of.device == null) o.of.device = try .create(a, o.of.game.handles());
        return o.of.device.?;
    }

    pub fn enter(_: OnTest) void {}

    pub fn leave(_: OnTest) void {}

    pub fn hold(o: OnTest, handle: u64) error{ Gone, NotYet }!Views.Held {
        var what = o.of.texture;
        what.handle = handle;
        return .{ .what = what, .version = .{ .writes = o.of.writes }, .is_target = o.of.is_target };
    }

    pub fn drop(_: OnTest, _: Views.Held) void {}

    pub fn saved(_: OnTest, _: u32, _: u32, _: *root.Unsupported) root.Error!*Shared {
        return error.Failed;
    }

    pub fn liveOf(_: OnTest, _: u32, _: u32) ?u64 {
        return null;
    }

    pub fn frame(o: OnTest, on: root.Device, why: *root.Unsupported) root.Error!*Shared {
        const x = try on.shareFrame(o.of.game.handles(), o.of.game.shown(root.Shown), why);
        x.of.frame = o.of.frame_as;
        return x;
    }

    pub fn waits(o: OnTest) []const u64 {
        return o.of.game.shown(root.Shown).waits;
    }
};

/// One of the game's frames.
pub fn step(v: *Viewing) !void {
    try v.game.paint(v.color);
    if (v.device) |d| try d.step();
    v.views.step(OnTest{ .of = v });
    try v.game.present();
}

/// The copy after `last` of `x`, for the caller to release.
pub fn next(v: *Viewing, x: *Views.View, last: ?u32) !*Shared {
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (true) : (os.thread.sleepMs(1)) {
        x.ask();
        try v.step();
        if (x.why()) |why| {
            std.debug.print("{f} isn't there: {t}\n", .{ x.source, why });
            return error.NotShown;
        }
        const s = x.take() orelse {
            try testing.expect(os.time.nanos() < until);
            continue;
        };
        if (last == null or s.number != last.?) return s;
        s.release();
        try testing.expect(os.time.nanos() < until);
    }
}

pub const Halves = [2][4]u8;

/// What a texture has, in the lower part of its left and right halves.
pub const Case = struct {
    source: u64,
    want: Halves,

    /// Its least is black and its most white.
    is_data: bool = false,

    level: u32 = 0,
    size: [2]u32 = .{ 256, 128 },

    /// The bytes of its first pixel and its last, if they're to be exactly those.
    exact: ?[2][]const u8 = null,
};

/// That `c` is shown right small and whole, and its pixels and bytes can be read.
pub fn check(v: *Viewing, c: Case) !void {
    // Each is seen as a view of its own
    v.picture.deinit();
    defer v.picture.deinit();
    {
        const x = try v.views.view(.{ .texture = .{ .handle = c.source } }, 64);
        defer x.release();
        const s = try v.next(x, null);
        defer s.release();
        try testing.expectEqual(64, x.size().x);
        try testing.expectEqual(32, x.size().y);
        for (c.want, try v.shown(x, s, .{})) |want, is| try close(want, is);
    }
    v.picture.deinit();
    const x = try v.views.view(.{ .texture = .{ .handle = c.source } }, 0);
    defer x.release();
    x.level.store(c.level, .monotonic);
    const s = try v.next(x, null);
    defer s.release();
    try testing.expectEqual(c.size, s.of.size);
    try testing.expectEqual(c.level, s.of.level);
    var look: Views.Look = .{ .stretch = c.is_data };
    for (c.want, try v.shown(x, s, look)) |want, is| try close(want, is);
    const right: [2]u32 = .{ c.size[0] - 1, c.size[1] - 1 };
    const told = for (0..5000) |_| {
        _ = x.getTold(.{ .at = right });
        _ = try v.shown(x, s, look);
        const told = x.getTold(.range);
        if (told.range != null and told.pixel != null) break told;
        os.thread.sleepMs(1);
    } else return error.NeverTold;
    try testing.expectEqual(right, told.pixel.?.at);
    const range = told.range.?;
    for (0..3) |i| {
        // One that only has alpha tells that
        const at: usize = if (s.of.grey() == .alpha) 3 else i;
        const last = told.pixel.?.is[at];
        try testing.expect(last == range.least[at] or last == range.most[at]);
        if (c.is_data) continue;
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(@min(c.want[0][i], c.want[1][i]))) / 255, range.least[at], 0.005);
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(@max(c.want[0][i], c.want[1][i]))) / 255, range.most[at], 0.005);
    }
    if (c.is_data) try testing.expect(range.most[0] > range.least[0]);
    // One channel's grey
    look.channels = .{ false, true, false, false };
    if (!c.is_data) for (c.want, try v.shown(x, s, look)) |want, is| try close(.{ want[1], want[1], want[1], 255 }, is);
    const read = try v.views.read(a, s);
    defer a.free(read.pixels);
    try testing.expectEqual(c.size, [2]u32{ read.width, read.height });
    try v.checkSmaller(x, s, &c);
    if (c.exact) |exact| {
        try testing.expectEqualSlices(u8, exact[0], read.pixels[0..exact[0].len]);
        try testing.expectEqualSlices(u8, exact[1], read.pixels[read.pixels.len - exact[1].len ..]);
    }
}

/// That one made of `s` has the same in it.
fn checkSmaller(v: *Viewing, x: *Views.View, s: *Shared, c: *const Case) !void {
    var one = [_]*Shared{s};
    const side = @max(c.size[0] / 4, 1);
    try v.views.reader.shrink(a, &one, side);
    try testing.expect(one[0] != s);
    defer one[0].release();
    const small = one[0];
    try testing.expect(small.isReady());
    try testing.expectEqual(root.fitted(c.size[0], c.size[1], side), small.of.size);
    try testing.expectEqual(s.of.full, small.of.full);
    v.picture.deinit();
    for (c.want, try v.shown(x, small, .{ .stretch = c.is_data })) |want, is| try close(want, is);
    const read = try v.views.read(a, small);
    defer a.free(read.pixels);
    try testing.expectEqual(small.of.size, [2]u32{ read.width, read.height });
    // It's small enough
    var same = [_]*Shared{small};
    try v.views.reader.shrink(a, &same, side);
    try testing.expectEqual(small, same[0]);
}

/// `s` as it's drawn, in the lower part of its halves.
pub fn shown(v: *Viewing, x: *Views.View, s: *Shared, look: Views.Look) !Halves {
    // As our UI's drawing leaves it
    v.ours.context.OMSetBlendState(v.drawer.blend, null, 0xFFFFFFFF);
    const texture = v.picture.show(&v.viewer, a, x, s, look);
    const all = try v.pixelsOf(texture);
    defer a.free(all);
    const desc = root.d3d11.describe(try textureOf(texture));
    const row = all[desc.Height * 3 / 4 * desc.Width ..];
    return .{ row[desc.Width / 4], row[desc.Width * 3 / 4] };
}

/// Good for as long as its view.
fn textureOf(texture: root.drawing.Texture) !*D.ID3D11Texture2D {
    try testing.expect(texture != 0);
    const view: *D.ID3D11ShaderResourceView = @ptrFromInt(@as(usize, @intCast(texture)));
    var resource: *D.ID3D11Resource = undefined;
    view.GetResource(&resource);
    com.release(resource);
    return @ptrCast(resource);
}

/// All of one that's drawn, for the caller to free.
pub fn pixelsOf(v: *Viewing, shown_as: root.drawing.Texture) ![][4]u8 {
    const texture = try textureOf(shown_as);
    const on = v.ours;
    const desc = root.d3d11.describe(texture);
    const copy = try on.texture(desc.Width, desc.Height, 1, .DXGI_FORMAT_R8G8B8A8_TYPELESS, .D3D11_USAGE_STAGING, .{}, .{ .D3D11_CPU_ACCESS_READ = true });
    defer com.release(copy);
    on.context.CopySubresourceRegion(@ptrCast(copy), 0, 0, 0, 0, @ptrCast(texture), 0, null);
    var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
    try testing.expect(com.ok(on.context.Map(@ptrCast(copy), 0, .D3D11_MAP_READ, 0, &m)));
    defer on.context.Unmap(@ptrCast(copy), 0);
    const out = try a.alloc([4]u8, desc.Width * desc.Height);
    for (0..desc.Height) |y| @memcpy(out[y * desc.Width ..][0..desc.Width], @as([]const [4]u8, @ptrCast(@as([*]const u8, @ptrCast(m.pData.?))[y * m.RowPitch ..][0 .. desc.Width * 4])));
    return out;
}

pub fn close(want: [4]u8, got: [4]u8) !void {
    for (want, got) |w, g| if (@abs(@as(i32, w) - g) > 2) {
        std.debug.print("wanted {any}, got {any}\n", .{ want, got });
        return error.TestExpectedApproxEqAbs;
    };
}

/// 256 by 128 with `values` in its halves, the upper part the other way round.
pub fn pixels(comptime T: type, values: [2]T) ![]T {
    const out = try a.alloc(T, 256 * 128);
    for (out, 0..) |*p, i| p.* = values[@intFromBool((i % 256 >= 128) != (i / 256 < 64))];
    return out;
}

pub const colors: Halves = .{ .{ 255, 0, 0, 255 }, .{ 0, 128, 64, 255 } };
pub const ends: Halves = .{ .{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 } };
pub const greys: Halves = .{ .{ 0x40, 0x40, 0x40, 255 }, .{ 0xC0, 0xC0, 0xC0, 255 } };
