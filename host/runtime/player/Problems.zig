//! Problems from the last check of the project's files. Any thread.

const std = @import("std");
const os = @import("lib_os");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const W = wraith.Wraith;
const List = wraith.skry.ConstSlice(W.FileProblem);

const Problems = @This();

lock: os.sync.Mutex = .{},

/// Owns `list`.
arena: std.heap.ArenaAllocator,

list: List = .empty,

changes: os.atomic.Value(u32) = .init(1),

checker: ?Checker = null,

pub const Checker = struct {
    ctx: *anyopaque,

    /// The problems `path` would have with `text` in it, in `a`.
    check: *const fn (ctx: *anyopaque, a: std.mem.Allocator, path: []const u8, text: []const u8) error{ OutOfMemory, NotFound }![]const W.FileProblem,

    /// Plugins the files use without depending on them, in `a`.
    uses: *const fn (ctx: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}![]const W.Dependency,
};

pub fn init(a: std.mem.Allocator) Problems {
    return .{ .arena = .init(a) };
}

pub fn deinit(p: *Problems) void {
    p.arena.deinit();
}

pub fn set(p: *Problems, now: []const W.FileProblem) error{OutOfMemory}!void {
    p.lock.lock();
    defer p.lock.unlock();
    if (now.len == 0 and p.list.len == 0) return;
    p.list = .empty;
    _ = p.arena.reset(.retain_capacity);
    defer _ = p.changes.fetchAdd(1, .release);
    p.list = try copied(p.arena.allocator(), List.from(now));
}

pub fn get(p: *Problems, a: std.mem.Allocator) error{OutOfMemory}!List {
    p.lock.lock();
    defer p.lock.unlock();
    return copied(a, p.list);
}
