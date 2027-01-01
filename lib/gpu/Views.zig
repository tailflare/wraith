//! Pictures of the game's textures, steps and frames, and of images, for our own windows. The game's device only copies into `Shared`, and ours does the rest. Reference counted. Any thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const root = @import("root.zig");
const Shared = @import("Shared.zig");
const Cube = @import("Cube.zig");
const dxgi = @import("dxgi.zig");

const Views = @This();
const log = std.log.scoped(.graphics);

/// How long a view keeps updating after it was last drawn, in nanoseconds.
const wanted_for = 250 * std.time.ns_per_ms;
const there_for = 3 * std.time.ns_per_s;

/// How often a small view is copied, and a failed one retried.
const fresh_for = 500 * std.time.ns_per_ms;
const again_after = std.time.ns_per_s;

/// The game thread's time for copies each frame. One is always made.
const most_time = std.time.ns_per_ms;

/// Copies of a view in flight.
const most_coming = 3;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),
reader: root.d3d11.Viewer.Reader = .{},

/// Guards the fields below, and the ones `View` says.
lock: os.sync.Mutex = .{},
all: std.ArrayList(*View) = .empty,

/// Being given to the GPU now. Only on the game's thread.
sending: std.ArrayList(*Shared) = .empty,

stats: Stats = .{},

pub const Stats = struct {
    copied: u64 = 0,
    missed: u64 = 0,

    /// In nanoseconds.
    cpu: u64 = 0,
};

pub const Look = struct {
    level: u32 = 0,

    /// One channel alone shows as grey. Without alpha it's opaque.
    channels: [4]bool = .{ true, true, true, false },

    /// In stops.
    exposure: f32 = 0,

    flip: bool = false,

    /// From its lowest as black to its highest as white. Always on for small depths and whole numbers.
    stretch: bool = false,

    /// Cuts off anything brighter than white, without tone mapping.
    clip: bool = false,
};

/// What a view is of, as the game's side knows it.
pub const Source = union(enum) {
    /// Its last layer if it has fewer.
    texture: struct { handle: u64, layer: u32 = 0 },

    /// What a step of a captured frame left.
    copy: struct { of: u32, number: u32 },

    /// The finished frame, without our UI. Copied every frame.
    frame,

    /// `Pixels`, which are always ready.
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

/// Each channel's range, and the last pixel read. Null until known.
pub const Told = struct {
    range: ?Range = null,
    pixel: ?struct { at: [2]u32, is: [4]f32 } = null,

    pub const Range = struct { least: [4]f32, most: [4]f32 };
};

pub const Shown = struct {
    of: *View,
    look: Look = .{},

    /// If something drawn over it has to match. Null for the newest.
    copy: ?*Shared = null,

    /// For `Wraith.Ui.Picture`, which is only ever lent this.
    pub fn drop(_: *Shown) void {}

    pub fn size(s: *const Shown) math.Vec2f {
        return if (s.copy) |x| vec(x.of.size) else s.of.size();
    }
};

/// A cube made from its sides, in order.
pub const ShownCube = struct {
    sides: [6]*View,
    look: Look = .{},
    how: Cube = .{},

    sharp: bool = false,

    pub fn drop(_: *ShownCube) void {}

    /// It's made as big as it's drawn, so this only says if it's ready.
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

    /// Of `bytes`, and before they were converted.
    format: root.Format,
    was: root.Format,

    /// Rows go from the bottom up.
    is_up: bool = false,

    frame: Shared.Frame = .{},

    /// Called once `bytes` aren't used.
    held: View.Dropped,
};

fn vec(size: [2]u32) math.Vec2f {
    return .{ .x = @floatFromInt(size[0]), .y = @floatFromInt(size[1]) };
}

/// Reference counted.
pub const View = struct {
    /// One for its holder, and one for `of` until it's the last.
    refs: os.atomic.RefCount(u32) = .init(2),
    of: *Views,
    source: Source,

    /// The longest side in pixels, or 0 for a whole level.
    side: u32,

    /// For a whole level.
    level: os.atomic.Value(u32) = .init(0),

    /// When it was last drawn, in nanoseconds. 0 for never.
    asked: os.atomic.Value(u64) = .init(0),

    /// Not copied any more, as its texture is about to go.
    is_frozen: os.atomic.Value(bool) = .init(false),

    /// An image's levels, and who has their bytes.
    image: []*Shared = &.{},

    held: ?Dropped = null,

    // Guarded by `of.lock`

    there: ?*Shared = null,

    /// Oldest first.
    coming: std.ArrayList(*Shared) = .empty,

    /// When it was last copied or that failed, and the version it had.
    copied: u64 = 0,
    version: ?Version = null,
    copied_level: u32 = 0,

    failure: ?Failure = null,

    /// Our device couldn't open it.
    is_foreign: bool = false,

    /// Set by whoever draws it.
    told: Told = .{},

    asking: Asks = .{},

    /// Called once when a plugin's holder drops it, instead of `release`.
    dropped: ?Dropped = null,

    pub const Dropped = struct { ctx: *anyopaque, func: *const fn (*anyopaque) void };

    pub const Asks = struct { range: bool = false, at: ?[2]u32 = null };

    pub fn asks(x: *const View) Asks {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        return x.asking;
    }

    /// Returns what's known, and asks for it from here on.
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

    /// Our device can't open it.
    pub fn failedHere(x: *View, err: anyerror, shape: *const Shared.Shape) void {
        x.of.lock.lock();
        defer x.of.lock.unlock();
        if (!x.is_foreign) log.warn("can't open {f} here, {d}x{d} {t}: {t}", .{ x.source, shape.size[0], shape.size[1], shape.format, err });
        x.is_foreign = true;
    }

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
            // Something of ours may still hold it
            s.forget();
            s.release();
        }
        of.a.free(x.image);
        if (x.held) |h| h.func(h.ctx);
        x.coming.deinit(of.a);
        of.a.destroy(x);
        of.release();
    }

    /// Drops what came from the game's device.
    fn letGo(x: *View) void {
        if (x.there) |s| s.release();
        x.there = null;
        for (x.coming.items) |s| s.release();
        x.coming.clearRetainingCapacity();
    }

    /// Zero until it's ready. Also asks for it.
    pub fn size(x: *View) math.Vec2f {
        const s = x.take() orelse {
            x.ask();
            return .zero;
        };
        defer s.release();
        const of = s.of.size;
        return vec(if (x.side == 0) of else root.fitted(of[0], of[1], x.side));
    }

    /// The newest copy. The caller releases it.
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

    /// Moves the newest finished copy into `there`. Under the lock.
    fn arrive(x: *View) void {
        while (x.coming.items.len != 0 and x.coming.items[0].hasArrived()) {
            if (x.there) |old| old.release();
            x.there = x.coming.orderedRemove(0);
        }
    }

    /// Call when it's drawn in one of our windows.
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
        // Whole levels update as often as the frame
        if (x.side == 0 and x.there != null) return x.coming.items.len < most_coming;
        if (x.coming.items.len != 0) return false;
        return x.there == null or now -| x.copied > fresh_for;
    }

    fn part(x: *const View) Shared.Part {
        return .{ .level = if (x.side == 0) .{ .at = x.level.load(.monotonic) } else .{ .for_side = x.side }, .layer = if (x.source == .texture) x.source.texture.layer else 0 };
    }

    /// Logs each reason once, unless the game only freed the texture. Under the lock.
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

/// Call `forget` before the last one.
pub fn release(p: *Views) void {
    if (!p.refs.release()) return;
    std.debug.assert(p.all.items.len == 0);
    p.reader.deinit();
    p.all.deinit(p.a);
    p.sending.deinit(p.a);
    p.a.destroy(p);
}

/// No longer than `side` pixels, or a whole level for 0. Everyone shares the frame's.
pub fn view(p: *Views, source: Source, side: u32) error{OutOfMemory}!*View {
    if (source == .frame) {
        p.lock.lock();
        defer p.lock.unlock();
        for (p.all.items) |x| if (x.source == .frame and x.side == side) {
            x.retain();
            return x;
        }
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

/// D3D11 has this format.
pub fn canShow(format: root.Format) bool {
    return dxgi.Seen.of(root.toDxgi(format) orelse return false) != null;
}

/// Takes over `pixels` on success. `Unsupported` if D3D11 doesn't have the format.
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

/// Drops every view. Call before the last `release`.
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

/// For any of the game's textures.
pub fn isShowing(p: *Views) bool {
    const now = os.time.nanos();
    p.lock.lock();
    defer p.lock.unlock();
    return for (p.all.items) |x| {
        if (x.source == .texture and x.since(now) <= wanted_for) break true;
    } else false;
}

// On the thread the game draws on

/// Of a texture's contents. Null where a write could be missed.
pub const Version = struct { number: u64 = 0, writes: u32 = 0, heard: u32 = 0 };

/// `Gone` means the game freed the texture.
const Failure = root.Error || error{Gone};

/// `is_target` if the game draws into it, `frame` if it has a camera's picture. `holder` is for the holder's use.
pub const Held = struct { what: root.Texture, version: ?Version, is_target: bool = false, is_up: bool = false, frame: ?Shared.Frame = null, holder: usize = 0 };

/// Shows finished copies and makes the ones that are due. Call once a frame, before our UI is drawn on it.
/// The game submits nothing between `game.enter()` and `game.leave()`. `game.hold` can give `error.NotYet` or `error.Gone`.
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
    // The game resets or replaces the device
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
    // Includes copies made before a failure
    if (p.sending.items.len != 0) {
        const at = try device.send(game.waits());
        for (p.sending.items) |s| device.sent(s, at);
    }
    return result;
}

fn copyEach(p: *Views, device: root.Device, game: anytype, now: u64) root.Error!void {
    // Views with nothing to show yet go first
    for ([_]bool{ true, false }) |is_new| for (p.all.items) |x| {
        if ((x.there == null) != is_new or !x.isDue(now)) continue;
        var why: root.Unsupported = .empty;
        p.copyOne(device, game, x, now, &why) catch |err| {
            if (err == error.DeviceLost) return error.DeviceLost;
            x.fail(now, err, if (err == error.Unsupported) why else null);
            continue;
        };
        if (os.time.nanos() -| now > most_time) return;
    }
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
        // Images aren't in `all`
        .image => unreachable,
        .texture => |t| texture: {
            const held: Held = game.hold(t.handle) catch |err| {
                if (err != error.Gone) return;
                // A camera's picture continues in another texture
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

fn whole(device: root.Device, game: anytype, handle: u64, why: *root.Unsupported) ?*Shared {
    const held: Held = game.hold(handle) catch return null;
    defer game.drop(held);
    const s = device.share(held.what, .{}, why) catch return null;
    if (held.is_up) s.of.is_up = true;
    if (@max(s.of.size[0], s.of.size[1]) <= root.d3d11.Viewer.most_side) return s;
    s.release();
    return null;
}

/// Takes finished copies, and drops views nobody holds and copies nobody looks at.
fn tidy(p: *Views) void {
    const now = os.time.nanos();
    var i: usize = 0;
    p.lock.lock();
    defer p.lock.unlock();
    while (i < p.all.items.len) {
        const x = p.all.items[i];
        if (x.refs.holders() == 1) {
            _ = p.all.swapRemove(i);
            // The caller still holds `p`
            x.release();
            continue;
        }
        i += 1;
        x.arrive();
        if (x.since(now) > there_for) x.letGo();
    }
}

/// Call before the game's device goes. Windows keep what they've drawn.
pub fn letGo(p: *Views) void {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |x| {
        x.letGo();
        x.version = null;
    }
}
