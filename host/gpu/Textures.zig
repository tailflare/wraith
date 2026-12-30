//! The textures a game has made, how it uses them, and what's shown in their place.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Notice = @import("Notice.zig").Notice;
const Replaced = @import("Replaced.zig");
const W = @import("wraith").Wraith;

const Textures = @This();

const Counter = os.atomic.Value(u32);
const IUnknown = os.sys.Win32.System.Com.IUnknown;

a: std.mem.Allocator,

/// Frames shown.
frame: Counter = .init(1),

/// For what follows. Shared is enough for counting.
lock: os.sync.RwLock = .{},

all: std.hash_map.Auto(u64, Texture) = .empty,

/// Of the last that was made.
last_number: u64 = 0,

/// Draws with each are counted.
tells_draws: os.atomic.Value(bool) = .init(false),

/// One with no references is being freed, as D3D12's are. D3D11's can still be bound.
is_counted: bool = false,

/// Draws say what's used, as nothing's bound by itself, as with D3D12.
by_draw: bool = false,

/// What's drawn into has its last row first, as with OpenGL.
draws_up: bool = false,

/// What's shown in place of them.
replaced: Replaced,

/// The game's device was made with us there.
saw_device: os.atomic.Value(bool) = .init(false),

/// Goes up as one's found to be one or another.
identified: Counter = .init(0),

/// Whether they're replaced by what they are, so each has to be seen as it's filled.
pub var matching: os.atomic.Value(bool) = .init(false);

/// The game's have their last row first, but for cubes.
pub var flipped: os.atomic.Value(bool) = .init(false);

/// How often something's used.
pub const Used = struct {
    times: Counter = .init(0),

    /// The frame, 0 for never.
    last: Counter = .init(0),

    /// This frame's, then the last one's.
    draws: Counter = .init(0),

    last_draws: Counter = .init(0),

    pub fn now(u: *Used, frame: u32) void {
        _ = u.times.fetchAdd(1, .monotonic);
        u.last.store(frame, .monotonic);
    }

    /// 0 for this frame and the one before, as this one may only have begun.
    pub fn idle(u: *const Used, frame: u32) ?u32 {
        const last = u.last.load(.monotonic);
        return if (last == 0) null else frame -| last -| 1;
    }

    pub fn endFrame(u: *Used) void {
        u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
    }

    /// Null if they aren't counted.
    pub fn drawn(u: *const Used, is_told: bool) ?u32 {
        return if (is_told and root.counting.load(.monotonic)) u.last_draws.load(.monotonic) else null;
    }
};

/// Its counts are here, not in `what`.
const Texture = struct {
    what: W.SeenTexture,
    used: Used = .{},
    writes: Counter,

    /// Another made at its address has another.
    number: u64,

    /// What tells when it's freed, of its recorder's.
    notice: ?*anyopaque = null,

    /// It can't be told when it's freed.
    unsure: bool = false,

    /// The frame it was made or last written in.
    changed: Counter,

    /// What it was with `id_writes`, null if it couldn't be read.
    id: ?W.TextureId = null,

    id_writes: ?u32 = null,

    /// It was read late enough that it's surely filled.
    is_sure: bool = false,
};

/// One in `in`, for `Noticed` to tell of.
pub const Listed = struct {
    in: *Textures,
    what: W.SeenTexture,

    pub fn placed(l: *Listed, by: *const Notice) void {
        l.in.made(l.what);
        l.in.watched(l.what.handle, @constCast(by));
    }

    pub fn gone(l: *Listed, by: *const Notice) void {
        l.in.freed(l.what.handle, by);
    }
};

pub fn init(a: std.mem.Allocator) Textures {
    return .{ .a = a, .replaced = .{ .a = a } };
}

pub fn deinit(x: *Textures) void {
    x.replaced.deinit();
    x.all.deinit(x.a);
}

/// The game's frame is over.
pub fn endFrame(x: *Textures) void {
    _ = x.frame.fetchAdd(1, .monotonic);
    if (!x.tells_draws.load(.monotonic) or !root.counting.load(.monotonic)) return;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.all.valueIterator();
    while (it.next()) |t| t.used.endFrame();
}

/// One draw had these bound. 0 is none, and one can be there twice.
pub fn drewWith(x: *Textures, bound: []const u64) void {
    if (!root.counting.load(.monotonic)) return;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const frame = x.frame.load(.monotonic);
    for (bound, 0..) |handle, i| {
        if (handle == 0 or std.mem.findScalar(u64, bound[0..i], handle) != null) continue;
        const t = x.all.getPtr(handle) orelse continue;
        _ = t.used.draws.fetchAdd(1, .monotonic);
        if (x.by_draw) t.used.now(frame);
    }
}

/// Replaces any with the same handle, which has been freed. `writes` is how often it's been written so far.
pub fn made(x: *Textures, what: W.SeenTexture) void {
    if (what.handle == 0) return;
    x.replaced.gone(what.handle);
    x.lock.lock();
    defer x.lock.unlock();
    x.all.put(x.a, what.handle, x.textureOf(what)) catch {};
}

/// Under `lock`.
fn textureOf(x: *Textures, what: W.SeenTexture) Texture {
    x.last_number += 1;
    return .{ .what = what, .writes = .init(what.writes), .number = x.last_number, .changed = .init(x.frame.load(.monotonic)) };
}

/// Which texture is at `handle`. 0 if that can't be replaced.
pub fn numberOf(x: *Textures, handle: u64) u64 {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return 0;
    return if (whether(t) == .yes) t.number else 0;
}

/// As `made`, for one that can be given its size again, which keeps its counts.
pub fn sized(x: *Textures, what: W.SeenTexture) void {
    if (what.handle == 0) return;
    x.lock.lock();
    defer x.lock.unlock();
    const entry = x.all.getOrPut(x.a, what.handle) catch return;
    if (entry.found_existing) {
        const is_target = entry.value_ptr.what.target;
        entry.value_ptr.what = what;
        if (is_target) entry.value_ptr.what.target = true;
        _ = entry.value_ptr.writes.fetchAdd(what.writes, .monotonic);
        entry.value_ptr.changed.store(x.frame.load(.monotonic), .monotonic);
        entry.value_ptr.id = null;
        entry.value_ptr.id_writes = null;
    } else entry.value_ptr.* = x.textureOf(what);
}

/// It has at least `levels`, for one that's given them one by one.
pub fn deepen(x: *Textures, handle: u64, levels: u32) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.what.levels = @max(t.what.levels, levels);
}

/// It's drawn into.
pub fn isTarget(x: *Textures, handle: u64) void {
    {
        x.lock.lockShared();
        defer x.lock.unlockShared();
        const t = x.all.getPtr(handle) orelse return;
        if (t.what.target) return;
    }
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.what.target = true;
}

/// It's used as a cube.
pub fn isCube(x: *Textures, handle: u64) void {
    {
        x.lock.lockShared();
        defer x.lock.unlockShared();
        const t = x.all.getPtr(handle) orelse return;
        if (t.what.shape == .cube) return;
    }
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.what.shape = .cube;
}

pub fn knows(x: *Textures, handle: u64) bool {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return x.all.contains(handle);
}

pub fn gone(x: *Textures, handle: u64) void {
    x.replaced.gone(handle);
    x.lock.lock();
    defer x.lock.unlock();
    _ = x.all.remove(handle);
}

/// All of them, as if they were freed.
pub fn forget(x: *Textures) void {
    x.lock.lock();
    defer x.lock.unlock();
    var it = x.all.keyIterator();
    while (it.next()) |handle| x.replaced.gone(handle.*);
    x.all.clearRetainingCapacity();
}

/// `by` says when it's freed, or nothing does.
pub fn watched(x: *Textures, handle: u64, by: ?*anyopaque) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.notice = by;
    t.unsure = by == null;
}

/// As `gone`, unless another's been made at the same address.
pub fn freed(x: *Textures, handle: u64, by: *const anyopaque) void {
    {
        x.lock.lock();
        defer x.lock.unlock();
        const t = x.all.getPtr(handle) orelse return;
        if (@as(?*const anyopaque, t.notice) != by) return;
        _ = x.all.remove(handle);
    }
    x.replaced.gone(handle);
}

pub const Replaceable = enum { yes, freed, not_flat };

/// Whether something can be shown in place of it, which takes knowing when it's freed.
pub fn canReplace(x: *Textures, handle: u64) Replaceable {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return whether(x.all.getPtr(handle) orelse return .freed);
}

fn whether(t: *const Texture) Replaceable {
    if (t.unsure) return .freed;
    return if (t.what.shape == .flat and t.what.layers == 1) .yes else .not_flat;
}

/// A texture that isn't freed until this is dropped.
pub const Held = struct {
    object: ?*IUnknown,

    pub fn drop(h: Held) void {
        if (h.object) |x| _ = x.Release();
    }
};

/// Null if it's been freed, or that can't be told.
pub fn hold(x: *Textures, handle: u64) ?Held {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return null;
    if (t.unsure) return null;
    if (t.notice == null) return .{ .object = null };
    const object: *IUnknown = @ptrFromInt(@as(usize, @intCast(handle)));
    // One being freed on another thread waits for the lock to say so
    if (object.AddRef() == 1 and x.is_counted) return null;
    return .{ .object = object };
}

/// False if it isn't known.
pub fn used(x: *Textures, handle: u64) bool {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return false;
    t.used.now(x.frame.load(.monotonic));
    return true;
}

/// Nothing for one that isn't known, like a buffer.
pub fn wrote(x: *Textures, handle: u64) void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return;
    _ = t.writes.fetchAdd(1, .monotonic);
    t.changed.store(x.frame.load(.monotonic), .monotonic);
}

/// How often it's been written. Null for one that isn't known, like a buffer.
pub fn writesOf(x: *Textures, handle: u64) ?u32 {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return (x.all.getPtr(handle) orelse return null).writes.load(.monotonic);
}

/// Whether `writes` has all that changes it.
pub fn tellsWrites(what: *const W.SeenTexture) bool {
    return !what.target and !what.storage;
}

/// Whether its last row is first.
pub fn isFlipped(x: *const Textures, what: *const W.SeenTexture) bool {
    if (!flipped.load(.monotonic)) return false;
    const is_cube = what.shape == .cube or (what.layers > 1 and what.layers % 6 == 0 and what.size.width == what.size.height);
    return !is_cube and (!what.target or x.draws_up);
}

/// A texture as it is now.
pub const Version = struct { handle: u64, number: u64, writes: u32 };

/// Frames without a write till one's taken as filled.
const settled = 2;

/// As `settled`, where writes aren't all seen, or are done some time after.
const surely_settled = 60;

/// Adds those that are filled and haven't been read since to `out`, if `isWanted`.
pub fn listUnread(x: *Textures, a: std.mem.Allocator, out: *std.ArrayList(Version), ctx: anytype, comptime isWanted: fn (@TypeOf(ctx), *const W.SeenTexture) bool) error{OutOfMemory}!void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const frame = x.frame.load(.monotonic);
    var it = x.all.valueIterator();
    while (it.next()) |t| {
        const writes = t.writes.load(.monotonic);
        const is_read = t.id_writes == writes;
        if (is_read and t.is_sure) continue;
        if (frame -| t.changed.load(.monotonic) < @as(u32, if (is_read or writes == 0) surely_settled else settled)) continue;
        if (t.what.target or whether(t) != .yes or !isWanted(ctx, &t.what)) continue;
        try out.append(a, .{ .handle = t.what.handle, .number = t.number, .writes = writes });
    }
}

/// Null if it isn't known.
pub fn describe(x: *Textures, handle: u64) ?struct { W.SeenTexture, Version } {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return null;
    return .{ t.what, .{ .handle = handle, .number = t.number, .writes = t.writes.load(.monotonic) } };
}

/// What was read of `at`, null if it can't be.
pub fn identify(x: *Textures, at: Version, id: ?W.TextureId) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(at.handle) orelse return;
    if (t.number != at.number) return;
    t.id = id;
    t.id_writes = at.writes;
    // The GPU does the rest's copies some time after they're noted
    const is_seen = at.writes != 0 and x.tells_draws.load(.monotonic) and !x.by_draw;
    t.is_sure = is_seen or x.frame.load(.monotonic) -| t.changed.load(.monotonic) >= surely_settled;
    _ = x.identified.fetchAdd(1, .release);
}

fn idOf(t: *const Texture) ?W.TextureId {
    return if (t.id_writes == t.writes.load(.monotonic)) t.id else null;
}

/// Whether the texture `at` was of still has `id`.
pub fn hasId(x: *Textures, at: Version, id: W.TextureId) bool {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(at.handle) orelse return false;
    return t.number == at.number and std.meta.eql(idOf(t), id);
}

/// Adds those that have `id` and can be replaced to `out`.
pub fn listWith(x: *Textures, a: std.mem.Allocator, out: *std.ArrayList(Version), id: W.TextureId) error{OutOfMemory}!void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.all.valueIterator();
    while (it.next()) |t| if (whether(t) == .yes and std.meta.eql(idOf(t), id)) {
        try out.append(a, .{ .handle = t.what.handle, .number = t.number, .writes = t.writes.load(.monotonic) });
    };
}

/// In `a`.
pub fn list(x: *Textures, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenTexture {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const frame = x.frame.load(.monotonic);
    const is_told = x.tells_draws.load(.monotonic);
    const out = try a.alloc(W.SeenTexture, x.all.count());
    var it = x.all.valueIterator();
    for (out) |*to| {
        const t = it.next().?;
        to.* = t.what;
        to.writes = t.writes.load(.monotonic);
        to.uses = t.used.times.load(.monotonic);
        to.idle = .from(t.used.idle(frame));
        to.draws = .from(t.used.drawn(is_told));
        to.id = .from(idOf(t));
        to.isFlipped = x.isFlipped(&t.what);
    }
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "one's read once it's filled, and again once it's written or surely filled" {
        var x: Textures = .init(testing.allocator);
        defer x.deinit();
        var out: std.ArrayList(Version) = .empty;
        defer out.deinit(testing.allocator);
        const Any = struct {
            fn is(_: void, _: *const W.SeenTexture) bool {
                return true;
            }

            fn count(of: *Textures, to: *std.ArrayList(Version)) !usize {
                to.clearRetainingCapacity();
                try of.listUnread(testing.allocator, to, {}, is);
                return to.items.len;
            }
        };
        x.made(.{ .handle = 16, .shape = .flat, .size = .{ .width = 4, .height = 4 }, .writes = 1 });
        x.made(.{ .handle = 32, .shape = .flat, .size = .{ .width = 4, .height = 4 }, .writes = 1, .target = true });
        try testing.expectEqual(0, try Any.count(&x, &out));
        _ = x.frame.fetchAdd(settled, .monotonic);
        try testing.expectEqual(1, try Any.count(&x, &out));
        const first = out.items[0];
        const id: W.TextureId = .{ .hash = 5, .size = .{ .width = 4, .height = 4 }, .format = .r8g8b8a8_unorm };
        x.identify(first, id);
        try testing.expect(x.hasId(first, id));
        try testing.expectEqual(0, try Any.count(&x, &out));
        _ = x.frame.fetchAdd(surely_settled, .monotonic);
        try testing.expectEqual(1, try Any.count(&x, &out));
        x.identify(first, id);
        try testing.expectEqual(0, try Any.count(&x, &out));
        x.wrote(16);
        try testing.expect(!x.hasId(first, id));
        out.clearRetainingCapacity();
        try x.listWith(testing.allocator, &out, id);
        try testing.expectEqual(0, out.items.len);
        _ = x.frame.fetchAdd(settled, .monotonic);
        try testing.expectEqual(1, try Any.count(&x, &out));
    }

    test "a game's are flipped, but for cubes and what it draws into" {
        var x: Textures = .init(testing.allocator);
        defer x.deinit();
        const flat: W.SeenTexture = .{ .handle = 16, .shape = .flat, .size = .{ .width = 4, .height = 4 } };
        var target = flat;
        target.target = true;
        var cube = flat;
        cube.shape = .cube;
        try testing.expect(!x.isFlipped(&flat));
        flipped.store(true, .monotonic);
        defer flipped.store(false, .monotonic);
        try testing.expect(x.isFlipped(&flat) and !x.isFlipped(&target) and !x.isFlipped(&cube));
        // One D3D12 doesn't say is a cube
        cube = flat;
        cube.layers = 6;
        try testing.expect(!x.isFlipped(&cube));
        x.draws_up = true;
        try testing.expect(x.isFlipped(&target));
    }

    test "what's made, used, written and freed" {
        var x: Textures = .init(testing.allocator);
        defer x.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        x.made(.{ .handle = 16, .shape = .flat, .size = .{ .width = 64, .height = 32 }, .writes = 1 });
        try testing.expectEqual(null, (try x.list(a))[0].idle.get());
        try testing.expect(x.used(16) and !x.used(17));
        x.wrote(16);
        x.wrote(17);
        _ = x.frame.fetchAdd(2, .monotonic);
        const t = (try x.list(a))[0];
        try testing.expectEqual(2, t.writes);
        try testing.expectEqual(1, t.uses);
        try testing.expectEqual(1, t.idle.get());
        // Another at the same address
        x.made(.{ .handle = 16, .shape = .cube, .size = .{ .width = 8, .height = 8 } });
        try testing.expectEqual(0, (try x.list(a))[0].uses);
        x.gone(16);
        try testing.expectEqual(0, (try x.list(a)).len);
    }
};

test {
    _ = tests;
}
