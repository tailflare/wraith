//! Icons by name.

const std = @import("std");
const icons = @import("icons.zig");
const brands = @import("brands.zig");
const prompts = @import("prompts.zig");

/// By name, Lucide's, a brand's or a button's. Null if it's not one.
pub fn find(name: []const u8) ?u16 {
    if (name.len == 0) return null;
    inline for (.{ icons.all, brands.all, prompts.all }) |all| {
        const at = std.sort.binarySearch(icons.Icon, &all, name, struct {
            fn order(wanted: []const u8, one: icons.Icon) std.math.Order {
                return std.mem.order(u8, wanted, one.name);
            }
        }.order);
        if (at) |i| return all[i].codepoint;
    }
    return null;
}

/// Looks one up at compile time.
pub fn named(comptime name: []const u8) u16 {
    @setEvalBranchQuota(10_000);
    return comptime find(name) orelse @compileError("no icon named " ++ name);
}

const tests = struct {
    test "either's, by name" {
        try std.testing.expectEqual(0xe20e, find("ghost"));
        try std.testing.expectEqual(0xf8fe, find("wraith"));
        try std.testing.expectEqual(null, find("ghosts of christmas"));
    }
};

test {
    _ = tests;
}
