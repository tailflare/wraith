//! A frame of the game's that's being taken, with copies of what its passes leave if that's wanted.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("root.zig");
const Frame = @import("Frame.zig");
const Textures = @import("Textures.zig");

const Counter = os.atomic.Value(u32);

/// How many frames may be tried before one's given as it is.
const most_tries = 8;

/// What a frame's taken with, besides its commands.
pub const With = struct {
    /// Copies of what each pass leaves.
    pictures: bool = true,

    /// The longest side of what passes read, in pixels, or 0 for full size.
    side: u32 = 0,

    /// Which pixels each draw writes.
    spots: bool = false,

    /// What the lists of `spots` have room for.
    room: gpu.Lists.Room = .{},
};

/// So what's done isn't taken for the game's.
const Ours = struct {
    fn enter() Ours {
        _ = root.ours.enter();
        return .{};
    }

    fn leave(_: Ours) void {
        _ = root.ours.leave();
    }
};

/// `Clock` times it, `Device` makes the copies, and `Spots` tells which pixels each draw writes.
pub fn Taking(comptime Clock: type, comptime Device: type, comptime Spots: type) type {
    return struct {
        const Self = @This();

        /// Whether a game can draw on several, each with a device of ours.
        const has_queues = @hasDecl(Device, "like");

        a: std.mem.Allocator,

        /// Whether commands are written down, for `frame`.
        is_on: os.atomic.Value(bool) = .init(false),

        /// For what follows.
        lock: os.sync.Mutex = .{},

        /// The one being taken, or that's done once `is_on` isn't.
        frame: ?*Frame = null,

        clock: ?*Clock = null,

        /// What copies are made with, where they're wanted.
        saving: ?Saving = null,

        /// For one that's taken with them.
        spots: ?*Spots = null,

        /// For the game's queues that aren't the one it shows frames on. They go with that one's.
        others: std.ArrayList(*Device) = .empty,

        /// Those of the last one, till `takeLists`.
        lists: ?*gpu.Lists = null,

        tries: u32 = 0,

        /// Of the last one, 0 for none.
        number: Counter = .init(0),

        /// What's in a target as a pass ends, or why that can't be had.
        pub const Copy = struct { it: gpu.Error!*gpu.Shared, why: gpu.Unsupported = .not_2d };

        pub const Saving = struct {
            /// It has to outlast it.
            device: *Device,

            /// The one that shows frames.
            thread: u32,

            /// By their numbers, of commands that are in the frame or a list that may be.
            copies: Copies = .{},

            last: u32 = 0,

            /// How often each texture had been written when it was last copied.
            fresh: std.hash_map.Auto(u64, u32) = .empty,

            /// Whether there's to be one of what each pass leaves, and not only spots.
            pictures: bool,

            /// As `With.side`.
            side: u32 = 0,

            /// The number of `copy`, which it owns from here. `none` if there's no room.
            pub fn add(s: *Saving, a: std.mem.Allocator, copy: Copy) u32 {
                s.copies.all.put(a, s.last, copy) catch {
                    if (copy.it) |c| c.release() else |_| {}
                    return Frame.none;
                };
                defer s.last += 1;
                return s.last;
            }

            /// Has `by` copy what the commands from `first` on read, where it's changed since the last copy.
            pub fn copyReads(s: *Saving, a: std.mem.Allocator, f: *Frame, first: usize, seen: *Textures, by: anytype) error{OutOfMemory}!void {
                if (!s.pictures) return;
                for (f.commands.items[first..]) |*c| {
                    const its = f.textures.items[c.textures.first..][0..c.textures.count];
                    var made: std.ArrayList(Frame.Copy) = .empty;
                    for (its) |*t| if (!t.written) if (try s.copyRead(a, .{ .handle = t.handle, .layer = 0 }, seen, by)) |x| try made.append(f.arena.allocator(), x);
                    if (c.tests) |t| if (try s.copyRead(a, t, seen, by)) |x| try made.append(f.arena.allocator(), x);
                    c.before = made.items;
                    for (its) |*t| if (Frame.isLeft(t)) try s.wrote(a, seen, t.handle);
                    if (c.targets != Frame.none) for (f.targets.items[c.targets]) |*t| {
                        const is_tested = if (c.tests) |x| x.handle == t.handle else false;
                        if (t.level == 0 and !is_tested) try s.wrote(a, seen, t.handle);
                    };
                }
            }

            /// Null if it's as it was when it was last copied.
            fn copyRead(s: *Saving, a: std.mem.Allocator, t: Frame.Tested, seen: *Textures, by: anytype) error{OutOfMemory}!?Frame.Copy {
                const writes = seen.writesOf(t.handle) orelse return null;
                const e = try s.fresh.getOrPut(a, t.handle);
                if (e.found_existing and e.value_ptr.* == writes) return null;
                e.value_ptr.* = writes;
                var copy: Copy = .{ .it = undefined };
                copy.it = if (room()) read(s, seen, t.handle, t.layer, by, &copy.why) else |err| err;
                const is_told = if (seen.describe(t.handle)) |x| Textures.tellsWrites(&x[0]) else false;
                return .{ .handle = t.handle, .level = 0, .layer = t.layer, .number = s.add(a, copy), .writes = if (is_told) writes else null };
            }

            fn read(s: *Saving, seen: *Textures, handle: u64, layer: u32, by: anytype, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
                const level = s.levelOf(seen, handle);
                const is_up = if (seen.describe(handle)) |x| seen.isFlipped(&x[0]) else false;
                const copy = by.copy(s, handle, level, layer, why) catch |err| copy: {
                    if (level == 0) return err;
                    std.log.scoped(.graphics).debug("can't copy level {d} of 0x{x}, so all of it is: {s}", .{ level, handle, if (err == error.Unsupported) @tagName(why.*) else @errorName(err) });
                    break :copy try by.copy(s, handle, 0, layer, why);
                };
                if (is_up) copy.of.is_up = true;
                return copy;
            }

            /// The smallest that's big enough. A target's others may not be filled.
            fn levelOf(s: *const Saving, seen: *Textures, handle: u64) u32 {
                if (s.side == 0) return 0;
                const what, _ = seen.describe(handle) orelse return 0;
                return if (what.target) 0 else gpu.levelFor(what.size.width, what.size.height, what.levels, s.side);
            }

            fn wrote(s: *Saving, a: std.mem.Allocator, seen: *Textures, handle: u64) error{OutOfMemory}!void {
                try s.fresh.put(a, handle, seen.writesOf(handle) orelse return);
            }

            /// Fails once another would leave too little memory for the game.
            pub fn room() error{OutOfMemory}!void {
                if (os.memory.isShort()) return error.OutOfMemory;
            }
        };

        /// By their numbers in the frame's commands.
        pub const Copies = struct {
            all: std.hash_map.Auto(u32, Copy) = .empty,

            pub fn deinit(c: *Copies, a: std.mem.Allocator) void {
                var it = c.all.valueIterator();
                while (it.next()) |x| if (x.it) |copied| copied.release() else |_| {};
                c.all.deinit(a);
            }

            pub fn get(c: *Copies, number: u32) ?*gpu.Shared {
                const x = c.all.getPtr(number) orelse return null;
                return x.it catch null;
            }

            pub fn replace(c: *Copies, number: u32, by: Copy) void {
                if (c.all.getPtr(number)) |x| {
                    // It may have gone over the one there is
                    const now: ?*gpu.Shared = by.it catch null;
                    if (x.it) |copied| {
                        if (copied != now) copied.release();
                    } else |_| {}
                    x.* = by;
                } else if (by.it) |copied| copied.release() else |_| {}
            }

            fn drop(c: *Copies, number: u32) void {
                const old = c.all.fetchRemove(number) orelse return;
                if (old.value.it) |copied| copied.release() else |_| {}
            }

            /// Drops those no pass shows.
            fn keepShown(c: *Copies, a: std.mem.Allocator, f: *const Frame) error{OutOfMemory}!void {
                var used = try f.shown(a);
                defer used.deinit(a);
                var gone: std.ArrayList(u32) = .empty;
                defer gone.deinit(a);
                var it = c.all.keyIterator();
                while (it.next()) |n| if (!used.contains(n.*)) try gone.append(a, n.*);
                for (gone.items) |n| c.drop(n);
            }
        };

        pub fn isOn(t: *const Self) bool {
            return t.is_on.load(.monotonic);
        }

        /// What a list that begins now is in, 0 for none.
        pub fn current(t: *const Self) u32 {
            return if (t.is_on.load(.acquire)) t.number.load(.monotonic) else 0;
        }

        /// Takes the next whole frame. `clock` and `device` have to outlast it. False if one's being taken. On the thread that shows frames.
        pub fn start(t: *Self, clock: ?*Clock, device: ?*Device, with: With) gpu.Failure!bool {
            if (t.isAny()) return false;
            const spots: ?*Spots = if (with.spots) spots: {
                const ours: Ours = .enter();
                defer ours.leave();
                break :spots Spots.create(t.a, device orelse break :spots null, with.room) catch |err| switch (err) {
                    error.Unsupported => null,
                    else => |e| return e,
                };
            } else null;
            t.lock.lock();
            defer t.lock.unlock();
            t.dropSpots();
            t.spots = spots;
            errdefer t.dropSpots();
            t.frame = try .create(t.a);
            t.clock = clock;
            t.endSaving();
            if (device) |d| t.saving = .{ .device = d, .thread = os.thread.currentId(), .pictures = with.pictures, .side = with.side };
            t.tries = 0;
            _ = t.number.fetchAdd(1, .monotonic);
            t.is_on.store(true, .release);
            return true;
        }

        /// Under the lock.
        fn dropOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| d.release();
            t.others.clearAndFree(t.a);
        }

        /// The device of ours for `queue`, made as it's first run on. Under the lock.
        pub fn deviceOn(t: *Self, queue: anytype) gpu.Failure!*Device {
            const first = t.saving.?.device;
            if (first.queue == queue) return first;
            const ours: Ours = .enter();
            defer ours.leave();
            // They're emptied on the first, which this one doesn't follow
            if (t.spots) |s| if (!s.settle()) std.log.scoped(.render).warn("the queue that shows frames is behind another, so some of what each draw wrote can be missing", .{});
            for (t.others.items) |d| if (d.queue == queue) return d;
            try t.others.ensureUnusedCapacity(t.a, 1);
            const d = try first.like(queue);
            t.others.appendAssumeCapacity(d);
            return d;
        }

        /// Once `queue` has been given what's been noted, so it's known when that's done.
        pub fn sent(t: *Self, queue: anytype) void {
            if (!t.isOn()) return;
            t.lock.lock();
            defer t.lock.unlock();
            for (t.others.items) |d| if (d.queue == queue) {
                const ours: Ours = .enter();
                defer ours.leave();
                d.follow() catch |err| std.log.scoped(.render).warn("can't tell when another queue's done: {t}", .{err});
            };
        }

        /// Under the lock.
        fn stepOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| d.step() catch |err| if (err != error.DeviceLost) std.log.scoped(.render).warn("what's copied on another of the game's queues is lost: {t}", .{err});
        }

        /// Waits for what `others` were given, as the first queue isn't known to. Under the lock.
        fn settleOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| if (!d.settle()) std.log.scoped(.render).warn("another of the game's queues isn't done with the frame, so some of its pictures can be older", .{});
        }

        /// Under the lock.
        fn dropSpots(t: *Self) void {
            if (t.spots) |s| {
                const ours: Ours = .enter();
                defer ours.leave();
                s.drop();
            }
            t.spots = null;
            if (t.lists) |l| l.release();
            t.lists = null;
        }

        /// What a list that begins now adds to, for its caller to drop.
        pub fn holdSpots(t: *Self) ?*Spots {
            t.lock.lock();
            defer t.lock.unlock();
            const s = t.spots orelse return null;
            return s.hold();
        }

        /// Those of the frame that was just `taken`, for its caller to release.
        pub fn takeLists(t: *Self) ?*gpu.Lists {
            t.lock.lock();
            defer t.lock.unlock();
            defer t.lists = null;
            return t.lists;
        }

        fn endSaving(t: *Self) void {
            if (t.saving) |*s| {
                s.copies.deinit(t.a);
                s.fresh.deinit(t.a);
            }
            t.saving = null;
        }

        /// Whether a list that begins now has to copy what its passes leave.
        pub fn isSaving(t: *Self) bool {
            t.lock.lock();
            defer t.lock.unlock();
            return if (t.saving) |*s| s.pictures else false;
        }

        /// Its caller's, once it's there. Any thread.
        pub fn taken(t: *Self) ?*Frame {
            t.lock.lock();
            defer t.lock.unlock();
            if (t.isOn()) return null;
            defer t.frame = null;
            return t.frame;
        }

        /// The copies of the frame just `taken`, for its caller to `deinit`. On the thread that shows frames.
        pub fn copies(t: *Self, f: *const Frame) error{OutOfMemory}!Copies {
            t.lock.lock();
            defer t.lock.unlock();
            const s = if (t.saving) |*x| x else return .{};
            try s.copies.keepShown(t.a, f);
            defer t.saving = null;
            s.fresh.deinit(t.a);
            // What was copied on others is there, as they're done
            if (!has_queues) return s.copies;
            var it = s.copies.all.valueIterator();
            while (it.next()) |x| if (x.it) |copied| {
                for (t.others.items) |d| d.shares.sent(copied, d.sent);
            } else |_| {};
            return s.copies;
        }

        /// Whether there's one on its way, or there to be had.
        pub fn isAny(t: *Self) bool {
            t.lock.lock();
            defer t.lock.unlock();
            return t.frame != null;
        }

        /// Gives up on it.
        pub fn stop(t: *Self) void {
            t.lock.lock();
            defer t.lock.unlock();
            t.is_on.store(false, .monotonic);
            t.endSaving();
            t.dropSpots();
            t.dropOthers();
            if (t.frame) |f| f.destroy();
            t.frame = null;
            t.clock = null;
        }

        /// The game's frame is over, and so is this unless some of it's missed or it's empty.
        pub fn endFrame(t: *Self) void {
            t.lock.lock();
            defer t.lock.unlock();
            t.stepOthers();
            if (!t.isOn()) return;
            const f = t.frame orelse return;
            // A game can show the same picture again without drawing it
            if (f.commands.items.len == 0 and f.missed == 0) return;
            t.tries += 1;
            t.settleOthers();
            if (f.missed != 0 and t.tries < most_tries) return t.clear(f);
            t.is_on.store(false, .monotonic);
            t.clock = null;
            if (t.spots) |s| {
                const ours: Ours = .enter();
                defer ours.leave();
                s.finish() catch |err| {
                    std.log.scoped(.render).warn("what each draw wrote is lost: {t}", .{err});
                    return t.dropSpots();
                };
                s.lists.retain();
                const lists = s.lists;
                t.dropSpots();
                t.lists = lists;
            }
        }

        /// To take the next.
        fn clear(t: *Self, f: *Frame) void {
            if (t.spots) |s| {
                const ours: Ours = .enter();
                defer ours.leave();
                s.clear() catch |err| std.log.scoped(.render).debug("can't empty the lists of what draws write: {t}", .{err});
            }
            if (t.saving) |*s| {
                for (f.commands.items) |*c| for ([_][]const Frame.Copy{ c.before, c.copies }) |all| for (all) |x| s.copies.drop(x.number);
                s.fresh.clearRetainingCapacity();
            }
            f.clear();
        }

        pub fn getClock(t: *Self) ?*Clock {
            t.lock.lock();
            defer t.lock.unlock();
            return t.clock;
        }
    };
}
