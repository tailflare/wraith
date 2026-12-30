//! As `Noticed`, by handle, for what holds no private data. Whoever hears one freed says so.

const std = @import("std");
const os = @import("lib_os");

/// `Known` is told as `Noticed`'s is. `Handle` is an address, or its number.
pub fn Released(comptime Handle: type, comptime Known: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,

        /// For what follows.
        lock: os.sync.RwLock = .{},

        all: std.hash_map.Auto(Handle, *One) = .empty,

        /// Of the last that was added.
        last: u64 = 0,

        pub const One = struct {
            known: Known,

            /// Another with its handle has another.
            number: u64,

            /// The game has no reference, but it lives for as long as it's set.
            is_released: bool = false,
        };

        pub fn deinit(x: *Self, _: []const u8) bool {
            x.all.deinit(x.a);
            return true;
        }

        pub fn forget(x: *Self) void {
            x.lock.lock();
            defer x.lock.unlock();
            var it = x.all.valueIterator();
            while (it.next()) |one| x.drop(one.*);
            x.all.clearRetainingCapacity();
        }

        fn drop(x: *Self, one: *One) void {
            one.known.gone(null);
            x.a.destroy(one);
        }

        /// `known` is its own from here, and told it's gone if it fails.
        pub fn add(x: *Self, handle: Handle, known: Known) error{OutOfMemory}!void {
            var its = known;
            errdefer its.gone(null);
            const one = try x.a.create(One);
            errdefer x.a.destroy(one);
            x.lock.lock();
            defer x.lock.unlock();
            const entry = try x.all.getOrPut(x.a, handle);
            if (entry.found_existing) {
                // Another thread was first
                if (!entry.value_ptr.*.is_released) {
                    its.gone(null);
                    return x.a.destroy(one);
                }
                x.drop(entry.value_ptr.*);
            }
            x.last += 1;
            one.* = .{ .known = its, .number = x.last };
            entry.value_ptr.* = one;
            one.known.placed(null);
        }

        /// Good for as long as the object is.
        pub fn find(x: *Self, handle: Handle) ?*Known {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return &(x.all.get(handle) orelse return null).known;
        }

        /// Which one is at `handle`, 0 for none.
        pub fn numberOf(x: *Self, handle: Handle) u64 {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return (x.all.get(handle) orelse return 0).number;
        }

        /// The game let go of the one with `number`.
        pub fn released(x: *Self, handle: Handle, number: u64) void {
            x.lock.lock();
            defer x.lock.unlock();
            const one = x.all.get(handle) orelse return;
            if (one.number == number) one.is_released = true;
        }

        /// Forgets those that are let go of, but for what's `set`.
        pub fn sweep(x: *Self, set: []const Handle) void {
            x.lock.lock();
            defer x.lock.unlock();
            var it = x.all.iterator();
            while (it.next()) |kv| {
                if (!kv.value_ptr.*.is_released or std.mem.findScalar(Handle, set, kv.key_ptr.*) != null) continue;
                x.drop(kv.value_ptr.*);
                x.all.removeByPtr(kv.key_ptr);
            }
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "one that's let go of is known while it's set, and another with its handle is another" {
        const Known = struct {
            drops: *u32,

            pub fn placed(_: *@This(), _: ?*const anyopaque) void {}

            pub fn gone(k: *@This(), _: ?*const anyopaque) void {
                k.drops.* += 1;
            }
        };
        var drops: u32 = 0;
        var x: Released(u64, Known) = .{ .a = testing.allocator };
        defer _ = x.deinit("things");
        const at = 16;
        try x.add(at, .{ .drops = &drops });
        const first = x.numberOf(at);
        // The same again
        try x.add(at, .{ .drops = &drops });
        try testing.expectEqual(first, x.numberOf(at));
        try testing.expectEqual(1, drops);
        x.released(at, first);
        x.sweep(&.{at});
        try testing.expect(x.find(at) != null);
        try x.add(at, .{ .drops = &drops });
        try testing.expect(x.numberOf(at) != first);
        // It was the first that was
        x.released(at, first);
        x.sweep(&.{});
        try testing.expect(x.find(at) != null);
        x.released(at, x.numberOf(at));
        x.sweep(&.{});
        try testing.expectEqual(null, x.find(at));
        try testing.expectEqual(3, drops);
    }
};

test {
    _ = tests;
}
