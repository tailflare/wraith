//! When the GPU gets to marks in what the game draws, by queries, for D3D9, D3D11 and OpenGL.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const pending = @import("pending.zig");

const Error = root.Error;
const Failure = root.Failure;

/// `Queries` is an API's. Its `told(query, device)` is null till it's there. Its `Speed` tells how fast they count, 0 if they can't be compared.
pub fn Timing(comptime Device: type, comptime Queries: type) type {
    return struct {
        const Query = Queries.Query;
        const Speed = Queries.Speed;

        pub const Clock = struct {
            device: *Device,

            /// For what follows, as a game can record on any thread.
            lock: os.sync.Mutex = .{},

            marks: std.ArrayList(Query) = .empty,

            /// Null until `begin`.
            speed: ?Speed = null,

            pub fn create(d: *Device) Error!*Clock {
                if (@hasDecl(Queries, "isSupported") and !Queries.isSupported(d)) return error.Unsupported;
                const c = try d.a.create(Clock);
                c.* = .{ .device = d };
                return c;
            }

            pub fn destroy(c: *Clock) void {
                c.clear();
                c.marks.deinit(c.device.a);
                c.device.a.destroy(c);
            }

            fn clear(c: *Clock) void {
                Queries.drop(c.device, c.marks.items);
                c.marks.clearRetainingCapacity();
                if (c.speed) |*s| {
                    s.end(c.device);
                    s.drop();
                }
                c.speed = null;
            }

            /// Forgets what's been marked. What's marked from here on can be read.
            pub fn begin(c: *Clock) Failure!void {
                c.lock.lock();
                defer c.lock.unlock();
                c.clear();
                c.speed = try .begin(c.device);
            }

            /// Marks where `on` is now. Null if it can't be. On the thread the game draws there on.
            pub fn mark(c: *Clock, on: Queries.On) ?u32 {
                const q, const i = add: {
                    c.lock.lock();
                    defer c.lock.unlock();
                    if (c.speed == null) return null;
                    c.marks.ensureUnusedCapacity(c.device.a, 1) catch return null;
                    const q = Queries.make(c.device) catch return null;
                    c.marks.appendAssumeCapacity(q);
                    break :add .{ q, @as(u32, @intCast(c.marks.items.len - 1)) };
                };
                Queries.mark(q, c.device, on);
                return i;
            }

            /// Reads those `marked`, whose lists have been run. Nothing's marked after, until `begin`.
            pub fn read(c: *Clock, marked: []const u32) Error!*Times {
                const d = c.device;
                c.lock.lock();
                defer c.lock.unlock();
                const speed = c.speed orelse return error.Failed;
                try d.timings.ensureUnusedCapacity(d.a, 1);
                const t = try d.a.create(Times);
                errdefer d.a.destroy(t);
                const which = try d.a.dupe(u32, marked);
                errdefer d.a.free(which);
                const nanos = try d.a.alloc(u64, c.marks.items.len);
                errdefer d.a.free(nanos);
                @memset(nanos, 0);
                const marks = try c.marks.toOwnedSlice(d.a);
                speed.end(d);
                c.speed = null;
                t.* = .{ .a = d.a, .device = d, .thread = os.thread.currentId(), .speed = speed, .marks = marks, .marked = which, .nanos = nanos };
                d.timings.appendAssumeCapacity(t);
                return t;
            }
        };

        /// A `Clock`'s, on their way. They get there in the device's `step`.
        pub const Times = struct {
            /// The device's reference, and whoever asked for it.
            refs: os.atomic.RefCount(u32) = .init(2),
            a: std.mem.Allocator,

            /// Good until it's done, on `thread`, which is the device's.
            device: *Device,
            thread: u32,

            is_done: os.atomic.Value(bool) = .init(false),
            done: os.sync.Signal = .{},
            is_dropped: os.atomic.Value(bool) = .init(false),

            /// The device's until it's done, as are the rest. Null once it's closed.
            speed: ?Speed,

            marks: []Query,
            marked: []const u32,

            /// By their numbers, 0 for those that aren't in `marked`.
            nanos: []u64,

            failure: ?Failure = null,

            pub fn look(t: *Times) void {
                if (t.is_done.load(.monotonic)) return;
                const d = t.device;
                // It ended after all of them
                const speed = (t.speed.?.get(d) catch |err| return t.close(err)) orelse return;
                if (speed == 0) return t.close(error.Failed);
                for (t.marked) |i| {
                    if (t.nanos[i] != 0) continue;
                    const ticks = (Queries.told(t.marks[i], d) catch |err| return t.close(err)) orelse return;
                    t.nanos[i] = @intCast(@as(u128, ticks) * std.time.ns_per_s / speed);
                }
                t.finish(null);
            }

            pub fn close(t: *Times, failure: Failure) void {
                t.finish(failure);
            }

            fn finish(t: *Times, failure: ?Failure) void {
                const speed = t.speed orelse return;
                speed.drop();
                t.speed = null;
                Queries.drop(t.device, t.marks);
                t.failure = failure;
                t.is_done.store(true, .release);
                t.done.set();
            }

            pub fn release(t: *Times) void {
                if (!t.refs.release()) return;
                t.a.free(t.marks);
                t.a.free(t.marked);
                t.a.free(t.nanos);
                t.a.destroy(t);
            }

            pub fn isDone(t: *const Times) bool {
                return t.is_done.load(.acquire);
            }

            /// See `pending.wait`.
            pub fn wait(t: *Times, ms: u32) bool {
                return pending.wait(t, ms);
            }

            /// By their numbers, in nanoseconds. Once they're there, allocated with `a`.
            pub fn get(t: *Times, a: std.mem.Allocator) Error![]u64 {
                if (t.failure) |x| return x;
                return a.dupe(u64, t.nanos);
            }

            pub fn drop(t: *Times) void {
                t.is_dropped.store(true, .release);
                t.release();
            }
        };
    };
}
