//! A slot for each entity, in chunks that never move. Values changed in place are atomics.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

pub fn Slots(comptime P: type) type {
    return struct {
        const Self = @This();

        /// Shared by readers, taken by what adds or removes one.
        lock: os.sync.RwLock = .{},

        at: std.hash_map.Auto(W.EntityId, *Slot) = .empty,
        chunks: std.ArrayList(*[chunk]Slot) = .empty,
        free: std.ArrayList(*Slot) = .empty,

        const chunk = 256;

        const Slot = struct {
            entity: W.EntityId = @fromBackingInt(0),
            used: bool = false,
            data: P = .{},
        };

        pub fn deinit(s: *Self, a: Allocator) void {
            for (s.chunks.items) |c| a.destroy(c);
            s.at.deinit(a);
            s.chunks.deinit(a);
            s.free.deinit(a);
        }

        /// Adding and removing wait until `done`. Any thread.
        pub fn share(s: *Self) Shared {
            s.lock.lockShared();
            return .{ .slots = s };
        }

        pub const Shared = struct {
            slots: *Self,

            pub fn done(x: Shared) void {
                x.slots.lock.unlockShared();
            }

            pub fn get(x: Shared, entity: W.EntityId) ?*const P {
                return &(x.slots.at.get(entity) orelse return null).data;
            }

            pub fn count(x: Shared) usize {
                return x.slots.at.count();
            }

            pub fn each(x: Shared) Each {
                return x.slots.each();
            }
        };

        // What follows is for the writer

        pub fn get(s: *const Self, entity: W.EntityId) ?*P {
            return &(s.at.get(entity) orelse return null).data;
        }

        pub fn contains(s: *const Self, entity: W.EntityId) bool {
            return s.at.contains(entity);
        }

        pub fn count(s: *const Self) usize {
            return s.at.count();
        }

        /// Every one, in storage order.
        pub fn each(s: *const Self) Each {
            return .{ .chunks = s.chunks.items };
        }

        pub const Each = struct {
            chunks: []const *[chunk]Slot,
            i: usize = 0,

            pub fn next(it: *Each) ?struct { W.EntityId, *P } {
                while (it.i < it.chunks.len * chunk) {
                    const x = &it.chunks[it.i / chunk][it.i % chunk];
                    it.i += 1;
                    if (x.used) return .{ x.entity, &x.data };
                }
                return null;
            }
        };

        /// Adds `entity`, which must be new, with `data`.
        pub fn add(s: *Self, a: Allocator, entity: W.EntityId, data: P) error{OutOfMemory}!*P {
            const x = try s.slot(a);
            errdefer s.free.appendAssumeCapacity(x);
            s.lock.lock();
            defer s.lock.unlock();
            try s.at.putNoClobber(a, entity, x);
            x.* = .{ .entity = entity, .used = true, .data = data };
            return &x.data;
        }

        /// Removes `entity`, giving back what it had.
        pub fn remove(s: *Self, entity: W.EntityId) ?P {
            const x = blk: {
                s.lock.lock();
                defer s.lock.unlock();
                const x = (s.at.fetchRemove(entity) orelse return null).value;
                x.used = false;
                break :blk x;
            };
            const was = x.data;
            x.data = .{};
            // There's room, as `slot` makes it
            s.free.appendAssumeCapacity(x);
            return was;
        }

        fn slot(s: *Self, a: Allocator) error{OutOfMemory}!*Slot {
            if (s.free.pop()) |x| return x;
            const c = try a.create([chunk]Slot);
            errdefer a.destroy(c);
            // Room for every slot there is, so putting one back can't fail
            try s.free.ensureTotalCapacity(a, (s.chunks.items.len + 1) * chunk);
            c.* = @splat(.{});
            // Readers walk the chunks under the shared lock
            {
                s.lock.lock();
                defer s.lock.unlock();
                try s.chunks.append(a, c);
            }
            var i: usize = chunk;
            while (i > 1) {
                i -= 1;
                s.free.appendAssumeCapacity(&c[i]);
            }
            return &c[0];
        }
    };
}

const tests = struct {
    const testing = std.testing;

    fn e(n: u64) W.EntityId {
        return @fromBackingInt(n);
    }

    test "slots are reused, and walked in storage order" {
        const a = testing.allocator;
        const Data = struct { n: u32 = 0 };
        var s: Slots(Data) = .{};
        defer s.deinit(a);
        for (1..301) |n| _ = try s.add(a, e(n), .{ .n = @intCast(n) });
        try testing.expectEqual(@as(u32, 7), s.get(e(7)).?.n);
        try testing.expectEqual(@as(u32, 7), s.remove(e(7)).?.n);
        try testing.expect(s.remove(e(7)) == null);
        _ = try s.add(a, e(400), .{ .n = 400 });
        const shared = s.share();
        defer shared.done();
        try testing.expectEqual(@as(usize, 300), shared.count());
        var it = shared.each();
        var seen: usize = 0;
        var sum: u64 = 0;
        while (it.next()) |one| {
            seen += 1;
            sum += one[1].n;
        }
        try testing.expectEqual(@as(usize, 300), seen);
        try testing.expectEqual(@as(u64, 300 * 301 / 2 - 7 + 400), sum);
        try testing.expectEqual(@as(usize, 2), s.chunks.items.len);
    }
};

test {
    _ = tests;
}
