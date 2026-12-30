//! Plugins' `Wraith.Scope`s, and the one each task is in. New tasks inherit it.

const std = @import("std");
const atomic = @import("lib_atomic");
const usage = @import("lib_usage");
const Records = @import("lib_usage").Records;
const skry_rt = @import("skry_rt");
const Usage = @import("Usage.zig");
const W = @import("wraith").Wraith;

/// There for good once it's found, like the rest of `lib_usage`'s.
pub const Record = struct {
    owner: []const u8,
    name: []const u8,
    next: ?*Record = null,

    /// Found on first use, so a scope that's only used for its heap has no time.
    time: atomic.Value(?*usage.timing.Record) = .init(null),

    pub fn same(_: *const Record, _: *const Record) bool {
        return true;
    }

    pub fn api(r: *Record) W.Scope {
        return .from(r);
    }

    fn timing(r: *Record) ?*usage.timing.Record {
        if (r.time.load(.acquire)) |t| return t;
        const t = usage.timing.find(r.owner, .scope, r.name) catch return null;
        r.time.store(t, .release);
        return t;
    }

    // `Wraith.Scope`

    pub fn enter(r: *Record) W.Entered {
        defer set(r);
        const within = usage.timing.here();
        if (r.timing()) |t| if (t.in(within)) |n| usage.timing.set(n);
        return .{ .started = usage.timing.now(), .outer = @ptrCast(current()), .within = within };
    }

    pub fn leave(r: *Record, entered: W.Entered) void {
        const ns = usage.timing.now() -| entered.started;
        if (entered.within) |w| usage.timing.set(@ptrCast(@alignCast(w)));
        if (r.timing()) |t| t.add(ns);
        set(@ptrCast(@alignCast(entered.outer)));
    }

    pub fn heap(r: *Record) W.Heap {
        const found = usage.heap.find(r.owner, r.name) catch usage.heap.find(r.owner, "") catch return .none;
        return Usage.heapOf(found);
    }
};

var records: Records(Record) = .{};

/// `owner`'s called `name`.
pub fn find(owner: []const u8, name: []const u8) error{OutOfMemory}!*Record {
    return records.find(.{ .owner = owner, .name = name });
}

/// As the runtime's unloaded, before `lib_usage`'s.
pub fn releaseAll() void {
    records.deinit();
}

const In = struct { scope: ?*Record = null };

var each: skry_rt.task_local.TaskLocal(In) = .{};

fn current() ?*Record {
    const in = each.there() orelse return null;
    return in.scope;
}

/// The one this task's in, if it's `owner`'s.
pub fn currentOf(owner: []const u8) ?*Record {
    const r = current() orelse return null;
    return if (std.mem.eql(u8, r.owner, owner)) r else null;
}

/// This task's in `scope` from here, or in none.
pub fn set(scope: ?*Record) void {
    const in = (if (scope == null) each.there() else each.get()) orelse return;
    in.scope = scope;
}

/// Runs `function(ctx)` somewhere else, in this task's scope and timed as part of it.
pub fn Carried(comptime C: type, comptime function: fn (C) void) type {
    return struct {
        ctx: C,
        scope: ?*Record,
        within: *usage.timing.Node,

        pub fn init(ctx: C) @This() {
            return .{ .ctx = ctx, .scope = current(), .within = usage.timing.here() };
        }

        pub fn run(c: @This()) void {
            const was = current();
            defer set(was);
            set(c.scope);
            const within = usage.timing.here();
            defer usage.timing.set(within);
            usage.timing.set(c.within);
            function(c.ctx);
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "scopes nest, and are only their owner's" {
        defer skry_rt.releaseAll();
        const outer = try find("example.scopes", "outer");
        const inner = try find("example.scopes", "inner");
        try testing.expectEqual(outer, try find("example.scopes", "outer"));
        const a = outer.enter();
        const b = inner.enter();
        try testing.expectEqual(inner, currentOf("example.scopes"));
        try testing.expectEqual(null, currentOf("example.other"));
        inner.leave(b);
        try testing.expectEqual(outer, currentOf("example.scopes"));
        outer.leave(a);
        try testing.expectEqual(null, currentOf("example.scopes"));
        try testing.expectEqual(1, (try usage.timing.find("example.scopes", .scope, "inner")).get().calls);
    }
};

test {
    _ = tests;
}
