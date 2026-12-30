//! The games being started by `play`, and how far each is, for `starting`.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const C = @import("shared_commands").Commands;
const Changes = @import("Changes.zig");

const Starts = @This();

gpa: std.mem.Allocator,
changes: *Changes,

/// Guards what's below.
lock: os.sync.Mutex = .{},

/// Their makers'.
all: std.ArrayList(*Start) = .empty,

pub const Start = struct {
    starts: *Starts,

    /// The game's.
    id: []const u8,

    step: C.StartStep = .checking,

    pub fn to(s: *Start, step: C.StartStep) void {
        {
            s.starts.lock.lock();
            defer s.starts.lock.unlock();
            if (s.step == step) return;
            s.step = step;
        }
        s.starts.changes.mark(.starting);
    }

    pub fn end(s: *Start) void {
        {
            s.starts.lock.lock();
            defer s.starts.lock.unlock();
            const at = std.mem.findScalar(*Start, s.starts.all.items, s) orelse return;
            _ = s.starts.all.swapRemove(at);
        }
        s.starts.changes.mark(.starting);
    }
};

/// Once every start has ended.
pub fn deinit(s: *Starts) void {
    s.all.deinit(s.gpa);
}

/// `start` stays where it is until its `end`.
pub fn begin(s: *Starts, start: *Start) error{OutOfMemory}!void {
    {
        s.lock.lock();
        defer s.lock.unlock();
        try s.all.append(s.gpa, start);
    }
    s.changes.mark(.starting);
}

/// Settles `resolver` with how they are now.
pub fn answer(s: *Starts, resolver: rt.Resolver) void {
    s.lock.lock();
    defer s.lock.unlock();
    const a = rt.holding(&resolver);
    const list = a.alloc(C.Starting, s.all.items.len) catch return resolver.fail(.internal);
    for (s.all.items, list) |x, *out| out.* = .{ .id = .from(a.dupe(u8, x.id) catch return resolver.fail(.internal)), .step = x.step };
    rt.resolve(resolver, @import("wraith").skry.Slice(C.Starting).from(list));
}

const tests = struct {
    test "each step's told once" {
        var changes: Changes = .{ .gpa = std.testing.allocator };
        defer changes.deinit();
        var s: Starts = .{ .gpa = std.testing.allocator, .changes = &changes };
        defer s.deinit();
        var one: Start = .{ .starts = &s, .id = "steam.1" };
        try s.begin(&one);
        const begun = changes.change;
        one.to(.checking);
        try std.testing.expectEqual(begun, changes.change);
        one.to(.attaching);
        try std.testing.expectEqual(begun + 1, changes.change);
        one.end();
        try std.testing.expectEqual(0, s.all.items.len);
    }
};

test {
    _ = tests;
}
