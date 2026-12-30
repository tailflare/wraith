//! A plugin's long job, shown in tools while it runs.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Answers = @import("game/Answers.zig");
const Things = @import("Things.zig");
const W = wraith.Wraith;

const Progress = @This();

const gpa = usage.heap.named("progress");

thing: Things.Thing,
title: []const u8,

// Under the list's lock
node: std.DoublyLinkedList.Node = .{},
done: u64 = 0,
total: ?u64 = null,

/// Every plugin's, the oldest first.
pub const All = struct {
    lock: os.sync.Mutex = .{},
    list: std.DoublyLinkedList = .{},

    /// Their text is copied, as they can end any time.
    pub fn get(x: *All) error{OutOfMemory}![]const W.ProgressInfo {
        const a = try Answers.fresh();
        x.lock.lock();
        defer x.lock.unlock();
        const out = try a.alloc(W.ProgressInfo, x.list.len());
        var next = x.list.first;
        for (out) |*to| {
            const p: *Progress = @alignCast(@fieldParentPtr("node", next.?));
            next = p.node.next;
            to.* = .{
                .plugin = .from(try a.dupe(u8, p.thing.things.id)),
                .title = .from(try a.dupe(u8, p.title)),
                .done = p.done,
                .total = .from(p.total),
            };
        }
        return out;
    }
};

pub fn create(things: *Things, title: []const u8) error{ OutOfMemory, Closing }!*Progress {
    const p = try gpa.create(Progress);
    errdefer gpa.destroy(p);
    p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .title = try gpa.dupe(u8, title) };
    errdefer gpa.free(p.title);
    const all = &things.display.progress;
    all.lock.lock();
    defer all.lock.unlock();
    try things.add(&p.thing);
    all.list.append(&p.node);
    return p;
}

pub fn set(p: *Progress, done: u64, total: ?u64) void {
    const all = &p.thing.things.display.progress;
    all.lock.lock();
    defer all.lock.unlock();
    p.done = done;
    p.total = total;
}

pub fn drop(p: *Progress) void {
    p.thing.drop();
}

fn end(t: *Things.Thing) void {
    const p = t.as(Progress);
    const all = &t.things.display.progress;
    all.lock.lock();
    defer all.lock.unlock();
    all.list.remove(&p.node);
}

fn destroy(t: *Things.Thing) void {
    const p = t.as(Progress);
    gpa.free(p.title);
    gpa.destroy(p);
}

const tests = struct {
    const testing = std.testing;
    const Harness = @import("Harness.zig");

    test "what plugins work on is seen by all till it's dropped or they unload" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const theirs: W.Tasks = .from(&h.plugins[0].tasks);
        const ours: W.Tasks = .from(&h.plugins[1].tasks);
        const one = theirs.progress("Listing assets");
        const two = theirs.progress("Reading names");
        defer two.drop();
        one.set(3, 10);
        {
            const all = ours.allProgress();
            try testing.expectEqual(2, all.len);
            try testing.expectEqualStrings("Listing assets", all[0].title.slice());
            try testing.expectEqual(3, all[0].done);
            try testing.expectEqual(10, all[0].total.get());
            try testing.expectEqual(null, all[1].total.get());
        }
        one.drop();
        try testing.expectEqual(1, ours.allProgress().len);
        h.plugins[0].tasks.cancel();
        h.plugins[0].things.close();
        try testing.expectEqual(0, ours.allProgress().len);
        try testing.expect(theirs.progress("More").table == null);
    }
};

test {
    _ = tests;
}
