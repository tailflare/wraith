//! Where the function holding some code starts.

const std = @import("std");

const Memory = @import("Memory.zig");

pub const Error = error{ NoFunction, Unreadable };

/// How far back to look for padding without an unwind table.
const max_back = 1 << 20;

/// The start of the function containing `addr`, from the x64 unwind table, else guessed: aligned, after padding or a ret.
pub fn startOf(memory: Memory, base: usize, addr: usize) Error!usize {
    if (try fromUnwind(memory, base, addr)) |start| return start;
    return fromPadding(memory, base, addr);
}

/// From the exception directory, or null if the module has none.
fn fromUnwind(memory: Memory, base: usize, addr: usize) Error!?usize {
    const nt = base + try load(memory, u32, base + 0x3C);
    if (try load(memory, u32, nt) != 0x4550) return null;
    const optional = nt + 24;
    const directories = switch (try load(memory, u16, optional)) {
        0x20b => optional + 112,
        0x10b => optional + 96,
        else => return null,
    };
    // The exception directory's the fourth
    const table = try load(memory, u32, directories + 3 * 8);
    const size = try load(memory, u32, directories + 3 * 8 + 4);
    if (table == 0 or size < 12) return null;
    const rva: u32 = std.math.cast(u32, addr -% base) orelse return error.NoFunction;
    // Sorted by where each starts
    var lo: usize = 0;
    var hi: usize = size / 12;
    var entry: ?usize = null;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at = base + table + mid * 12;
        const begin = try load(memory, u32, at);
        const end = try load(memory, u32, at + 4);
        if (rva < begin) hi = mid else if (rva >= end) lo = mid + 1 else {
            entry = at;
            break;
        }
    }
    var at = entry orelse return error.NoFunction;
    // A piece of a function split up by the compiler points back to the one before it
    for (0..32) |_| {
        const unwind = try load(memory, u32, at + 8);
        if (unwind & 1 != 0) {
            at = base + (unwind & ~@as(u32, 1));
            continue;
        }
        const info = base + unwind;
        const flags = try load(memory, u8, info) >> 3;
        if (flags & 0x4 == 0) return base + try load(memory, u32, at);
        const codes = try load(memory, u8, info + 2);
        at = info + 4 + 2 * ((@as(usize, codes) + 1) & ~@as(usize, 1));
    }
    return error.NoFunction;
}

/// Back to a boundary after the int3s or nops between functions, or a ret ending the one before.
fn fromPadding(memory: Memory, base: usize, addr: usize) Error!usize {
    var at = addr & ~@as(usize, 15);
    const floor = if (addr - base > max_back) addr - max_back else base;
    while (at > floor) : (at -= 16) {
        switch (try load(memory, u8, at - 1)) {
            0xCC, 0x90, 0xC3 => if (try load(memory, u8, at) != 0xCC) return at,
            else => {},
        }
    }
    return error.NoFunction;
}

fn load(memory: Memory, comptime T: type, at: usize) Error!T {
    return memory.load(T, at) catch error.Unreadable;
}

const tests = struct {
    const testing = std.testing;

    test "a function in this module, from its unwind table" {
        if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
        // Without one it's only a guess, which how the function before it ends can fool
        if (@sizeOf(usize) == 4) return error.SkipZigTest;
        const sys = @import("lib_os");
        const here = @intFromPtr(&startOf);
        const base = sys.module.containingBase(here).?;
        // Well past its first instruction, it still finds where it starts
        const start = try startOf(.local, base, here + 16);
        try testing.expectEqual(here, start);
    }
};

test {
    _ = tests;
}
