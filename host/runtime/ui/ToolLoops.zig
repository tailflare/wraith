//! Each tool's frame counts, by owner and key. They outlive the tool, and continue if it's made again.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Loop = @import("../time/Loop.zig");
const W = wraith.Wraith;

const ToolLoops = @This();

pub const One = struct {
    in: *ToolLoops,
    loop: Loop,
    id: []const u8,

    /// How many tools use it, at most one except while it's remade. Guarded by `lock`.
    open: u32 = 0,
};

a: std.mem.Allocator,
lock: os.sync.Mutex = .{},
all: std.ArrayList(*One) = .empty,

/// Once no plugin's left.
pub fn deinit(s: *ToolLoops) void {
    for (s.all.items) |x| {
        s.a.free(x.id);
        s.a.destroy(x);
    }
    s.all.deinit(s.a);
}

/// Adds `owner`'s tool `title`, with a unique `id`. Call `close` when the tool is gone.
pub fn open(s: *ToolLoops, id: []const u8, owner: []const u8, title: []const u8) error{OutOfMemory}!*One {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |x| if (std.mem.eql(u8, x.id, id)) {
        x.open += 1;
        return x;
    };
    try s.all.ensureUnusedCapacity(s.a, 1);
    const record = try usage.timing.find(owner, .frame, title);
    const node = try record.top();
    const x = try s.a.create(One);
    errdefer s.a.destroy(x);
    x.* = .{ .in = s, .loop = .{ .node = node }, .id = try s.a.dupe(u8, id), .open = 1 };
    s.all.appendAssumeCapacity(x);
    return x;
}

pub fn close(s: *ToolLoops, x: *One) void {
    s.lock.lock();
    defer s.lock.unlock();
    x.open -= 1;
}

/// `game`, then each tool's, in `a`.
pub fn list(s: *ToolLoops, a: std.mem.Allocator, game: W.FrameLoop) error{OutOfMemory}![]W.FrameLoop {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(W.FrameLoop) = try .initCapacity(a, 1 + s.all.items.len);
    out.appendAssumeCapacity(game);
    for (s.all.items) |x| if (x.open > 0) out.appendAssumeCapacity(x.loop.info(x.loop.messages.load(.monotonic)));
    return out.items;
}
