//! A list that only grows, read without a lock.

const std = @import("std");
const atomic = @import("lib_atomic");
const pages = @import("pages.zig");

/// `T` has `owner`, `name`, `next: ?*T` and `same`, which compares what else it's found by.
pub fn Records(comptime T: type) type {
    return struct {
        const Self = @This();

        first_: atomic.Value(?*T) = .init(null),

        /// Held to add one.
        lock: atomic.SpinLock = .{},

        /// Straight from pages, so it counts itself nowhere.
        arena: std.heap.ArenaAllocator = .init(pages.allocator),

        /// The one matching `key`, or a new one made from it.
        pub fn find(s: *Self, key: T) error{OutOfMemory}!*T {
            s.lock.lock();
            defer s.lock.unlock();
            var at = s.first();
            while (at) |r| : (at = r.next) {
                if (r.same(&key) and std.mem.eql(u8, r.owner, key.owner) and std.mem.eql(u8, r.name, key.name)) return r;
            }
            const a = s.arena.allocator();
            const r = try a.create(T);
            r.* = key;
            r.owner = try a.dupe(u8, key.owner);
            r.name = try a.dupe(u8, key.name);
            r.next = s.first();
            s.first_.store(r, .release);
            return r;
        }

        /// The newest, its `next` the one before.
        pub fn first(s: *const Self) ?*T {
            return s.first_.load(.acquire);
        }

        pub fn deinit(s: *Self) void {
            s.first_.store(null, .release);
            s.arena.deinit();
            s.arena = .init(pages.allocator);
        }
    };
}
