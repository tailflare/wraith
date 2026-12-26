//! What draws are drawn into again to tell which pixels they write, without compute shaders. Each has a draw per channel, 1 where it wrote nothing. On the thread that shows frames.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Shared = @import("Shared.zig");
const Adder = @import("d3d11/Adder.zig");

const Lists = root.Lists;
const log = std.log.scoped(.render);
const Failure = root.Failure;

/// How many can be on their way before the game waits for one.
const most_sent = 16;

/// Of depths, as each draw has its own.
const most_depths = 4;

/// How many draws one has.
pub const channels = Adder.channels;

pub const Shape = @import("d3d11/Spots.zig").Shape;

/// `Target` is what one's drawn into. Its `share(device)` gives a copy.
pub fn Canvases(comptime Device: type, comptime Target: type) type {
    return struct {
        const Self = @This();

        device: *Device,
        adder: *Adder,

        /// One of each shape there's been.
        all: std.ArrayList(*Canvas) = .empty,

        /// Whether it's been logged that a device is lost.
        is_told: bool = false,

        pub const Canvas = struct {
            shape: Shape,
            target: Target,

            adding: [channels]Lists.Adding = undefined,

            /// How many draws it has, so also the next one's channel.
            count: usize = 0,
        };

        pub fn create(d: *Device, room: Lists.Room) root.Error!Self {
            return .{ .device = d, .adder = try .create(d.a, room) };
        }

        pub fn deinit(s: *Self) void {
            for (s.all.items) |c| {
                c.target.deinit();
                s.device.a.destroy(c);
            }
            s.all.deinit(s.device.a);
            s.adder.destroy();
        }

        pub fn lists(s: *const Self) *Lists {
            return s.adder.spots.lists;
        }

        /// Empties the lists, for another frame.
        pub fn clear(s: *Self) Failure!void {
            for (s.all.items) |c| c.count = 0;
            try s.adder.clear();
        }

        /// Where the next draw into a target of this shape goes, in channel `count`. Clear it to 1 if that's the first.
        pub fn next(s: *Self, shape: Shape) root.Error!*Canvas {
            const c = for (s.all.items) |c| {
                if (std.meta.eql(c.shape, shape)) break c;
            } else c: {
                const a = s.device.a;
                try s.all.ensureUnusedCapacity(a, 1);
                const c = try a.create(Canvas);
                errdefer a.destroy(c);
                c.* = .{ .shape = shape, .target = try .init(s.device, &shape) };
                s.all.appendAssumeCapacity(c);
                break :c c;
            };
            c.adding[c.count] = try s.lists().add(shape.width, shape.height, 1);
            return c;
        }

        /// The draw is in it now.
        pub fn drew(s: *Self, c: *Canvas) root.Error!Lists.Added {
            const added = c.adding[c.count].added;
            c.count += 1;
            if (c.count == channels) s.send(c) catch |err| return s.failed(err);
            return added;
        }

        /// Adds what a draw wrote of a depth, from that after it and `before`, which it owns from here.
        pub fn compare(s: *Self, shape: Shape, after: *Shared, before: *Shared) root.Error!Lists.Added {
            const adding = gives: {
                errdefer for ([_]*Shared{ after, before }) |x| x.release();
                const sent = try s.device.send();
                for ([_]*Shared{ after, before }) |x| s.device.shares.sent(x, sent);
                const adding = try s.lists().add(shape.width, shape.height, shape.samples);
                try s.adder.compare(after, before, adding);
                break :gives adding;
            };
            s.settle(most_depths) catch |err| return s.failed(err);
            return adding.added;
        }

        fn send(s: *Self, c: *Canvas) root.Error!void {
            const count = c.count;
            c.count = 0;
            {
                const x = try c.target.share(s.device);
                errdefer x.release();
                s.device.shares.sent(x, try s.device.send());
                try s.adder.give(x, c.adding[0..count]);
            }
            try s.settle(most_sent);
        }

        /// Waits until there are fewer than `most` on their way.
        fn settle(s: *Self, most: usize) root.Error!void {
            const d = s.device;
            const waiting = &s.adder.canvases;
            while (true) {
                if (@hasDecl(Device, "can_only_wait")) {
                    if (waiting.items.len >= most) if (s.adder.oldest()) |x| try d.shares.arrive(d, x);
                } else try d.step();
                try s.adder.step();
                if (waiting.items.len < most) return;
                os.thread.sleepMs(0);
            }
        }

        /// Gives `err`, logging whose device is lost if one is.
        fn failed(s: *Self, err: root.Error) root.Error {
            if (err != error.DeviceLost or s.is_told) return err;
            s.is_told = true;
            const why = s.adder.lostBy();
            const draws = s.lists().draws;
            if (why == 0) log.warn("the game's device is lost after {d} draws", .{draws}) else log.warn("our device that adds what draws write is lost after {d} draws, with {d} canvases on their way: 0x{X}", .{ draws, s.adder.canvases.items.len, why });
            return err;
        }

        /// The frame's over, so all of it's added and read.
        pub fn finish(s: *Self) root.Error!void {
            s.finishAll() catch |err| return s.failed(err);
        }

        fn finishAll(s: *Self) root.Error!void {
            for (s.all.items) |c| if (c.count != 0) try s.send(c);
            try s.settle(1);
            try s.adder.finish();
        }
    };
}
