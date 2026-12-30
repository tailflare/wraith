//! What's shown in place of the game's textures. Each API makes its own of them as they're first used.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");

const Replaced = @This();

const log = std.log.scoped(.render);

a: std.mem.Allocator,

/// For what follows. Never held while an API's called, as that can free the game's textures.
lock: os.sync.RwLock = .{},

/// The newest for each texture of the game's.
newest: std.hash_map.Auto(u64, *One) = .empty,

/// Which of the game's each of ours is for.
ours: std.hash_map.Auto(u64, u64) = .empty,

/// Dropped, and not freed yet as only `sweep` can.
retired: ?*One = null,

/// To look at without the lock.
any: os.atomic.Value(bool) = .init(false),

/// Goes up with each change to `newest`.
changes: os.atomic.Value(u32) = .init(0),

pub const Picture = gpu.Picture;

/// What one or more of the game's are replaced with.
pub const Source = struct {
    a: std.mem.Allocator,
    picture: Picture,
    refs: os.atomic.Value(u32) = .init(1),

    /// `picture`'s bytes are its own from here, gone if it fails.
    pub fn create(a: std.mem.Allocator, picture: Picture) error{OutOfMemory}!*Source {
        errdefer a.free(picture.bytes);
        const s = try a.create(Source);
        s.* = .{ .a = a, .picture = picture };
        return s;
    }

    pub fn release(s: *Source) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.a.free(s.picture.bytes);
        s.a.destroy(s);
    }
};

/// What an API has of one.
pub const Object = struct {
    /// The texture, as the recorder would know it.
    handle: u64,

    /// What's bound for it.
    bound: u64,

    free: *const fn (o: Object) void,
    ctx: ?*anyopaque = null,
};

pub const One = struct {
    of: *Replaced,
    handle: u64,
    source: *Source,

    /// The older one it hides.
    under: ?*One = null,

    refs: os.atomic.Value(u32) = .init(1),

    /// For what follows.
    lock: os.sync.Mutex = .{},

    /// As a plain format, then as an sRGB one.
    made: [2]?Object = @splat(null),

    tried: [2]bool = @splat(false),

    /// Ours, made by `make(ctx, picture, srgb)` if it isn't yet. Valid until `release`.
    pub fn object(one: *One, srgb: bool, ctx: anytype, comptime make: fn (@TypeOf(ctx), *const Picture, bool) ?Object) ?Object {
        one.lock.lock();
        defer one.lock.unlock();
        const i = @intFromBool(srgb);
        if (one.tried[i]) return one.made[i];
        one.tried[i] = true;
        const o = make(ctx, &one.source.picture, srgb) orelse {
            const p = &one.source.picture;
            log.warn("can't make a texture of {t}, {d} by {d}, to replace the game's 0x{x}", .{ p.format, p.width, p.height, one.handle });
            return null;
        };
        one.made[i] = o;
        one.of.know(o.handle, one.handle);
        return o;
    }

    /// As `object`, without making it. For APIs that can only make it on one thread.
    pub fn ready(one: *One, srgb: bool) ?Object {
        one.lock.lock();
        defer one.lock.unlock();
        return one.made[@intFromBool(srgb)];
    }

    pub fn release(one: *One) void {
        if (one.refs.fetchSub(1, .acq_rel) != 1) return;
        const x = one.of;
        x.lock.lock();
        defer x.lock.unlock();
        one.under = x.retired;
        x.retired = one;
        x.any.store(true, .release);
    }

    /// Takes what's made of it, to be made again. `frees` is whether it can be freed.
    fn letGo(one: *One, frees: bool) void {
        one.lock.lock();
        const made = one.made;
        one.made = @splat(null);
        one.tried = @splat(false);
        one.lock.unlock();
        for (made) |m| if (m) |o| {
            one.of.forget(o.handle);
            if (frees) o.free(o);
        };
    }
};

/// Nothing of it can be in use.
pub fn deinit(x: *Replaced) void {
    x.sweep(false);
    std.debug.assert(x.newest.count() == 0);
    x.newest.deinit(x.a);
    x.ours.deinit(x.a);
}

/// Takes its own reference to `source`. End it with `remove`.
pub fn add(x: *Replaced, handle: u64, source: *Source) error{OutOfMemory}!*One {
    const one = try x.a.create(One);
    errdefer x.a.destroy(one);
    one.* = .{ .of = x, .handle = handle, .source = source };
    x.lock.lock();
    defer x.lock.unlock();
    const entry = try x.newest.getOrPut(x.a, handle);
    if (entry.found_existing) one.under = entry.value_ptr.*;
    entry.value_ptr.* = one;
    _ = source.refs.fetchAdd(1, .monotonic);
    x.any.store(true, .release);
    _ = x.changes.fetchAdd(1, .release);
    return one;
}

/// The one it hides is back.
pub fn remove(x: *Replaced, one: *One) void {
    {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.newest.getPtr(one.handle)) |first| {
            if (first.* == one) {
                if (one.under) |older| first.* = older else _ = x.newest.remove(one.handle);
            } else {
                var at: ?*One = first.*;
                while (at) |y| : (at = y.under) if (y.under == one) {
                    y.under = one.under;
                };
            }
        }
        _ = x.changes.fetchAdd(1, .release);
    }
    one.release();
}

/// The game's freed `handle`, so another there isn't the same.
pub fn gone(x: *Replaced, handle: u64) void {
    if (!x.isAny()) return;
    x.lock.lock();
    defer x.lock.unlock();
    var at: ?*One = if (x.newest.fetchRemove(handle)) |kv| kv.value else null;
    while (at) |one| {
        at = one.under;
        one.under = null;
    }
}

/// Whether anything is, or is still to be freed.
pub fn isAny(x: *const Replaced) bool {
    return x.any.load(.acquire);
}

/// What's in place of `handle`. End it with `release`.
pub fn get(x: *Replaced, handle: u64) ?*One {
    if (handle == 0 or !x.isAny()) return null;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const one = x.newest.get(handle) orelse return null;
    _ = one.refs.fetchAdd(1, .monotonic);
    return one;
}

/// Whether there's one in place of `handle`.
pub fn has(x: *Replaced, handle: u64) bool {
    if (handle == 0 or !x.isAny()) return false;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return x.newest.contains(handle);
}

/// The game's that `handle` is in place of, or itself.
pub fn theirs(x: *Replaced, handle: u64) u64 {
    if (!x.isAny()) return handle;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return x.ours.get(handle) orelse handle;
}

fn know(x: *Replaced, handle: u64, of: u64) void {
    x.lock.lock();
    defer x.lock.unlock();
    x.ours.put(x.a, handle, of) catch {};
}

fn forget(x: *Replaced, handle: u64) void {
    x.lock.lock();
    defer x.lock.unlock();
    _ = x.ours.remove(handle);
}

/// Frees those that are done with. `frees` is whether what's made of them can be.
pub fn sweep(x: *Replaced, frees: bool) void {
    if (!x.isAny()) return;
    var next = blk: {
        x.lock.lock();
        defer x.lock.unlock();
        defer x.retired = null;
        break :blk x.retired;
    };
    while (next) |one| {
        next = one.under;
        one.letGo(frees);
        one.source.release();
        x.a.destroy(one);
    }
    x.lock.lock();
    defer x.lock.unlock();
    x.any.store(x.newest.count() != 0 or x.retired != null, .release);
}

/// Takes all that's made, as for another device. `frees` is as `sweep`'s.
pub fn letGo(x: *Replaced, frees: bool) void {
    if (!x.isAny()) return;
    while (x.nextMade()) |one| {
        one.letGo(frees);
        one.release();
    }
    x.sweep(frees);
}

/// One of the newest not made as a plain format yet. End it with `release`.
pub fn nextUnmade(x: *Replaced) ?*One {
    if (!x.isAny()) return null;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.newest.valueIterator();
    while (it.next()) |first| {
        const one = first.*;
        if (one.tried[0]) continue;
        _ = one.refs.fetchAdd(1, .monotonic);
        return one;
    }
    return null;
}

/// The newest for one, made as a plain format.
pub const Ready = struct { object: Object, format: gpu.Format };

/// Adds each of the newest that's made to `out`. Good until `sweep` or `letGo`.
pub fn listReady(x: *Replaced, a: std.mem.Allocator, out: *std.hash_map.Auto(u64, Ready)) error{OutOfMemory}!void {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.newest.iterator();
    while (it.next()) |e| if (e.value_ptr.*.ready(false)) |o| try out.put(a, e.key_ptr.*, .{ .object = o, .format = e.value_ptr.*.source.picture.format });
}

/// One that has something made. End it with `release`.
fn nextMade(x: *Replaced) ?*One {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    var it = x.newest.valueIterator();
    while (it.next()) |first| {
        var at: ?*One = first.*;
        while (at) |one| : (at = one.under) {
            if (!one.tried[0] and !one.tried[1]) continue;
            _ = one.refs.fetchAdd(1, .monotonic);
            return one;
        }
    }
    return null;
}

const tests = struct {
    const testing = std.testing;

    test "the newest shows until it's dropped, and none do once the game's is freed" {
        const Seen = struct {
            var freed: u32 = 0;

            fn make(base: u64, _: *const Picture, srgb: bool) ?Object {
                return .{ .handle = base + @intFromBool(srgb), .bound = base, .free = free };
            }

            fn free(_: Object) void {
                freed += 1;
            }
        };
        const a = testing.allocator;
        var x: Replaced = .{ .a = a };
        defer x.deinit();
        const picture: Picture = .{ .format = .r8g8b8a8_unorm, .width = 2, .height = 1, .levels = 2, .bytes = "12345678abcd" };
        var levels = picture.each();
        try testing.expectEqualStrings("12345678", levels.next().?.bytes);
        try testing.expectEqualStrings("abcd", levels.next().?.bytes);
        try testing.expectEqual(null, levels.next());

        var all: [3]*One = undefined;
        for (&all, [_]u64{ 5, 5, 6 }) |*to, handle| {
            var copy = picture;
            copy.bytes = try a.dupe(u8, picture.bytes);
            const source: *Source = try .create(a, copy);
            defer source.release();
            to.* = try x.add(handle, source);
        }
        const one = x.get(5).?;
        try testing.expectEqual(all[1], one);
        try testing.expectEqual(101, one.object(true, @as(u64, 100), Seen.make).?.handle);
        try testing.expectEqual(5, x.theirs(101));
        try testing.expectEqual(7, x.theirs(7));
        x.remove(all[1]);
        x.sweep(true);
        // It's still in use
        try testing.expectEqual(0, Seen.freed);
        one.release();
        x.sweep(true);
        try testing.expectEqual(1, Seen.freed);
        try testing.expectEqual(101, x.theirs(101));

        const older = x.get(5).?;
        try testing.expectEqual(all[0], older);
        _ = older.object(false, @as(u64, 200), Seen.make);
        older.release();
        x.letGo(true);
        try testing.expectEqual(2, Seen.freed);
        x.gone(5);
        try testing.expectEqual(null, x.get(5));
        x.remove(all[0]);
        x.remove(all[2]);
        x.sweep(true);
        try testing.expect(!x.isAny());
    }
};

test {
    _ = tests;
}
