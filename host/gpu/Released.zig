//! Like `Noticed`, for objects without private data. The caller reports when one is freed.

const std = @import("std");
const os = @import("lib_os");

/// `Known` is used as in `Noticed`. `Handle` is an address or a number.
pub fn Released(comptime Handle: type, comptime Known: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,

        /// Guards the fields below.
        lock: os.sync.RwLock = .{},

        all: std.hash_map.Auto(Handle, *One) = .empty,

        last: u64 = 0,

        pub const One = struct {
            known: Known,

            /// Unique, as handles are reused.
            number: u64,

            /// The game released it, but it lives while it's still set.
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

        /// Takes ownership of `known`, and calls its `gone` on failure.
        pub fn add(x: *Self, handle: Handle, known: Known) error{OutOfMemory}!void {
            var its = known;
            errdefer its.gone(null);
            const one = try x.a.create(One);
            errdefer x.a.destroy(one);
            x.lock.lock();
            defer x.lock.unlock();
            const entry = try x.all.getOrPut(x.a, handle);
            if (entry.found_existing) {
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

        /// Valid while the object lives.
        pub fn find(x: *Self, handle: Handle) ?*Known {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return &(x.all.get(handle) orelse return null).known;
        }

        /// 0 for none.
        pub fn numberOf(x: *Self, handle: Handle) u64 {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return (x.all.get(handle) orelse return 0).number;
        }

        pub fn released(x: *Self, handle: Handle, number: u64) void {
            x.lock.lock();
            defer x.lock.unlock();
            const one = x.all.get(handle) orelse return;
            if (one.number == number) one.is_released = true;
        }

        /// Forgets released objects that aren't in `set`.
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
        try x.add(at, .{ .drops = &drops });
        try testing.expectEqual(first, x.numberOf(at));
        try testing.expectEqual(1, drops);
        x.released(at, first);
        x.sweep(&.{at});
        try testing.expect(x.find(at) != null);
        try x.add(at, .{ .drops = &drops });
        try testing.expect(x.numberOf(at) != first);
        // This releases the first one, not the new one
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
