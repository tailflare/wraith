//! What the game last set its controllers' motors to, so they can be stopped and given back.

const std = @import("std");
const os = @import("lib_os");
const input = @import("root.zig");

const log = std.log.scoped(.input);

/// `set` runs `Object`'s motors at a `Value`, whose default is still.
pub fn Motors(comptime Object: type, comptime Value: type, comptime set: fn (*Object, Value) void) type {
    return struct {
        const Self = @This();

        const One = struct {
            /// Has a reference.
            object: *Object,

            value: Value,
        };

        a: std.mem.Allocator,

        /// Held while they're set, so the last one's what they run at.
        lock: os.sync.Mutex = .{},

        stopped: bool = false,
        all: std.ArrayList(One) = .empty,

        pub fn deinit(m: *Self) void {
            for (m.all.items) |x| _ = x.object.Release();
            m.all.deinit(m.a);
        }

        /// What to set in place of the game's `value`. Under `lock`.
        pub fn heard(m: *Self, object: *Object, value: Value) Value {
            m.save(object, value) catch |err| log.warn("can't give the game its vibration back later: {t}", .{err});
            return if (m.stopped) .{} else value;
        }

        fn save(m: *Self, object: *Object, value: Value) !void {
            for (m.all.items) |*x| if (x.object == object) {
                x.value = value;
                return;
            };
            try m.all.append(m.a, .{ .object = object, .value = value });
            _ = object.AddRef();
        }

        pub fn stop(m: *Self, on: bool) void {
            m.lock.lock();
            defer m.lock.unlock();
            if (m.stopped == on) return;
            m.stopped = on;
            input.bypass.begin();
            defer input.bypass.end();
            for (m.all.items) |x| set(x.object, if (on) .{} else x.value);
        }
    };
}

const tests = struct {
    const Pad = struct {
        refs: u32 = 1,
        speed: u32 = 0,

        fn AddRef(p: *Pad) u32 {
            p.refs += 1;
            return p.refs;
        }

        fn Release(p: *Pad) u32 {
            p.refs -= 1;
            return p.refs;
        }

        fn run(p: *Pad, v: Speed) void {
            p.speed = v.speed;
        }
    };

    const Speed = struct { speed: u32 = 0 };

    test "motors stop, and then run as the game last set them" {
        const testing = std.testing;
        var pads: [2]Pad = .{ .{}, .{} };
        {
            var m: Motors(Pad, Speed, Pad.run) = .{ .a = testing.allocator };
            defer m.deinit();
            try testing.expectEqual(5, m.heard(&pads[0], .{ .speed = 5 }).speed);
            pads[0].speed = 5;
            m.stop(true);
            try testing.expectEqual(0, pads[0].speed);
            try testing.expectEqual(0, m.heard(&pads[0], .{ .speed = 7 }).speed);
            try testing.expectEqual(0, m.heard(&pads[1], .{ .speed = 9 }).speed);
            m.stop(false);
            try testing.expectEqual(7, pads[0].speed);
            try testing.expectEqual(9, pads[1].speed);
            try testing.expectEqual(2, pads[0].refs);
        }
        for (pads) |p| try testing.expectEqual(1, p.refs);
    }
};

test {
    _ = tests;
}
