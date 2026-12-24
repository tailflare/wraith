//! x64 backend.

const std = @import("std");

pub const bits = 64;

pub const near_reaches_all = false;

/// ~2GB minus 64kb, so 64kb-granular allocations stay in `rel32` reach.
pub const near_range: usize = 0x7FFF_0000;

/// `rel32` from `next_ip` to `target`, if it fits.
pub fn reach(next_ip: usize, target: usize) ?i32 {
    const diff: i128 = @as(i128, target) - @as(i128, next_ip);
    if (diff >= std.math.minInt(i32) and diff <= std.math.maxInt(i32)) return @intCast(diff);
    return null;
}

pub const abs_jmp_len = 14;
pub const max_jmp_len = abs_jmp_len;

/// `jmp [rip+0]` then abs64
pub fn encodeAbsJmp(to: usize) [14]u8 {
    var out: [14]u8 = .{ 0xFF, 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u64, out[6..14], to, .little);
    return out;
}

/// `call [rip+2]`, `jmp +8`, abs64
pub fn encodeAbsCall(to: usize) [16]u8 {
    var out: [16]u8 = .{ 0xFF, 0x15, 0x02, 0, 0, 0, 0xEB, 0x08, 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u64, out[8..16], to, .little);
    return out;
}

/// Inverted jcc over an absolute jump
pub fn encodeAbsJcc(cc: u8, to: usize) [16]u8 {
    var out: [16]u8 = undefined;
    out[0] = 0x70 | (cc ^ 1);
    out[1] = 0x0E;
    out[2..16].* = encodeAbsJmp(to);
    return out;
}

/// `jmp [cell_addr]` that keeps RAX and RSP intact.
pub fn encodeIndirectJmp(cell_addr: usize) [19]u8 {
    var out: [19]u8 = .{ 0x50, 0x48, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0x48, 0x8B, 0x00, 0x48, 0x87, 0x04, 0x24, 0xC3 };
    std.mem.writeInt(u64, out[3..11], cell_addr, .little);
    return out;
}

/// `call [cell_addr]` that keeps RAX and RSP intact.
pub fn encodeIndirectCall(cell_addr: usize) [26]u8 {
    var out: [26]u8 = undefined;
    out[0..7].* = .{ 0xE8, 0x02, 0, 0, 0, 0xEB, 0x13 };
    out[7..26].* = encodeIndirectJmp(cell_addr);
    return out;
}
