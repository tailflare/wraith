//! What's known about the game's objects, until they're freed.

const std = @import("std");
const os = @import("lib_os");
const notices = @import("Notice.zig");

const Notice = notices.Notice;

/// `Known` has `placed(k, by)`, called once it's stored, and `gone(k, by)`, called when the object is freed or forgotten.
pub fn Noticed(comptime IObject: type, comptime Known: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,

        /// For `all`. A shared lock is enough to change `Known`'s counters.
        lock: os.sync.RwLock = .{},

        all: std.hash_map.Auto(usize, *One) = .empty,

        watching: os.atomic.Value(u32) = .init(0),

        clearing: notices.Clearing = .{},

        pub const One = struct { notice: Notice, of: *Self, known: Known };

        /// False if a notice never came off. Call `forget` first.
        pub fn deinit(x: *Self, what: []const u8) bool {
            if (!notices.waitFor(&x.watching, what)) return false;
            x.all.deinit(x.a);
            return true;
        }

        /// Takes the notices off, which frees the entries here.
        pub fn forget(x: *Self) void {
            x.lock.lock();
            defer x.lock.unlock();
            x.clearing.begin();
            defer x.clearing.end();
            var it = x.all.valueIterator();
            while (it.next()) |one| one.*.notice.takeOff();
            x.all.clearRetainingCapacity();
        }

        /// Takes ownership of `known`, and calls its `gone` on failure.
        pub fn add(x: *Self, object: *IObject, known: Known) error{OutOfMemory}!void {
            const one = x.a.create(One) catch |err| {
                var k = known;
                const none: Notice = .{ .handle = @intFromPtr(object), .gone = told };
                k.gone(&none);
                return err;
            };
            one.* = .{ .notice = .{ .handle = @intFromPtr(object), .gone = told }, .of = x, .known = known };
            _ = x.watching.fetchAdd(1, .acq_rel);
            defer one.notice.drop();
            {
                x.lock.lock();
                defer x.lock.unlock();
                const entry = try x.all.getOrPut(x.a, @intFromPtr(object));
                if (entry.found_existing) return;
                entry.value_ptr.* = one;
                one.known.placed(&one.notice);
            }
            // Forgotten on failure, as we couldn't tell when it's freed
            _ = one.notice.put(object);
        }

        /// Valid while the object lives.
        pub fn find(x: *Self, handle: usize) ?*Known {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return &(x.all.get(handle) orelse return null).known;
        }

        fn told(n: *Notice) void {
            const one: *One = @alignCast(@fieldParentPtr("notice", n));
            const x = one.of;
            if (!x.clearing.isHere()) {
                x.lock.lock();
                defer x.lock.unlock();
                // A new object may have its address by now
                if (x.all.get(n.handle) == one) _ = x.all.remove(n.handle);
            }
            one.known.gone(n);
            x.a.destroy(one);
            _ = x.watching.fetchSub(1, .acq_rel);
        }
    };
}
