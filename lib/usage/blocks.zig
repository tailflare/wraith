//! Like Zig's `smp_allocator`, but far from any module's code, so scripts can have what's free near it.

const std = @import("std");
const atomic = @import("lib_atomic");
const os = @import("lib_os");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const PageAllocator = std.heap.PageAllocator;

/// Smaller allocations are cut from one of these, by size, and it's never returned.
pub const size = 64 << 10;

const smallest = std.math.log2(@sizeOf(usize));
const classes = std.math.log2(size) - smallest;

/// A share of what's free, usually one thread's.
const Share = struct {
    lock: atomic.SpinLock align(std.atomic.cache_line) = .{},

    /// Where each class is up to in its block, at a multiple of `size` if it's used up.
    next: [classes]usize = @splat(0),

    /// Each class's first freed one, which starts with the next.
    freed: [classes]usize = @splat(0),

    inline fn take(s: *Share, class: usize) ?[*]u8 {
        const first = s.freed[class];
        if (first != 0) {
            @branchHint(.likely);
            s.freed[class] = @as(*const usize, @ptrFromInt(first)).*;
            return @ptrFromInt(first);
        }
        const at = s.next[class];
        if (at % size == 0) return null;
        s.next[class] = at + slotOf(class);
        return @ptrFromInt(at);
    }
};

var shares: [128]Share = @splat(.{});
threadlocal var current: u32 = 0;
var used: atomic.Value(u32) = .init(0);

/// As many as there are processors.
fn count() u32 {
    const known = used.load(.monotonic);
    if (known != 0) return known;
    const n: u32 = @intCast(@min(std.Thread.getCpuCount() catch shares.len, shares.len));
    used.store(n, .monotonic);
    return n;
}

inline fn lockOne() *Share {
    const s = &shares[current];
    if (s.lock.tryLock()) {
        @branchHint(.likely);
        return s;
    }
    return lockNext();
}

noinline fn lockNext() *Share {
    const n = count();
    var at = current;
    while (true) {
        at = (at + 1) % n;
        if (shares[at].lock.tryLock()) {
            current = at;
            return &shares[at];
        }
        atomic.spinLoopHint();
    }
}

fn slotOf(class: usize) usize {
    return @as(usize, 1) << @intCast(class + smallest);
}

fn classOf(len: usize, alignment: Alignment) usize {
    return @max(@bitSizeOf(usize) - @clz(len - 1), @backingInt(alignment), smallest) - smallest;
}

/// Whole pages, far away if there's room.
pub fn map(len: usize, alignment: Alignment) ?[*]u8 {
    return os.memory.allocFar(len, alignment.toByteUnits()) orelse PageAllocator.map(len, alignment);
}

/// Only whole pages.
pub const paged: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
            return map(len, alignment);
        }
    }.f,
    .resize = PageAllocator.vtable.resize,
    .remap = PageAllocator.vtable.remap,
    .free = PageAllocator.vtable.free,
} };

pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const class = classOf(len, alignment);
    if (class >= classes) {
        @branchHint(.unlikely);
        return map(len, alignment);
    }
    const first = lockOne();
    if (first.take(class)) |p| {
        @branchHint(.likely);
        first.lock.unlock();
        return p;
    }
    first.lock.unlock();
    // Another's may have one, before a new block
    const s = lockNext();
    defer s.lock.unlock();
    if (s.take(class)) |p| return p;
    const p = map(size, .fromByteUnits(size)) orelse return null;
    s.next[class] = @intFromPtr(p) + slotOf(class);
    return p;
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) bool {
    const class = classOf(memory.len, alignment);
    const wanted = classOf(to, alignment);
    if (class < classes) return wanted == class;
    return wanted >= classes and paged.rawResize(memory, alignment, to, ret);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) ?[*]u8 {
    return if (resize(undefined, memory, alignment, to, ret)) memory.ptr else null;
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
    const class = classOf(memory.len, alignment);
    if (class >= classes) return paged.rawFree(memory, alignment, ret);
    const s = lockOne();
    defer s.lock.unlock();
    @as(*usize, @ptrCast(@alignCast(memory.ptr))).* = s.freed[class];
    s.freed[class] = @intFromPtr(memory.ptr);
}

const tests = struct {
    /// As it's used, so its pages are known.
    const recorded = @import("pages.zig").small;

    test "threads share it, and what one frees another gets" {
        const Worker = struct {
            fn run(failed: *atomic.Value(bool), seed: u8) void {
                var all: [64][]u8 = @splat(&.{});
                for (0..4000) |i| {
                    const x = &all[(i * 7) % all.len];
                    for (x.*) |b| if (b != seed) failed.store(true, .monotonic);
                    if (x.len > 0) recorded.free(x.*);
                    x.* = recorded.alloc(u8, 1 + (i * 37) % 3000) catch return failed.store(true, .monotonic);
                    @memset(x.*, seed);
                }
                for (all) |x| recorded.free(x);
            }
        };
        var failed: atomic.Value(bool) = .init(false);
        var threads: [8]std.Thread = undefined;
        for (&threads, 1..) |*t, i| t.* = try .spawn(.{}, Worker.run, .{ &failed, @as(u8, @intCast(i)) });
        for (threads) |t| t.join();
        try std.testing.expect(!failed.load(.monotonic));
    }

    test "nothing it has is near a module" {
        if (os.memory.near_reaches_all) return error.SkipZigTest;
        for ([_]usize{ 8, 5000, size, 10 * size }) |len| {
            const got = try recorded.alloc(u8, len);
            defer recorded.free(got);
            const at = @intFromPtr(got.ptr);
            const main = os.module.mainBase();
            try std.testing.expect((if (at > main) at - main else main - at) > os.memory.near_range);
        }
    }
};

test {
    _ = tests;
}
