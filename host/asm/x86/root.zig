//! x86 backend. WoW64 on Windows 10/11, so SSE2 and `cmpxchg8b` exist.

const std = @import("std");

pub const bits = 32;

/// `rel32` wraps, so it reaches everywhere.
pub const near_reaches_all = true;

pub const near_range: usize = std.math.maxInt(usize);

pub fn reach(next_ip: usize, target: usize) ?i32 {
    return @bitCast(target -% next_ip);
}

pub const abs_jmp_len = 6;
pub const max_jmp_len = abs_jmp_len;

/// `push to`, `ret`
pub fn encodeAbsJmp(to: usize) [6]u8 {
    var out: [6]u8 = .{ 0x68, 0, 0, 0, 0, 0xC3 };
    std.mem.writeInt(u32, out[1..5], to, .little);
    return out;
}
