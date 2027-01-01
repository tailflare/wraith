//! A panel's copy of the scene, taken on a task, as that's slow with thousands of entities.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const W = wraith.Wraith;

/// Least seconds between copies while the scene changes.
const every = 0.25;

/// `T` starts as `.{}`, and `take(a, scene, view, options)` fills it. Can't move once followed.
pub fn Copying(comptime T: type) type {
    return struct {
        const Self = @This();

        api: W.Api,
        group: W.TaskGroup,

        both: [2]Copy,

        /// The copy in use, from `both`. The task writes the other.
        at: u1 = 0,

        /// The scene's `changes` when it was copied.
        changes: ?u64 = null,

        taken: f64 = 0,
        options: T.Options = undefined,
        state: atomic.Value(State) = .init(.idle),

        const State = enum(u8) { idle, taking, taken, failed };

        const Copy = struct { arena: std.heap.ArenaAllocator, it: T = .{}, changes: u64 = 0 };

        pub fn init(a: std.mem.Allocator, api: W.Api) Self {
            return .{ .api = api, .group = api.tasks().group(), .both = @splat(.{ .arena = .init(a) }) };
        }

        pub fn deinit(c: *Self) void {
            // Waits for the task
            c.group.drop();
            for (&c.both) |*one| one.arena.deinit();
        }

        /// Valid until `follow` returns true.
        pub fn now(c: *const Self) *const T {
            return &c.both[c.at].it;
        }

        /// Call each frame. True if there's a new copy.
        pub fn follow(c: *Self, options: T.Options) bool {
            const is_new = c.swap();
            if (c.state.load(.acquire) != .idle) return is_new;
            const time = c.api.time().real();
            const is_asked = c.changes != null and !std.meta.eql(options, c.options);
            if (c.changes != null and !is_asked and time - c.taken < every) return is_new;
            const v = c.api.scene().view();
            if (v.table == null) return is_new;
            const changes = v.changes();
            v.drop();
            if (c.changes == changes and !is_asked) return is_new;
            c.taken = time;
            c.options = options;
            c.state.store(.taking, .release);
            // The first is taken at once, so a panel never opens empty
            if (c.changes == null) {
                c.take();
                return c.swap();
            }
            if (!c.group.start(.init(c, take))) c.state.store(.idle, .release);
            return is_new;
        }

        fn swap(c: *Self) bool {
            switch (c.state.load(.acquire)) {
                .idle, .taking => return false,
                .failed => {
                    c.state.store(.idle, .release);
                    return false;
                },
                .taken => {
                    c.at = ~c.at;
                    c.changes = c.both[c.at].changes;
                    c.state.store(.idle, .release);
                    return true;
                },
            }
        }

        fn take(c: *Self) void {
            c.state.store(if (c.takeTo(&c.both[~c.at])) .taken else |_| .failed, .release);
        }

        fn takeTo(c: *Self, to: *Copy) !void {
            to.it = .{};
            _ = to.arena.reset(.retain_capacity);
            const scene = c.api.scene();
            const v = scene.view();
            if (v.table == null) return error.Closing;
            defer v.drop();
            to.changes = v.changes();
            to.it = try .take(to.arena.allocator(), scene, v, c.options);
        }
    };
}
