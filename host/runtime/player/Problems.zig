//! Problems in the project's files, from their last check. Any thread.

const std = @import("std");
const os = @import("lib_os");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const W = wraith.Wraith;
const List = wraith.skry.ConstSlice(W.FileProblem);

const Problems = @This();

lock: os.sync.Mutex = .{},

/// Has `list`.
arena: std.heap.ArenaAllocator,

list: List = .empty,

/// Goes up with `list`.
changes: os.atomic.Value(u32) = .init(1),

/// What can say what'd be wrong, while there is one.
checker: ?Checker = null,

pub const Checker = struct {
    ctx: *anyopaque,

    /// The problems `path` would have with `text` in it, allocated with `a`.
    check: *const fn (ctx: *anyopaque, a: std.mem.Allocator, path: []const u8, text: []const u8) error{ OutOfMemory, NotFound }![]const W.FileProblem,

    /// The plugins its files use that it doesn't depend on, allocated with `a`.
    uses: *const fn (ctx: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}![]const W.Dependency,
};

pub fn init(a: std.mem.Allocator) Problems {
    return .{ .arena = .init(a) };
}

pub fn deinit(p: *Problems) void {
    p.arena.deinit();
}

/// Copies `now`, in place of what there was.
pub fn set(p: *Problems, now: []const W.FileProblem) error{OutOfMemory}!void {
    p.lock.lock();
    defer p.lock.unlock();
    if (now.len == 0 and p.list.len == 0) return;
    p.list = .empty;
    _ = p.arena.reset(.retain_capacity);
    defer _ = p.changes.fetchAdd(1, .release);
    p.list = try copied(p.arena.allocator(), List.from(now));
}

/// Made with `a`.
pub fn get(p: *Problems, a: std.mem.Allocator) error{OutOfMemory}!List {
    p.lock.lock();
    defer p.lock.unlock();
    return copied(a, p.list);
}
