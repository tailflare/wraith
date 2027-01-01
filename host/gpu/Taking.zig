//! Captures a frame, with copies of what each pass writes if asked for.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("root.zig");
const Frame = @import("Frame.zig");
const Textures = @import("Textures.zig");

const Counter = os.atomic.Value(u32);

/// Frames to try before giving an incomplete one.
const most_tries = 8;

pub const With = struct {
    pictures: bool = true,

    /// Longest side of the copies of what passes read, in pixels, or 0 for full size.
    side: u32 = 0,

    spots: bool = false,

    room: gpu.Lists.Room = .{},
};

/// Marks calls as ours, so they aren't taken for the game's.
const Ours = struct {
    fn enter() Ours {
        _ = root.ours.enter();
        return .{};
    }

    fn leave(_: Ours) void {
        _ = root.ours.leave();
    }
};

/// `Clock` times the frame, `Device` copies, and `Spots` records which pixels draws write.
pub fn Taking(comptime Clock: type, comptime Device: type, comptime Spots: type) type {
    return struct {
        const Self = @This();

        /// The game can draw on several queues, each with a device of ours.
        const has_queues = @hasDecl(Device, "like");

        a: std.mem.Allocator,

        is_on: os.atomic.Value(bool) = .init(false),

        /// Guards the fields below.
        lock: os.sync.Mutex = .{},

        /// The frame being captured, or a finished one if `is_on` is false.
        frame: ?*Frame = null,

        clock: ?*Clock = null,

        /// For making copies, if asked for.
        saving: ?Saving = null,

        spots: ?*Spots = null,

        /// For the game's other queues. Dropped with the device of the one that shows frames.
        others: std.ArrayList(*Device) = .empty,

        /// Until `takeLists`.
        lists: ?*gpu.Lists = null,

        tries: u32 = 0,

        /// The last frame's number, 0 for none.
        number: Counter = .init(0),

        /// A target's contents as a pass ends, or why it couldn't be copied.
        pub const Copy = struct { it: gpu.Error!*gpu.Shared, why: gpu.Unsupported = .not_2d };

        pub const Saving = struct {
            /// Must outlive this.
            device: *Device,

            /// The thread that shows frames.
            thread: u32,

            /// By number, from commands in the frame or in lists that may still run.
            copies: Copies = .{},

            last: u32 = 0,

            /// Each texture's write count when it was last copied.
            fresh: std.hash_map.Auto(u64, u32) = .empty,

            pictures: bool,

            side: u32 = 0,

            /// Takes ownership of `copy`. `none` if out of memory.
            pub fn add(s: *Saving, a: std.mem.Allocator, copy: Copy) u32 {
                s.copies.all.put(a, s.last, copy) catch {
                    if (copy.it) |c| c.release() else |_| {}
                    return Frame.none;
                };
                defer s.last += 1;
                return s.last;
            }

            /// Copies what the commands from `first` on read, if it changed since.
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
                    }
                }
            }

            /// Null if it hasn't changed since the last copy.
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

            /// The smallest level that's big enough. A target's others may not be filled.
            fn levelOf(s: *const Saving, seen: *Textures, handle: u64) u32 {
                if (s.side == 0) return 0;
                const what, _ = seen.describe(handle) orelse return 0;
                return if (what.target) 0 else gpu.levelFor(what.size.width, what.size.height, what.levels, s.side);
            }

            fn wrote(s: *Saving, a: std.mem.Allocator, seen: *Textures, handle: u64) error{OutOfMemory}!void {
                try s.fresh.put(a, handle, seen.writesOf(handle) orelse return);
            }

            /// Fails if another copy would leave the game too little memory.
            pub fn room() error{OutOfMemory}!void {
                if (os.memory.isShort()) return error.OutOfMemory;
            }
        };

        /// By the numbers in the frame's commands.
        pub const Copies = struct {
            all: std.hash_map.Auto(u32, Copy) = .empty,

            pub fn deinit(c: *Copies, a: std.mem.Allocator) void {
                var it = c.all.valueIterator();
                while (it.next()) |x| if (x.it) |copied| copied.release() else |_| {}
                c.all.deinit(a);
            }

            pub fn get(c: *Copies, number: u32) ?*gpu.Shared {
                const x = c.all.getPtr(number) orelse return null;
                return x.it catch null;
            }

            pub fn replace(c: *Copies, number: u32, by: Copy) void {
                if (c.all.getPtr(number)) |x| {
                    // The new copy may reuse the old one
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

        /// The capture a list starting now belongs to, 0 for none.
        pub fn current(t: *const Self) u32 {
            return if (t.is_on.load(.acquire)) t.number.load(.monotonic) else 0;
        }

        /// Captures the next whole frame. `clock` and `device` must outlive it. False if one is under way. Only on the thread that shows frames.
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

        /// Needs the lock.
        fn dropOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| d.release();
            t.others.clearAndFree(t.a);
        }

        /// Our device for `queue`, made the first time. Needs the lock.
        pub fn deviceOn(t: *Self, queue: anytype) gpu.Failure!*Device {
            const first = t.saving.?.device;
            if (first.queue == queue) return first;
            const ours: Ours = .enter();
            defer ours.leave();
            // The lists are emptied on the first queue, which this one doesn't wait for
            if (t.spots) |s| if (!s.settle()) std.log.scoped(.render).warn("the queue that shows frames is behind another, so some of what each draw wrote can be missing", .{});
            for (t.others.items) |d| if (d.queue == queue) return d;
            try t.others.ensureUnusedCapacity(t.a, 1);
            const d = try first.like(queue);
            t.others.appendAssumeCapacity(d);
            return d;
        }

        /// Call after submitting recorded work to `queue`, so we can tell when it's done.
        pub fn sent(t: *Self, queue: anytype) void {
            if (!t.isOn()) return;
            t.lock.lock();
            defer t.lock.unlock();
            for (t.others.items) |d| if (d.queue == queue) {
                const ours: Ours = .enter();
                defer ours.leave();
                d.follow() catch |err| std.log.scoped(.render).warn("can't tell when another queue's done: {t}", .{err});
            }
        }

        /// Needs the lock.
        fn stepOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| d.step() catch |err| if (err != error.DeviceLost) std.log.scoped(.render).warn("what's copied on another of the game's queues is lost: {t}", .{err});
        }

        /// Waits for the work given to `others`, as the first queue may not. Needs the lock.
        fn settleOthers(t: *Self) void {
            if (!has_queues) return;
            const ours: Ours = .enter();
            defer ours.leave();
            for (t.others.items) |d| if (!d.settle()) std.log.scoped(.render).warn("another of the game's queues isn't done with the frame, so some of its pictures can be older", .{});
        }

        /// Needs the lock.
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

        /// The spots a list starting now adds to. The caller drops them.
        pub fn holdSpots(t: *Self) ?*Spots {
            t.lock.lock();
            defer t.lock.unlock();
            const s = t.spots orelse return null;
            return s.hold();
        }

        /// From the frame just `taken`. The caller releases them.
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

        pub fn isSaving(t: *Self) bool {
            t.lock.lock();
            defer t.lock.unlock();
            return if (t.saving) |*s| s.pictures else false;
        }

        /// The finished frame, if ready. The caller owns it. Any thread.
        pub fn taken(t: *Self) ?*Frame {
            t.lock.lock();
            defer t.lock.unlock();
            if (t.isOn()) return null;
            defer t.frame = null;
            return t.frame;
        }

        /// From the frame just `taken`. The caller calls `deinit`. Only on the thread that shows frames.
        pub fn copies(t: *Self, f: *const Frame) error{OutOfMemory}!Copies {
            t.lock.lock();
            defer t.lock.unlock();
            const s = if (t.saving) |*x| x else return .{};
            try s.copies.keepShown(t.a, f);
            defer t.saving = null;
            s.fresh.deinit(t.a);
            // The other queues are done, so their copies are ready
            if (!has_queues) return s.copies;
            var it = s.copies.all.valueIterator();
            while (it.next()) |x| if (x.it) |copied| {
                for (t.others.items) |d| d.shares.sent(copied, d.sent);
            } else |_| {}
            return s.copies;
        }

        pub fn isAny(t: *Self) bool {
            t.lock.lock();
            defer t.lock.unlock();
            return t.frame != null;
        }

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

        /// Ends the capture, unless the frame is incomplete or empty.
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
