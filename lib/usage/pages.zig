//! Tracks every heap's memory pages, so memory searches can skip them.

const std = @import("std");
const atomic = @import("lib_atomic");
const blocks = @import("blocks.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Pages are taken in no less than this, starting at a multiple of it.
const block = blocks.size;

pub const Span = struct { start: usize, len: usize };

/// Straight from pages, for what counts heaps and so can't be in one.
pub const allocator = Recorded(blocks.paged, 1).allocator;

/// `blocks`, which packs smaller allocations into blocks and never returns those. Each block starts with its first allocation.
pub const small = Recorded(blocks.allocator, block / 2 + 1).allocator;

var lock: atomic.SpinLock = .{};

/// By start.
var spans: std.ArrayList(Span) = .empty;

/// All current ones, allocated with `a`, which may be a heap.
pub fn copy(a: Allocator) error{OutOfMemory}![]Span {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(a);
    while (true) {
        {
            lock.lock();
            defer lock.unlock();
            if (out.capacity > spans.items.len) {
                out.appendSliceAssumeCapacity(spans.items);
                // Where they are's here too
                out.appendAssumeCapacity(.{ .start = @intFromPtr(spans.items.ptr), .len = spans.capacity * @sizeOf(Span) });
                break;
            }
        }
        // Outside the lock, as it may take pages itself
        try out.ensureTotalCapacity(a, out.capacity * 2 + 256);
    }
    return out.toOwnedSlice(a);
}

/// An allocator that gets its own pages for anything of at least `least`, and frees them right away. The rest go to `child`.
fn Recorded(comptime child: Allocator, comptime least: usize) type {
    return struct {
        const allocator: Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

        fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
            const p = child.rawAlloc(len, alignment, ret) orelse return null;
            if (@intFromPtr(p) % block == 0) taken(@intFromPtr(p), @max(len, block));
            return p;
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) bool {
            return child.rawResize(memory, alignment, to, ret);
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) ?[*]u8 {
            const p = child.rawRemap(memory, alignment, to, ret) orelse return null;
            if (p != memory.ptr) {
                if (isPages(memory.len, alignment)) given(@intFromPtr(memory.ptr));
                if (@intFromPtr(p) % block == 0) taken(@intFromPtr(p), @max(to, block));
            }
            return p;
        }

        fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
            // Remove them first, as someone else can get them as soon as they're free
            if (isPages(memory.len, alignment)) given(@intFromPtr(memory.ptr));
            child.rawFree(memory, alignment, ret);
        }

        fn isPages(len: usize, alignment: Alignment) bool {
            return @max(len, alignment.toByteUnits()) >= least;
        }
    };
}

/// Out of memory, it's only found by searches.
fn taken(start: usize, len: usize) void {
    lock.lock();
    defer lock.unlock();
    const i = place(start);
    if (i < spans.items.len and spans.items[i].start == start) {
        spans.items[i].len = @max(spans.items[i].len, len);
        return;
    }
    spans.insert(blocks.paged, i, .{ .start = start, .len = len }) catch {};
}

fn given(start: usize) void {
    lock.lock();
    defer lock.unlock();
    const i = place(start);
    if (i < spans.items.len and spans.items[i].start == start) _ = spans.orderedRemove(i);
}

fn place(start: usize) usize {
    return std.sort.lowerBound(Span, spans.items, start, struct {
        fn order(at: usize, s: Span) std.math.Order {
            return std.math.order(at, s.start);
        }
    }.order);
}

/// Once nothing allocates.
pub fn release() void {
    lock.lock();
    defer lock.unlock();
    spans.clearAndFree(blocks.paged);
}

const tests = struct {
    const testing = std.testing;

    fn has(at: usize, len: usize) !bool {
        const all = try copy(testing.allocator);
        defer testing.allocator.free(all);
        return for (all) |s| {
            if (at >= s.start and at + len <= s.start + s.len) break true;
        } else false;
    }

    test "what heaps have is in their pages, till they give them back" {
        for ([_]Allocator{ allocator, small }) |a| {
            // Either side of the size where they stop being cut from a block
            for ([_]usize{ 1, 8, 24, 100, 4096, 5000, block / 4, block / 2 - 1, block / 2, block / 2 + 1, block - 1, block, block + 1, 10 * block }) |len| {
                errdefer std.debug.print("{d} bytes\n", .{len});
                // Enough for more than one block
                var all: [40][]u8 = undefined;
                for (&all) |*x| x.* = try a.alloc(u8, len);
                for (all) |x| try testing.expect(try has(@intFromPtr(x.ptr), x.len));
                for (all) |x| a.free(x);
                const gone = a.vtable == allocator.vtable or len > block / 2;
                for (all) |x| try testing.expectEqual(!gone, try has(@intFromPtr(x.ptr), x.len));
            }
            const big = try a.alignedAlloc(u8, .fromByteUnits(block), 10);
            try testing.expect(try has(@intFromPtr(big.ptr), 10));
            a.free(big);
            try testing.expect(!try has(@intFromPtr(big.ptr), 10));
        }
        var grown = try small.alloc(u8, block * 2);
        grown = try small.realloc(grown, block * 9);
        try testing.expect(try has(@intFromPtr(grown.ptr), grown.len));
        small.free(grown);
    }
};

test {
    _ = tests;
}
