//! The textures a game made, how it uses them, and what's shown in their place.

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

frame: Counter = .init(1),

/// Guards the fields below. A shared lock is enough for counting.
lock: os.sync.RwLock = .{},

all: std.hash_map.Auto(u64, Texture) = .empty,

last_number: u64 = 0,

tells_draws: os.atomic.Value(bool) = .init(false),

/// A texture with no references is being freed, as in D3D12. In D3D11 it can still be bound.
is_counted: bool = false,

/// Draws say which textures are used, as in D3D12, where none are bound separately.
by_draw: bool = false,

/// Targets have their last row first, as in OpenGL.
draws_up: bool = false,

replaced: Replaced,

saw_device: os.atomic.Value(bool) = .init(false),

identified: Counter = .init(0),

/// Textures are replaced by their id, so each has to be read once it's filled.
pub var matching: os.atomic.Value(bool) = .init(false);

/// The game stores textures last row first, except cubes.
pub var flipped: os.atomic.Value(bool) = .init(false);

pub const Used = struct {
    times: Counter = .init(0),

    /// 0 for never.
    last: Counter = .init(0),

    /// This frame's, then the last one's.
    draws: Counter = .init(0),

    last_draws: Counter = .init(0),

    pub fn now(u: *Used, frame: u32) void {
        _ = u.times.fetchAdd(1, .monotonic);
        u.last.store(frame, .monotonic);
    }

    /// 0 for the last two frames, as this one may have just begun.
    pub fn idle(u: *const Used, frame: u32) ?u32 {
        const last = u.last.load(.monotonic);
        return if (last == 0) null else frame -| last -| 1;
    }

    pub fn endFrame(u: *Used) void {
        u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
    }

    pub fn drawn(u: *const Used, is_told: bool) ?u32 {
        return if (is_told and root.counting.load(.monotonic)) u.last_draws.load(.monotonic) else null;
    }
};

/// The counts are here, not in `what`.
const Texture = struct {
    what: W.SeenTexture,
    used: Used = .{},
    writes: Counter,

    /// Unique, as addresses are reused.
    number: u64,

    /// The recorder's object that reports when it's freed.
    notice: ?*anyopaque = null,

    /// We can't tell when it's freed.
    unsure: bool = false,

    /// The frame it was made or last written in.
    changed: Counter,

    /// Its id at `id_writes`. Null if it couldn't be read.
    id: ?W.TextureId = null,

    id_writes: ?u32 = null,

    /// It was read late enough to be surely filled.
    is_sure: bool = false,
};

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

pub fn endFrame(x: *Textures) void {
    _ = x.frame.fetchAdd(1, .monotonic);
    if (!x.tells_draws.load(.monotonic) or !root.counting.load(.monotonic)) return;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.all.valueIterator();
    while (it.next()) |t| t.used.endFrame();
}

/// Counts a draw for each of these. 0 is none, and one can come twice.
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

/// Replaces a freed one with the same handle. `writes` counts its writes.
pub fn made(x: *Textures, what: W.SeenTexture) void {
    if (what.handle == 0) return;
    x.replaced.gone(what.handle);
    x.lock.lock();
    defer x.lock.unlock();
    x.all.put(x.a, what.handle, x.textureOf(what)) catch {};
}

/// Needs `lock`.
fn textureOf(x: *Textures, what: W.SeenTexture) Texture {
    x.last_number += 1;
    return .{ .what = what, .writes = .init(what.writes), .number = x.last_number, .changed = .init(x.frame.load(.monotonic)) };
}

/// 0 if it can't be replaced.
pub fn numberOf(x: *Textures, handle: u64) u64 {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return 0;
    return if (whether(t) == .yes) t.number else 0;
}

/// Like `made`, for a texture whose size can be set again. Keeps its counts.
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

/// For textures that get their levels one by one.
pub fn deepen(x: *Textures, handle: u64, levels: u32) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.what.levels = @max(t.what.levels, levels);
}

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

/// Forgets all textures, as if they were freed.
pub fn forget(x: *Textures) void {
    x.lock.lock();
    defer x.lock.unlock();
    var it = x.all.keyIterator();
    while (it.next()) |handle| x.replaced.gone(handle.*);
    x.all.clearRetainingCapacity();
}

/// Null if nothing reports when it's freed.
pub fn watched(x: *Textures, handle: u64, by: ?*anyopaque) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(handle) orelse return;
    t.notice = by;
    t.unsure = by == null;
}

/// Like `gone`, unless a new texture was made at the same address.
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

/// Replacing needs knowing when it's freed.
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

pub fn hold(x: *Textures, handle: u64) ?Held {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return null;
    if (t.unsure) return null;
    if (t.notice == null) return .{ .object = null };
    const object: *IUnknown = @ptrFromInt(@as(usize, @intCast(handle)));
    // A thread freeing it waits for the lock to report that
    if (object.AddRef() == 1 and x.is_counted) return null;
    return .{ .object = object };
}

pub fn used(x: *Textures, handle: u64) bool {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return false;
    t.used.now(x.frame.load(.monotonic));
    return true;
}

/// Does nothing for an unknown one, like a buffer.
pub fn wrote(x: *Textures, handle: u64) void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return;
    _ = t.writes.fetchAdd(1, .monotonic);
    t.changed.store(x.frame.load(.monotonic), .monotonic);
}

pub fn writesOf(x: *Textures, handle: u64) ?u32 {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return (x.all.getPtr(handle) orelse return null).writes.load(.monotonic);
}

pub fn tellsWrites(what: *const W.SeenTexture) bool {
    return !what.target and !what.storage;
}

pub fn isFlipped(x: *const Textures, what: *const W.SeenTexture) bool {
    if (!flipped.load(.monotonic)) return false;
    const is_cube = what.shape == .cube or (what.layers > 1 and what.layers % 6 == 0 and what.size.width == what.size.height);
    return !is_cube and (!what.target or x.draws_up);
}

pub const Version = struct { handle: u64, number: u64, writes: u32 };

/// Frames without a write until a texture counts as filled.
const settled = 2;

/// Like `settled`, for when some writes aren't seen or happen later.
const surely_settled = 60;

/// Adds filled textures that weren't read since, if `isWanted`.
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

pub fn describe(x: *Textures, handle: u64) ?struct { W.SeenTexture, Version } {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(handle) orelse return null;
    return .{ t.what, .{ .handle = handle, .number = t.number, .writes = t.writes.load(.monotonic) } };
}

/// `id` is null if it couldn't be read.
pub fn identify(x: *Textures, at: Version, id: ?W.TextureId) void {
    x.lock.lock();
    defer x.lock.unlock();
    const t = x.all.getPtr(at.handle) orelse return;
    if (t.number != at.number) return;
    t.id = id;
    t.id_writes = at.writes;
    // In other cases the GPU makes the copies some time after they're recorded
    const is_seen = at.writes != 0 and x.tells_draws.load(.monotonic) and !x.by_draw;
    t.is_sure = is_seen or x.frame.load(.monotonic) -| t.changed.load(.monotonic) >= surely_settled;
    _ = x.identified.fetchAdd(1, .release);
}

fn idOf(t: *const Texture) ?W.TextureId {
    return if (t.id_writes == t.writes.load(.monotonic)) t.id else null;
}

pub fn hasId(x: *Textures, at: Version, id: W.TextureId) bool {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const t = x.all.getPtr(at.handle) orelse return false;
    return t.number == at.number and std.meta.eql(idOf(t), id);
}

pub fn listWith(x: *Textures, a: std.mem.Allocator, out: *std.ArrayList(Version), id: W.TextureId) error{OutOfMemory}!void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.all.valueIterator();
    while (it.next()) |t| if (whether(t) == .yes and std.meta.eql(idOf(t), id)) {
        try out.append(a, .{ .handle = t.what.handle, .number = t.number, .writes = t.writes.load(.monotonic) });
    }
}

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
        x.made(.{ .handle = 16, .shape = .cube, .size = .{ .width = 8, .height = 8 } });
        try testing.expectEqual(0, (try x.list(a))[0].uses);
        x.gone(16);
        try testing.expectEqual(0, (try x.list(a)).len);
    }
};

test {
    _ = tests;
}
