//! The plugin's heap, as Zig has one.

const std = @import("std");
const W = @import("wraith").Wraith;

/// There before anything else starts.
pub var heap: W.Heap = .none;

pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    return @ptrCast(heap.alloc(len, alignment.toByteUnits()) orelse return null);
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    heap.free(memory.ptr, memory.len, alignment.toByteUnits());
}
