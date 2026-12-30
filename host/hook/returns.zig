//! Where calls in a hook's code return to, to tell if a thread will come back. Any address would also match old stack data.
const asm_ = @import("host_asm");
const CodeRange = @import("lib_os").freeze.CodeRange;

pub const Found = struct {
    ranges: [8]CodeRange = undefined,
    len: usize = 0,

    pub fn slice(f: *const Found) []const CodeRange {
        return f.ranges[0..f.len];
    }
};

/// Finds calls in `code`. Returns all of it if there are too many.
pub fn in(code: []const u8) Found {
    var f: Found = .{};
    const start = @intFromPtr(code.ptr);
    var at: usize = 0;
    while (at < code.len) {
        const d = asm_.insn.decodeBytes(code[at..], start + at) catch break;
        at += d.len;
        if (!d.isCall()) continue;
        if (f.len == f.ranges.len) {
            f.ranges[0] = .{ .start = start, .len = code.len };
            f.len = 1;
            break;
        }
        f.ranges[f.len] = .{ .start = start + at, .len = 1 };
        f.len += 1;
    }
    return f;
}

const tests = struct {
    const std = @import("std");

    test "only after calls" {
        // nop, call +0, mov eax, 1, ret
        const code = [_]u8{ 0x90, 0xE8, 0, 0, 0, 0, 0xB8, 1, 0, 0, 0, 0xC3 };
        const found = in(&code);
        try std.testing.expectEqualSlices(CodeRange, &.{.{ .start = @intFromPtr(&code) + 6, .len = 1 }}, found.slice());
        try std.testing.expectEqual(0, in(code[6..]).len);
    }
};

test {
    _ = tests;
}
