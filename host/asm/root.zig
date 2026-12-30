//! x86 and x64 machine code: decoding with Zydis, jumps and relocating instructions.

const std = @import("std");

const native = @import("native.zig").native;

/// One instruction's length, operands and what it points at.
pub const insn = @import("insn.zig");

/// Assembling and disassembling text, Intel syntax.
pub const intel = @import("intel/root.zig");

/// Instructions as text.
pub const disasm = intel.disasm;

/// Follows code through its calls and jumps.
pub const walk = @import("walk.zig");

/// Copies instructions elsewhere and fixes relative operands.
pub const relocate = @import("relocate.zig");

/// Fixed-size text, cut at its capacity, for explaining failures without allocating.
pub const Message = @import("Message.zig");

pub const bits = native.bits;

/// A thread's registers.
pub const Cpu = @import("wraith").Wraith.Cpu;

pub const near_jmp_len = 5;
pub const max_jmp_len = native.max_jmp_len;

/// True if `rel32` reaches everywhere.
pub const near_reaches_all = native.near_reaches_all;

pub const near_range: usize = native.near_range;

/// Null if `to` is out of reach.
pub fn encodeNearJmp(from: usize, to: usize) ?[near_jmp_len]u8 {
    const rel32 = native.reach(from + near_jmp_len, to) orelse return null;
    var out: [near_jmp_len]u8 = .{ 0xE9, 0, 0, 0, 0 };
    std.mem.writeInt(i32, out[1..5], rel32, .little);
    return out;
}

/// Near jump if it reaches, else absolute.
pub const Jmp = struct {
    bytes: [max_jmp_len]u8,
    len: u8,

    pub fn slice(self: *const Jmp) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub fn encodeJmp(from: usize, to: usize) Jmp {
    var out: Jmp = .{ .bytes = @splat(0xCC), .len = near_jmp_len };
    if (encodeNearJmp(from, to)) |near| {
        out.bytes[0..near_jmp_len].* = near;
        return out;
    }
    const abs = native.encodeAbsJmp(to);
    out.bytes[0..abs.len].* = abs;
    out.len = abs.len;
    return out;
}

pub const abs_jmp_len = native.abs_jmp_len;

pub fn encodeAbsJmp(to: usize) [abs_jmp_len]u8 {
    return native.encodeAbsJmp(to);
}

pub const jmp_through_len = 6;

/// `jmp [cell]`, which keeps every register, so one store to `cell` redirects it. Null if `cell` is out of reach on x64.
pub fn encodeJmpThrough(from: usize, cell: usize) ?[jmp_through_len]u8 {
    var out: [jmp_through_len]u8 = .{ 0xFF, 0x25, 0, 0, 0, 0 };
    if (bits == 64) {
        std.mem.writeInt(i32, out[2..6], native.reach(from + jmp_through_len, cell) orelse return null, .little);
    } else std.mem.writeInt(u32, out[2..6], @intCast(cell), .little);
    return out;
}

const tests = struct {
    test "encodeJmp near or absolute" {
        const near = encodeJmp(0x1000, 0x2000);
        try std.testing.expectEqual(near_jmp_len, near.len);
        try std.testing.expectEqual(0xE9, near.bytes[0]);
        try std.testing.expectEqual(0x2000 - 0x1005, std.mem.readInt(i32, near.bytes[1..5], .little));
        const far = encodeJmp(0x1000, std.math.maxInt(usize) - 0x1000);
        try std.testing.expectEqual(if (near_reaches_all) near_jmp_len else abs_jmp_len, far.len);
    }
};

test {
    _ = tests;
    std.testing.refAllDecls(@This());
    _ = @import("code_tests.zig");
    _ = intel;
    _ = native;
}
