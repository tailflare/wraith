//! The game's live picture, for our own windows. Its render thread copies frames into a few shared textures, and each drawer copies the newest, neither waiting. Reference counted. Any thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const root = @import("root.zig");
const d3d11 = @import("d3d11.zig");
const d3d12 = @import("d3d12.zig");
const d3d10 = @import("d3d10.zig");
const d3d9 = @import("d3d9.zig");
const opengl = @import("opengl.zig");
const vulkan = @import("vulkan.zig");

const Live = @This();

/// How many are shared at most, as each API needs.
pub const most = 4;

/// How long to keep copying frames and the shared textures after the last request, in nanoseconds.
const wanted_for = 250 * std.time.ns_per_ms;
const there_for = 3 * std.time.ns_per_s;

/// How long before sharing is tried again after failing, as trying is slow.
const again_after = std.time.ns_per_s;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),

/// When what draws it last did, in nanoseconds, 0 for never.
asked: os.atomic.Value(u64) = .init(0),

/// The shared textures, and how many frames were copied. Only used on the game's thread.
made: ?Made = null,
count: u64 = 0,

/// When it last couldn't be shared, in nanoseconds, or 0. The game's thread's.
refused: u64 = 0,

/// For what follows.
lock: os.sync.Mutex = .{},
newest: ?Newest = null,
stats: Stats = .{},

/// How many are reading each place.
reading: [most]u32 = @splat(0),

const Made = union(enum) { d3d12: d3d12.Shared, d3d11: d3d11.Shared, d3d10: d3d10.Shared, d3d9: d3d9.Shared, opengl: opengl.Shared, vulkan: vulkan.Shared };

/// What a drawer needs of the newest.
pub const Newest = struct {
    given: Given,
    place: u8,
    width: u32,
    height: u32,
    sent: Sent,
};

/// A copied frame.
pub const Sent = struct {
    /// The number of the frame, counting copied ones.
    number: u64,

    /// When, in nanoseconds.
    at: u64,

    look: Look,
};

/// One the GPU's done copying.
pub const Arrived = struct { place: u8, sent: Sent };

/// What a drawer opens.
pub const Given = struct {
    /// By place, for as many as there are.
    handles: [most]usize = @splat(0),

    /// Another's handles can be the same.
    turn: u32,

    /// They're NT handles, not D3D's older ones, which are opened another way.
    nt: bool = false,

    var turns: os.atomic.Value(u32) = .init(0);

    pub fn init() Given {
        return .{ .turn = turns.fetchAdd(1, .monotonic) +% 1 };
    }
};

/// What a frame's pixels are.
pub const Look = struct {
    output: root.Output = .srgb,

    /// Its SDR white in nits, for HDR.
    white: f32 = 80,

    /// Null if no one knows.
    seen: ?Seen = null,
};

/// Where a frame's world was seen from.
pub const Seen = struct {
    /// From the world to the camera, and from there to clip space.
    view: math.Mat4d,
    projection: math.Mat4d,
};

pub const Stats = struct {
    copied: u64 = 0,
    missed: u64 = 0,

    /// In nanoseconds.
    cpu: u64 = 0,
    gpu: ?u64 = null,

    /// Why there's no picture.
    problem: ?Problem = null,
};

pub const Problem = enum {
    /// The game's API can't share its frames yet.
    api,

    /// Nor can its device or their format.
    sharing,

    /// Its device was made before we could enable this.
    late,

    /// Its GPU isn't the one our windows are drawn with.
    other_gpu,
};

pub fn create(a: std.mem.Allocator) error{OutOfMemory}!*Live {
    const l = try a.create(Live);
    l.* = .{ .a = a };
    return l;
}

pub fn retain(l: *Live) void {
    l.refs.retain();
}

/// The last is after `letGo`.
pub fn release(l: *Live) void {
    if (!l.refs.release()) return;
    std.debug.assert(l.made == null);
    l.a.destroy(l);
}

/// A frame to draw, so what's drawn over it is seen from the same place.
pub const Taken = struct {
    of: *Live,

    /// From `take`. Null until there is one.
    frame: ?Newest,

    /// `Wraith.Ui.Picture`'s, which is only ever lent.
    pub fn drop(_: *Taken) void {}

    /// Zero until there's a frame.
    pub fn size(t: *const Taken) math.Vec2f {
        const n = t.frame orelse return .zero;
        return .{ .x = @floatFromInt(n.width), .y = @floatFromInt(n.height) };
    }

    pub fn retain(t: Taken) void {
        t.of.retain();
    }

    pub fn release(t: Taken) void {
        t.of.release();
    }
};

pub fn current(l: *Live) ?Newest {
    l.lock.lock();
    defer l.lock.unlock();
    return l.newest;
}

/// Takes `current`, which isn't overwritten until it's given back.
pub fn take(l: *Live) ?Newest {
    l.lock.lock();
    defer l.lock.unlock();
    const n = l.newest orelse return null;
    l.reading[n.place] += 1;
    return n;
}

/// Takes `n` once more, while it's taken. False if it's gone with the game's device.
pub fn takeAgain(l: *Live, n: *const Newest) bool {
    l.lock.lock();
    defer l.lock.unlock();
    const now = l.newest orelse return false;
    if (now.given.turn != n.given.turn) return false;
    l.reading[n.place] += 1;
    return true;
}

pub fn giveBack(l: *Live, n: *const Newest) void {
    l.lock.lock();
    defer l.lock.unlock();
    // Its place went with the rest otherwise
    if (l.newest) |now| if (now.given.turn == n.given.turn) {
        l.reading[n.place] -= 1;
    };
}

pub fn figures(l: *Live) Stats {
    l.lock.lock();
    defer l.lock.unlock();
    return l.stats;
}

/// Call while it's being drawn in one of our windows.
pub fn ask(l: *Live) void {
    l.asked.store(os.time.nanos(), .monotonic);
}

/// The next frame's to be copied.
pub fn isAsked(l: *const Live) bool {
    const asked = l.asked.load(.monotonic);
    return asked != 0 and os.time.nanos() -| asked <= wanted_for;
}

pub fn failed(l: *Live, why: ?Problem) void {
    l.lock.lock();
    defer l.lock.unlock();
    l.stats.problem = why;
}

// On the thread the game draws on

/// Copies the finished frame, `pixels` big, without our UI. `on` and `chain` are as in `Guest`. Does nothing if nobody is drawing it.
pub fn copy(l: *Live, on: anytype, pixels: [2]u32, chain: root.Chain, look: Look) void {
    const asked = l.asked.load(.monotonic);
    if (asked == 0) return;
    const now = os.time.nanos();
    if (now -| asked > wanted_for) {
        if (now -| asked > there_for) l.letGo();
        return;
    }
    if (l.refused != 0 and now -| l.refused < again_after) return;
    switch (on) {
        inline .d3d12, .d3d11, .d3d10, .d3d9, .opengl, .vulkan => |handles, api| {
            const with: With = .{ .a = l.a, .size = pixels, .chain = chain };
            if (l.copyOn(@field(std.meta.Tag(Made), @tagName(api)), handles, with, look, now)) |_| l.refused = 0 else |err| {
                l.letGo();
                // A lost device is reset or replaced by the game
                if (err == error.DeviceLost) return;
                l.refused = now;
                l.failed(if (err == error.TooLate) .late else .sharing);
            }
        },
        else => l.failed(.api),
    }
}

/// What only Vulkan needs besides its handles.
pub const With = struct { a: std.mem.Allocator, size: [2]u32, chain: root.Chain };

fn copyOn(l: *Live, comptime api: std.meta.Tag(Made), handles: anytype, with: With, look: Look, now: u64) (root.Error || error{TooLate})!void {
    const Shared = @FieldType(Made, @tagName(api));
    const back = if (api == .vulkan) try Shared.Back.of(handles, with) else try Shared.Back.of(handles);
    defer back.release();
    if (l.made) |*made| if (made.* != api) l.letGo() else {
        const m = &@field(made, @tagName(api));
        if (!m.fits(&back)) {
            l.forget();
            if (!@hasDecl(Shared, "refit") or !try m.refit(&back)) l.letGo();
        }
    };
    if (l.made == null) l.made = @unionInit(Made, @tagName(api), try .init(&back));
    const m = &@field(l.made.?, @tagName(api));
    l.offer(m, try m.arrived());
    // Only the newest is ever taken, so free ones stay free
    const copied = try m.copy(&back, .{ .number = l.count + 1, .at = now, .look = look }, l.inUse());
    if (copied) l.count += 1;
    l.offer(m, try m.arrived());
    const took = os.time.nanos() -| now;
    l.lock.lock();
    defer l.lock.unlock();
    const s = &l.stats;
    // A drawer's to say it can open it
    if (s.problem) |p| if (p != .other_gpu) {
        s.problem = null;
    };
    s.gpu = m.took() orelse s.gpu;
    if (copied) {
        s.copied += 1;
        s.cpu = took;
    } else s.missed += 1;
}

fn offer(l: *Live, m: anytype, arrived: ?Arrived) void {
    const one = arrived orelse return;
    l.lock.lock();
    defer l.lock.unlock();
    l.newest = .{ .given = m.given(), .place = one.place, .width = @intCast(m.desc.Width), .height = m.desc.Height, .sent = one.sent };
}

fn inUse(l: *Live) [most]bool {
    l.lock.lock();
    defer l.lock.unlock();
    var out: [most]bool = undefined;
    for (&out, l.reading) |*o, n| o.* = n != 0;
    return out;
}

/// Frees what's on the game's device, when that goes or nobody is drawing it. Windows keep their last frame.
pub fn letGo(l: *Live) void {
    if (l.made == null) return;
    l.forget();
    switch (l.made.?) {
        inline else => |*m| m.deinit(),
    }
    l.made = null;
}

/// Call before the game's device is resized. A D3D9 reset fails if any of it is left.
pub fn resizing(l: *Live) void {
    if (l.made) |m| if (m == .d3d9) l.letGo();
}

/// Drops the newest frame, before freeing the shared textures.
fn forget(l: *Live) void {
    l.lock.lock();
    defer l.lock.unlock();
    l.newest = null;
    l.reading = @splat(0);
}

// Tests

const testing = std.testing;
const Game = @import("lib_devices").Game;

test "a game's frames, as they're asked for, on a device of ours, and there once the game's is gone" {
    var game = try Game.create(.d3d11);
    defer game.destroy();
    const device: d3d11.Device = try .create();
    defer device.release();
    var drawer: d3d11.Drawer = try .init(device);
    defer drawer.deinit();
    const l: *Live = try .create(testing.allocator);
    defer l.release();
    defer l.letGo();
    var follower: d3d11.Follower = .{};
    defer follower.deinit();

    try game.paint(.{ 1, 0, 0, 1 });
    copyOf(l, &game, .{});
    try testing.expectEqual(null, l.current());
    try testing.expectEqual(0, newestIn(&drawer, &follower, l));
    // Clear ones are drawn solid
    const Case = struct { [4]f32, Look, [3]f32 };
    const hdr: Look = .{ .output = .hdr10, .white = 80 };
    const all = [_]Case{
        .{ .{ 1, 0, 0, 0 }, .{}, .{ 1, 0, 0 } },
        .{ .{ 0, 1, 0, 1 }, .{}, .{ 0, 1, 0 } },
        .{ .{ 0, 0, 1, 0.5 }, .{}, .{ 0, 0, 1 } },
        .{ .{ 0.25, 0.5, 0.75, 1 }, .{}, .{ 0.25, 0.5, 0.75 } },
        // PQ for 20 nits, a quarter of white, then white, which is darkened like anything brighter
        .{ .{ 0.3567, 0.3567, 0.3567, 1 }, hdr, .{ 0.537, 0.537, 0.537 } },
        .{ .{ 0.4857, 0.4857, 0.4857, 1 }, hdr, .{ 0.954, 0.954, 0.954 } },
    };
    for (all, 1..) |case, i| {
        const color, const look, const want = case;
        l.ask();
        try game.paint(color);
        copyOf(l, &game, look);
        try game.present();
        try testing.expectEqual(i, l.current().?.sent.number);
        try testing.expect(newestIn(&drawer, &follower, l) != 0);
        // As small as one of its levels
        const got = try followed(&drawer, &follower, l);
        for ([4]f32{ want[2], want[1], want[0], 1 }, got) |w, g| try testing.expectApproxEqAbs(w * 255, @as(f32, @floatFromInt(g)), 3);
    }
    const s = l.figures();
    try testing.expectEqual(all.len, s.copied);
    try testing.expectEqual(0, s.missed);
    try testing.expectEqual(null, s.problem);

    // The game's device is gone, but what was drawn stays
    l.letGo();
    try testing.expectEqual(null, l.current());
    try testing.expect(newestIn(&drawer, &follower, l) != 0);
}

test "a taken frame's the one drawn, however many come after it" {
    for ([_]Game.Api{ .d3d11, .d3d12, .d3d10, .d3d9 }) |api| {
        var game = try Game.create(api);
        defer game.destroy();
        const device: d3d11.Device = try .create();
        defer device.release();
        var drawer: d3d11.Drawer = try .init(device);
        defer drawer.deinit();
        const l: *Live = try .create(testing.allocator);
        defer l.release();
        defer l.letGo();
        var follower: d3d11.Follower = .{};
        defer follower.deinit();
        const until = os.time.nanos() + 5 * std.time.ns_per_s;
        const paint = struct {
            fn one(to: *Live, g: *Game, color: [4]f32) !void {
                to.ask();
                try g.paint(color);
                copyOf(to, g, .{});
                try g.present();
                os.thread.sleepMs(1);
            }
        }.one;
        while (l.current() == null) {
            try testing.expect(os.time.nanos() < until);
            try paint(l, &game, .{ 1, 0, 0, 1 });
        }
        const taken = l.take().?;
        while (l.current().?.sent.number < taken.sent.number + 2 * most) {
            try testing.expect(os.time.nanos() < until);
            try paint(l, &game, .{ 0, 1, 0, 1 });
        }
        try testing.expect(l.takeAgain(&taken));
        l.giveBack(&taken);
        const got = try drawnOf(&drawer, drawer.follow(&follower, l, taken));
        l.giveBack(&taken);
        try testing.expectEqual(@as([most]u32, @splat(0)), l.reading);
        for ([4]f32{ 0, 0, 1, 1 }, got) |w, g| try testing.expectApproxEqAbs(w * 255, @as(f32, @floatFromInt(g)), 3);
    }
}

test "a D3D9 game's, whether or not its device is an Ex, let go before a reset" {
    const device: d3d11.Device = try .create();
    defer device.release();
    var drawer: d3d11.Drawer = try .init(device);
    defer drawer.deinit();
    for ([_]bool{ false, true }) |ex| {
        var game: Game = .{ .on = .{ .d3d9 = try .create(.{ .ex = ex }) } };
        defer game.destroy();
        const l: *Live = try .create(testing.allocator);
        defer l.release();
        defer l.letGo();
        var follower: d3d11.Follower = .{};
        defer follower.deinit();
        for ([_][4]f32{ .{ 1, 0, 0, 0 }, .{ 0.25, 0.5, 0.75, 1 } }, [_]bool{ false, true }) |color, resets| {
            if (resets) {
                // A reset fails with any of ours left
                l.letGo();
                try testing.expect(game.on.d3d9.reset(128, 96));
            }
            const number = l.count;
            const until = os.time.nanos() + 5 * std.time.ns_per_s;
            while (if (l.current()) |n| n.sent.number <= number else true) {
                try testing.expect(os.time.nanos() < until);
                l.ask();
                try game.paint(color);
                copyOf(l, &game, .{});
                try testing.expectEqual(null, l.figures().problem);
                try testing.expect(game.on.d3d9.present());
                os.thread.sleepMs(1);
            }
            try testing.expect(newestIn(&drawer, &follower, l) != 0);
            // Nothing's left being read
            try testing.expectEqual(@as([most]u32, @splat(0)), l.reading);
            try testing.expectEqual(@as(u32, if (resets) 128 else 64), l.current().?.width);
            const got = try followed(&drawer, &follower, l);
            for ([4]f32{ color[2], color[1], color[0], 1 }, got) |w, g| try testing.expectApproxEqAbs(w * 255, @as(f32, @floatFromInt(g)), 2);
        }
    }
}

fn newestIn(drawer: *d3d11.Drawer, f: *d3d11.Follower, l: *Live) root.Texture {
    const n = l.take();
    defer if (n) |*x| l.giveBack(x);
    return drawer.follow(f, l, n);
}

/// The middle of the newest, BGRA.
fn followed(drawer: *d3d11.Drawer, f: *d3d11.Follower, l: *Live) ![4]u8 {
    return drawnOf(drawer, newestIn(drawer, f, l));
}

/// The middle of `texture`, BGRA.
fn drawnOf(drawer: *d3d11.Drawer, texture: root.Texture) ![4]u8 {
    var picture: d3d11.Picture = try .init(drawer.on, 4, 4);
    defer picture.deinit();
    const corner = 0xFFFFFFFF;
    const square = [_]root.Vertex{ .{ .x = 0, .y = 0, .u = 0, .v = 0, .color = corner }, .{ .x = 4, .y = 0, .u = 1, .v = 0, .color = corner }, .{ .x = 4, .y = 4, .u = 1, .v = 1, .color = corner }, .{ .x = 0, .y = 4, .u = 0, .v = 1, .color = corner } };
    const list: root.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 4, 4 }, .texture = texture, .first = 0, .count = 6, .vertex = 0 }} };
    drawer.clear(picture.target, .{ 0, 0, 0, 0 });
    try drawer.draw(picture.target, .{ .lists = &.{list}, .width = 4, .height = 4 });
    const got = try picture.read(testing.allocator);
    defer testing.allocator.free(got);
    return got[20..24].*;
}

test "a D3D10 game's" {
    try sharesOn(.d3d10);
}

test "a D3D12 game's" {
    try sharesOn(.d3d12);
}

test "an OpenGL game's" {
    {
        const c: @import("lib_devices").opengl.Context = try .create();
        defer c.destroy();
        if (!opengl.Shared.available()) return error.SkipZigTest;
    }
    try sharesOn(.opengl);
}

test "an OpenGL game's, another size, on the same device" {
    var game = try Game.create(.opengl);
    defer game.destroy();
    const c = game.on.opengl;
    if (!opengl.Shared.available()) return error.SkipZigTest;
    const l: *Live = try .create(testing.allocator);
    defer l.release();
    defer l.letGo();
    const window = @import("lib_window");
    var device: ?*anyopaque = null;
    for ([_]u32{ 300, 400 }) |width| {
        try testing.expect(window.setSize(c.window, .{ .width = width, .height = 200 }));
        l.resizing();
        l.ask();
        try c.paint(.{ 0, 1, 0, 1 });
        copyOf(l, &game, .{});
        try testing.expectEqual(null, l.figures().problem);
        try testing.expectEqual(window.clientSize(c.window).width, l.current().?.width);
        const on: *anyopaque = l.made.?.opengl.on.device;
        if (device) |d| try testing.expectEqual(d, on);
        device = on;
        // The game's is current again
        try testing.expectEqual(c.context, @import("lib_devices").opengl.wgl("wglGetCurrentContext").?());
    }
}

fn sharesOn(api: Game.Api) !void {
    var game = try Game.create(api);
    defer game.destroy();
    const device: d3d11.Device = try .create();
    defer device.release();
    var drawer: d3d11.Drawer = try .init(device);
    defer drawer.deinit();
    const l: *Live = try .create(testing.allocator);
    defer l.release();
    defer l.letGo();
    var follower: d3d11.Follower = .{};
    defer follower.deinit();
    for ([_][4]f32{ .{ 1, 0, 0, 0 }, .{ 0.25, 0.5, 0.75, 1 } }) |color| {
        const number = l.count;
        const until = os.time.nanos() + 5 * std.time.ns_per_s;
        while (if (l.current()) |n| n.sent.number <= number else true) {
            try testing.expect(os.time.nanos() < until);
            l.ask();
            try game.paint(color);
            copyOf(l, &game, .{});
            try testing.expectEqual(null, l.figures().problem);
            try game.present();
            os.thread.sleepMs(1);
        }
        const got = try followed(&drawer, &follower, l);
        for ([4]f32{ color[2], color[1], color[0], 1 }, got) |w, g| try testing.expectApproxEqAbs(w * 255, @as(f32, @floatFromInt(g)), 2);
    }
}

test "a Vulkan game's, unless its device was made unable to" {
    const devices = @import("lib_devices").vulkan;
    {
        var game = devices.Game.createWith(devices.Game.srgb, &devices.sharing) catch return error.SkipZigTest;
        game.destroy();
    }
    try sharesOn(.vulkan);
    var game: Game = .{ .on = .{ .vulkan = try .createWith(devices.Game.srgb, &.{}) } };
    defer game.destroy();
    const l: *Live = try .create(testing.allocator);
    defer l.release();
    defer l.letGo();
    l.ask();
    try game.paint(.{ 1, 0, 0, 1 });
    copyOf(l, &game, .{});
    try testing.expectEqual(.late, l.figures().problem.?);
    try game.present();
}

/// The color it's cleared to.
fn copyOf(l: *Live, game: *Game, look: Look) void {
    const pixels = @import("lib_window").clientSize(game.handle());
    l.copy(game.handles(), .{ pixels.width, pixels.height }, .{ .ctx = game, .pass = Game.pass }, look);
}
