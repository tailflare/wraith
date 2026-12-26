//! What's known of each of the game's objects, until a notice in its private data says it's freed.

const std = @import("std");
const os = @import("lib_os");
const notices = @import("Notice.zig");

const Notice = notices.Notice;

/// `Known` has `placed(k, by)`, once it's in its place, and `gone(k, by)`, as the object's freed or forgotten.
pub fn Noticed(comptime IObject: type, comptime Known: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,

        /// For `all`. Shared is enough for what `Known` counts.
        lock: os.sync.RwLock = .{},

        all: std.hash_map.Auto(usize, *One) = .empty,

        /// How many notices there are.
        watching: os.atomic.Value(u32) = .init(0),

        clearing: notices.Clearing = .{},

        pub const One = struct { notice: Notice, of: *Self, known: Known };

        /// False if a notice never came off. Call `forget` first.
        pub fn deinit(x: *Self, what: []const u8) bool {
            if (!notices.waitFor(&x.watching, what)) return false;
            x.all.deinit(x.a);
            return true;
        }

        /// Takes the notices off, which frees each one here.
        pub fn forget(x: *Self) void {
            if (comptime notices.isOld(*IObject)) return x.forgetEach();
            x.lock.lock();
            defer x.lock.unlock();
            x.clearing.begin();
            defer x.clearing.end();
            var it = x.all.keyIterator();
            while (it.next()) |handle| x.clearing.clear(@as(*IObject, @ptrFromInt(handle.*)));
            x.all.clearRetainingCapacity();
        }

        /// Without our lock, as D3D9 holds its own here and one being freed waits for ours with that held.
        fn forgetEach(x: *Self) void {
            var it = x.all.iterator();
            while (x.takeNext(&it)) |object| {
                x.clearing.clear(object);
                _ = object.Release();
            }
        }

        /// The caller's.
        fn takeNext(x: *Self, it: *std.hash_map.Auto(usize, *One).Iterator) ?*IObject {
            x.lock.lock();
            defer x.lock.unlock();
            while (it.next()) |kv| {
                const object: *IObject = @ptrFromInt(kv.key_ptr.*);
                // One that's being freed is on its way here itself
                const is_going = kv.value_ptr.*.notice.references.load(.acquire) == 0;
                x.all.removeByPtr(kv.key_ptr);
                if (is_going) continue;
                _ = object.AddRef();
                return object;
            }
            return null;
        }

        /// `known` is its own from here, and told it's gone if it fails.
        pub fn add(x: *Self, object: *IObject, known: Known) error{OutOfMemory}!void {
            const one = x.a.create(One) catch |err| {
                var k = known;
                const none: Notice = .{ .handle = @intFromPtr(object), .gone = told };
                k.gone(&none);
                return err;
            };
            one.* = .{ .notice = .{ .handle = @intFromPtr(object), .gone = told }, .of = x, .known = known };
            _ = x.watching.fetchAdd(1, .acq_rel);
            defer _ = one.notice.Release();
            {
                x.lock.lock();
                defer x.lock.unlock();
                const entry = try x.all.getOrPut(x.a, @intFromPtr(object));
                // The same as another is that one
                if (entry.found_existing) return;
                entry.value_ptr.* = one;
                one.known.placed(&one.notice);
            }
            // It isn't known if it can't be told when it's freed
            _ = one.notice.put(object);
        }

        /// Good for as long as the object is.
        pub fn find(x: *Self, handle: usize) ?*Known {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            return &(x.all.get(handle) orelse return null).known;
        }

        fn told(n: *Notice) callconv(.c) void {
            const one: *One = @alignCast(@fieldParentPtr("notice", n));
            const x = one.of;
            if (!x.clearing.isHere()) {
                x.lock.lock();
                defer x.lock.unlock();
                // Another can be at its address by now
                if (x.all.get(n.handle) == one) _ = x.all.remove(n.handle);
            }
            one.known.gone(n);
            x.a.destroy(one);
            _ = x.watching.fetchSub(1, .acq_rel);
        }
    };
}
