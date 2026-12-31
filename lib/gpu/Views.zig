//! Pictures of the game's textures, steps and frames, and of images, for our own windows. The game's device only copies into `Shared`, ours do the rest. Reference counted. Any thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const root = @import("root.zig");
const Shared = @import("Shared.zig");
const Cube = @import("Cube.zig");
const dxgi = @import("dxgi.zig");

const Views = @This();
const log = std.log.scoped(.graphics);

/// How long one stays fresh after it was last drawn, in nanoseconds.
const wanted_for = 250 * std.time.ns_per_ms;
const there_for = 3 * std.time.ns_per_s;

/// How often a small one is copied again, and what failed is tried again.
const fresh_for = 500 * std.time.ns_per_ms;
const again_after = std.time.ns_per_s;

/// How long the game's thread gives them each frame. One's always copied.
const most_time = std.time.ns_per_ms;

/// How many of a view's copies the GPU can be at.
const most_coming = 3;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),
reader: root.d3d11.Viewer.Reader = .{},

/// For what follows, and what it says is under it in a `View`.
lock: os.sync.Mutex = .{},
all: std.ArrayList(*View) = .empty,

/// Being given to the GPU now. The game's thread's.
sending: std.ArrayList(*Shared) = .empty,

/// Of the finished frames.
stats: Stats = .{},

pub const Stats = struct {
    copied: u64 = 0,
    missed: u64 = 0,

    /// In nanoseconds.
    cpu: u64 = 0,
};

/// How to show one.
pub const Look = struct {
    level: u32 = 0,

    /// A single one is grey, and it's solid without alpha.
    channels: [4]bool = .{ true, true, true, false },

    /// In stops.
    exposure: f32 = 0,

    flip: bool = false,

    /// From its least as black to its most as white. Small depths and whole numbers always are.
    stretch: bool = false,

    /// Cuts off what's brighter than white, not tone mapped.
    clip: bool = false,
};

/// What one is of, as the game's side knows them.
pub const Source = union(enum) {
    /// One of the game's textures. Its last layer if it has fewer.
    texture: struct { handle: u64, layer: u32 = 0 },

    /// What a taken frame's step left.
    copy: struct { of: u32, number: u32 },

    /// The finished frame, without our UI. Every one.
    frame,

    /// `Pixels`, which are always there.
    image,

    pub fn format(s: Source, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (s) {
            .texture => |t| if (t.layer == 0) try w.print("texture 0x{x}", .{t.handle}) else try w.print("layer {d} of texture 0x{x}", .{ t.layer, t.handle }),
            .copy => |c| try w.print("step's copy 0x{x}", .{c.number}),
            .frame => try w.writeAll("the frame"),
            .image => try w.writeAll("an image"),
        }
    }
};

/// What's in one, by channel, and the pixel that was last read. Null till it's known.
pub const Told = struct {
    range: ?Range = null,
    pixel: ?struct { at: [2]u32, is: [4]f32 } = null,

    pub const Range = struct { least: [4]f32, most: [4]f32 };
};

/// One to draw, as `look` says.
pub const Shown = struct {
    of: *View,
    look: Look = .{},

    /// Which copy, if what's drawn over it has to be of the same. The newest otherwise.
    copy: ?*Shared = null,

    /// `Wraith.Ui.Picture`'s, which is only ever lent.
    pub fn drop(_: *Shown) void {}

    pub fn size(s: *const Shown) math.Vec2f {
        return if (s.copy) |x| vec(x.of.size) else s.of.size();
    }
};

/// A whole cube to draw, from its sides in order.
pub const ShownCube = struct {
    sides: [6]*View,
    look: Look = .{},
    how: Cube = .{},

    /// Shows each pixel.
    sharp: bool = false,

    /// As `Shown`'s.
    pub fn drop(_: *ShownCube) void {}

    /// It's as big as it's drawn, so this is only whether it's there.
    pub fn size(s: *const ShownCube) math.Vec2f {
        var out: math.Vec2f = .zero;
        for (s.sides) |x| {
            out = x.size();
            if (out.x == 0) return .zero;
        }
        return out;
    }
};

/// An image in memory, the biggest level first without gaps.
pub const Pixels = struct {
    size: [2]u32,
    levels: u32,
    bytes: []const u8,

    /// What `bytes` are, and what it was before that.
    format: root.Format,
    was: root.Format,

    /// Its last row is first.
    is_up: bool = false,

    frame: Shared.Frame = .{},

    /// Told once `bytes` aren't used.
    held: View.Dropped,
};

fn vec(size: [2]u32) math.Vec2f {
    return .{ .x = @floatFromInt(size[0]), .y = @floatFromInt(size[1]) };
}

/// Reference counted.
pub const View = struct {
    /// Whoever has it, and `of` until it's the last.
    refs: os.atomic.RefCount(u32) = .init(2),
    of: *Views,
    source: Source,

    /// The longest its picture is, in pixels, or 0 for a whole level.
    side: u32,

    /// Which that is.
    level: os.atomic.Value(u32) = .init(0),

    /// When what draws it last did, in nanoseconds, 0 for never.
    asked: os.atomic.Value(u64) = .init(0),

    /// It isn't copied any more, as its texture is about to go.
    is_frozen: os.atomic.Value(bool) = .init(false),

    /// An image's levels, and who has their bytes.
    image: []*Shared = &.{},

    held: ?Dropped = null,

    // Under the lock

    there: ?*Shared = null,

    /// The oldest first.
    coming: std.ArrayList(*Shared) = .empty,

    /// When it was last copied on the game's device, or that failed, and as which version.
    copied: u64 = 0,
    version: ?Version = null,
    copied_level: u32 = 0,

    /// Why it isn't there.
    failure: ?Failure = null,

    /// Whether ours couldn't open it.
    is_foreign: bool = false,

    /// By what draws it.
    told: Told = .{},

    asking: Asks = .{},

    /// Whoever holds the plugin's calls this once in place of `release`.
    dropped: ?Dropped = null,

    pub const Dropped = struct { ctx: *anyopaque, func: *const fn (*anyopaque) void };

    /// What to read of it: its ranges, and a pixel.
    pub const Asks = struct { range: bool = false, at: ?[2]u32 = null };

    pub fn asks(x: *const View) Asks {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.asking;
    }

    /// What's known of its ranges, or its pixel `at`, and asks for that from here on.
    pub fn getTold(x: *View, what: union(enum) { range, at: [2]u32 }) Told {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        switch (what) {
            .range => x.asking.range = true,
            .at => |at| x.asking.at = at,
        }
        return x.told;
    }

    pub fn tell(x: *View, what: Told) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.told = what;
    }

    /// It can't be opened on our device.
    pub fn failedHere(x: *View, err: anyerror, shape: *const Shared.Shape) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (!x.is_foreign) log.warn("can't open {f} here, {d}x{d} {t}: {t}", .{ x.source, shape.size[0], shape.size[1], shape.format, err });
        x.is_foreign = true;
    }

    /// Why it isn't there.
    pub fn why(x: *const View) ?(Failure || error{OtherGpu}) {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return if (x.is_foreign) error.OtherGpu else x.failure;
    }

    pub fn drop(x: *View) void {
        if (x.dropped) |d| d.func(d.ctx) else x.release();
    }

    pub fn retain(x: *View) void {
        x.refs.retain();
    }

    pub fn release(x: *View) void {
        const of = x.of;
        if (!x.refs.release()) return;
        x.letGo();
        for (x.image) |s| {
            // One of ours may still have it
            s.forget();
            s.release();
        }
        of.a.free(x.image);
        if (x.held) |h| h.func(h.ctx);
        x.coming.deinit(of.a);
        of.a.destroy(x);
        of.release();
    }

    /// Of what's from the game's device.
    fn letGo(x: *View) void {
        if (x.there) |s| s.release();
        x.there = null;
        for (x.coming.items) |s| s.release();
        x.coming.clearRetainingCapacity();
    }

    /// Zero until it's there, which this asks for.
    pub fn size(x: *View) math.Vec2f {
        const s = x.take() orelse {
            x.ask();
            return .zero;
        };
        defer s.release();
        const of = s.of.size;
        return vec(if (x.side == 0) of else root.fitted(of[0], of[1], x.side));
    }

    /// The newest there is, for its caller to `release`.
    pub fn take(x: *View) ?*Shared {
        if (x.source == .image) {
            const s = x.image[@min(x.level.load(.monotonic), x.image.len - 1)];
            s.retain();
            return s;
        }
        x.of.lock.lock();
        defer x.of.lock.unlock();
        x.arrive();
        const s = x.there orelse return null;
        s.retain();
        return s;
    }

    /// Has the newest that the GPU's done with be there. Under the lock.
    fn arrive(x: *View) void {
        while (x.coming.items.len != 0 and x.coming.items[0].hasArrived()) {
            if (x.there) |old| old.release();
            x.there = x.coming.orderedRemove(0);
        }
    }

    /// Call as it's drawn in one of our windows.
    pub fn ask(x: *View) void {
        x.asked.store(os.time.nanos(), .monotonic);
    }

    /// What's there stays while it's drawn.
    pub fn freeze(x: *View) void {
        x.is_frozen.store(true, .monotonic);
    }

    fn since(x: *const View, now: u64) u64 {
        const asked = x.asked.load(.monotonic);
        return if (asked == 0) std.math.maxInt(u64) else now -| asked;
    }

    fn isDue(x: *const View, now: u64) bool {
        if (x.since(now) > wanted_for or x.is_frozen.load(.monotonic)) return false;
        if (x.failure != null) return now -| x.copied > again_after;
        if (x.source == .frame) return true;
        if (x.source == .copy) return x.there == null and x.coming.items.len == 0;
        // Whole ones are as live as the frame
        if (x.side == 0 and x.there != null) return x.coming.items.len < most_coming;
        if (x.coming.items.len != 0) return false;
        return x.there == null or now -| x.copied > fresh_for;
    }

    fn part(x: *const View) Shared.Part {
        return .{ .level = if (x.side == 0) .{ .at = x.level.load(.monotonic) } else .{ .for_side = x.side }, .layer = if (x.source == .texture) x.source.texture.layer else 0 };
    }

    /// Logs each reason once, unless the game only freed it. Under the lock.
    fn fail(x: *View, now: u64, err: Failure, reason: ?root.Unsupported) void {
        x.copied = now;
        if (err != error.Gone and (x.failure == null or x.failure.? != err)) if (reason) |r| log.warn("can't show {f}: {f}", .{ x.source, r }) else log.warn("can't show {f}: {t}", .{ x.source, err });
        x.failure = err;
    }
};

pub fn create(a: std.mem.Allocator) error{OutOfMemory}!*Views {
    const p = try a.create(Views);
    p.* = .{ .a = a };
    return p;
}

pub fn retain(p: *Views) void {
    p.refs.retain();
}

/// The last is after `forget`.
pub fn release(p: *Views) void {
    if (!p.refs.release()) return;
    std.debug.assert(p.all.items.len == 0);
    p.reader.deinit();
    p.all.deinit(p.a);
    p.sending.deinit(p.a);
    p.a.destroy(p);
}

/// Of `source`, no longer than `side` pixels, or a whole level for 0. The frame's is the same one for all.
pub fn view(p: *Views, source: Source, side: u32) error{OutOfMemory}!*View {
    if (source == .frame) {
        p.lock.lock();
        defer p.lock.unlock();
        for (p.all.items) |x| if (x.source == .frame and x.side == side) {
            x.retain();
            return x;
        };
    }
    const x = try p.a.create(View);
    errdefer p.a.destroy(x);
    x.* = .{ .of = p, .source = source, .side = side };
    p.lock.lock();
    defer p.lock.unlock();
    try p.all.append(p.a, x);
    p.retain();
    return x;
}

/// Whether D3D11 has it, for `image`.
pub fn canShow(format: root.Format) bool {
    return dxgi.Seen.of(root.toDxgi(format) orelse return false) != null;
}

/// Of an image, which holds `pixels` if it's made. `Unsupported` for a format D3D11 doesn't have.
pub fn image(p: *Views, pixels: Pixels) error{ OutOfMemory, Unsupported }!*View {
    const as = root.toDxgi(pixels.format) orelse return error.Unsupported;
    const seen = dxgi.Seen.of(as) orelse return error.Unsupported;
    const all = try p.a.alloc(*Shared, pixels.levels);
    errdefer p.a.free(all);
    var made: usize = 0;
    errdefer for (all[0..made]) |s| s.release();
    var at: usize = 0;
    for (all, 0..) |*to, i| {
        var of: Shared.Of = try .init(as, pixels.size, pixels.levels, @intCast(i));
        of.format = pixels.was;
        of.frame = pixels.frame;
        of.is_up = pixels.is_up;
        const size: @import("texzel").core.Dimensions = .{ .width = of.size[0], .height = of.size[1] };
        to.* = try .lent(p.a, of.shape(seen.copy, 1), of, .{ .bytes = pixels.bytes[at..].ptr, .row = @intCast(pixels.format.pitch(size).row) });
        made += 1;
        at += pixels.format.imageSize(size);
    }
    const x = try p.a.create(View);
    x.* = .{ .refs = .init(1), .of = p, .source = .image, .side = 0, .image = all, .held = pixels.held };
    p.retain();
    return x;
}

/// Lets go of every one, before the last `release`.
pub fn forget(p: *Views) void {
    while (true) {
        const x = x: {
            p.lock.lock();
            defer p.lock.unlock();
            break :x p.all.pop() orelse return;
        };
        x.release();
    }
}

/// The exact bytes of `x`, allocated with `a`. Waits for the GPU.
pub fn read(p: *Views, a: std.mem.Allocator, x: *Shared) root.Error!root.Read {
    return p.reader.read(p.a, a, x);
}

pub fn figures(p: *Views) Stats {
    p.lock.lock();
    defer p.lock.unlock();
    return p.stats;
}

/// Whether any of the game's textures is being shown.
pub fn isShowing(p: *Views) bool {
    const now = os.time.nanos();
    p.lock.lock();
    defer p.lock.unlock();
    return for (p.all.items) |x| {
        if (x.source == .texture and x.since(now) <= wanted_for) break true;
    } else false;
}

// On the thread the game draws on

/// What a texture has in it. Null where a write could be missed.
pub const Version = struct { number: u64 = 0, writes: u32 = 0, heard: u32 = 0 };

/// `Gone` is one the game has freed.
const Failure = root.Error || error{Gone};

/// One of the game's textures, and whether it draws into it. `frame` is for one with a camera's picture, and `holder` is the holder's own.
pub const Held = struct { what: root.Texture, version: ?Version, is_target: bool = false, is_up: bool = false, frame: ?Shared.Frame = null, holder: usize = 0 };

/// Shows those that are done, and copies those that are due, once a frame before our UI is drawn on it.
/// Nothing of the game's is submitted between `game.enter()` and `game.leave()`, and `game.hold` can give `error.NotYet` or `error.Gone`.
pub fn step(p: *Views, game: anytype) void {
    p.tidy();
    const now = os.time.nanos();
    if (!p.isAnyDue(now)) return;
    const device: root.Device = game.device() catch |err| return p.failAll(now, err);
    p.copyDue(device, game, now) catch |err| p.failAll(now, err);
}

fn isAnyDue(p: *Views, now: u64) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return for (p.all.items) |x| {
        if (x.isDue(now)) break true;
    } else false;
}

fn failAll(p: *Views, now: u64, err: root.Error) void {
    // The game resets or replaces it
    if (err == error.DeviceLost) return;
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |x| if (x.isDue(now)) x.fail(now, err, null);
}

fn copyDue(p: *Views, device: root.Device, game: anytype, now: u64) root.Error!void {
    game.enter();
    defer game.leave();
    p.lock.lock();
    defer p.lock.unlock();
    defer p.sending.clearRetainingCapacity();
    const result = p.copyEach(device, game, now);
    // Those before one that failed too
    if (p.sending.items.len != 0) {
        const at = try device.send(game.waits());
        for (p.sending.items) |s| device.sent(s, at);
    }
    return result;
}

fn copyEach(p: *Views, device: root.Device, game: anytype, now: u64) root.Error!void {
    // Those there's nothing of yet first
    for ([_]bool{ true, false }) |is_new| for (p.all.items) |x| {
        if ((x.there == null) != is_new or !x.isDue(now)) continue;
        var why: root.Unsupported = .empty;
        p.copyOne(device, game, x, now, &why) catch |err| {
            if (err == error.DeviceLost) return error.DeviceLost;
            x.fail(now, err, if (err == error.Unsupported) why else null);
            continue;
        };
        if (os.time.nanos() -| now > most_time) return;
    };
}

fn copyOne(p: *Views, device: root.Device, game: anytype, x: *View, now: u64, why: *root.Unsupported) Failure!void {
    try x.coming.ensureUnusedCapacity(p.a, 1);
    try p.sending.ensureUnusedCapacity(p.a, 1);
    const s = one: switch (x.source) {
        .copy => |c| {
            if (x.side == 0) if (game.liveOf(c.of, c.number)) |handle| if (whole(device, game, handle, why)) |s| break :one s;
            x.coming.appendAssumeCapacity(try game.saved(c.of, c.number, why));
            x.copied = now;
            x.failure = null;
            return;
        },
        .frame => frame: {
            if (x.coming.items.len == most_coming) {
                p.stats.missed += 1;
                return;
            }
            const s = try game.frame(device, why);
            p.stats.copied += 1;
            p.stats.cpu = os.time.nanos() -| now;
            break :frame s;
        },
        // They aren't in `all`
        .image => unreachable,
        .texture => |t| texture: {
            const held: Held = game.hold(t.handle) catch |err| {
                if (err != error.Gone) return;
                // A camera's picture goes on in another texture
                if (x.there) |s| if (s.of.frame != null) return x.freeze();
                return error.Gone;
            };
            defer game.drop(held);
            const level = x.level.load(.monotonic);
            if (x.there != null and level == x.copied_level and !held.is_target and held.version != null and std.meta.eql(held.version, x.version)) {
                x.copied = now;
                return;
            }
            const s = try device.share(held.what, x.part(), why);
            if (held.is_up) s.of.is_up = true;
            s.of.frame = held.frame;
            x.version = held.version;
            x.copied_level = level;
            break :texture s;
        },
    };
    x.coming.appendAssumeCapacity(s);
    p.sending.appendAssumeCapacity(s);
    x.copied = now;
    x.failure = null;
}

/// All of one of the game's textures. Null if that can't be had, or shown.
fn whole(device: root.Device, game: anytype, handle: u64, why: *root.Unsupported) ?*Shared {
    const held: Held = game.hold(handle) catch return null;
    defer game.drop(held);
    const s = device.share(held.what, .{}, why) catch return null;
    if (held.is_up) s.of.is_up = true;
    if (@max(s.of.size[0], s.of.size[1]) <= root.d3d11.Viewer.most_side) return s;
    s.release();
    return null;
}

/// Shows those that are there, and lets go of those no one has or looks at.
fn tidy(p: *Views) void {
    const now = os.time.nanos();
    var i: usize = 0;
    p.lock.lock();
    defer p.lock.unlock();
    while (i < p.all.items.len) {
        const x = p.all.items[i];
        if (x.refs.holders() == 1) {
            _ = p.all.swapRemove(i);
            // It lets go of this, which its caller has too
            x.release();
            continue;
        }
        i += 1;
        x.arrive();
        if (x.since(now) > there_for) x.letGo();
    }
}

/// Before the game's device goes. Windows keep what they've drawn.
pub fn letGo(p: *Views) void {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |x| {
        x.letGo();
        x.version = null;
    }
}
