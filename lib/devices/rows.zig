//! Pixels read back.

const std = @import("std");

/// Copies `height` rows of `width` four-byte pixels, `pitch` bytes apart, without the gaps. Swaps red and blue if `bgra`.
pub fn copied(a: std.mem.Allocator, from: [*]const u8, pitch: usize, width: u32, height: u32, bgra: bool) ![]u8 {
    const row = @as(usize, width) * 4;
    const out = try a.alloc(u8, row * height);
    for (0..height) |y| @memcpy(out[y * row ..][0..row], from[y * pitch ..][0..row]);
    if (bgra) for (0..out.len / 4) |i| std.mem.swap(u8, &out[i * 4], &out[i * 4 + 2]);
    return out;
}
