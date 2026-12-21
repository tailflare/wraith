//! A `Wraith.Heap` as a Zig allocator, so what a plugin allocates is counted for it, traced to what asked.
//!
//!     p.heap = .{ .heap = api.heap() };
//!     const a = p.heap.allocator();

const std = @import("std");
const W = @import("wraith").Wraith;

/// Don't move it while its allocator's in use.
pub const Heap = struct {
    heap: W.Heap,

    pub fn allocator(h: *Heap) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) W.Heap {
        return @as(*Heap, @ptrCast(@alignCast(ctx))).heap;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, caller: usize) ?[*]u8 {
        return @ptrCast(of(ctx).alloc(len, alignment.toByteUnits(), caller));
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, to: usize, caller: usize) bool {
        return of(ctx).resize(memory.ptr, memory.len, alignment.toByteUnits(), to, caller);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, to: usize, caller: usize) ?[*]u8 {
        return @ptrCast(of(ctx).remap(memory.ptr, memory.len, alignment.toByteUnits(), to, caller));
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, caller: usize) void {
        of(ctx).free(memory.ptr, memory.len, alignment.toByteUnits(), caller);
    }
};
