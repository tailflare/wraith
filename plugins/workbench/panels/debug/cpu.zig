//! The registers of a thread, by where they're listed.

const std = @import("std");
const W = @import("wraith").Wraith;
const lanes = @import("lanes.zig");

const is_x64 = @hasField(W.Cpu, "rip");

pub const names = blk: {
    const whole = if (is_x64)
        [_][]const u8{ "rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "rip", "rflags" }
    else
        [_][]const u8{ "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip", "eflags" };
    var xmm: [if (is_x64) 16 else 8][]const u8 = undefined;
    for (&xmm, 0..) |*name, i| name.* = std.fmt.comptimePrint("xmm{d}", .{i});
    break :blk whole ++ xmm;
};

pub const ip = indexOf(if (is_x64) "rip" else "eip");
pub const flags = indexOf(if (is_x64) "rflags" else "eflags");

/// It does nothing to change it.
pub const sp = indexOf(if (is_x64) "rsp" else "esp");

fn indexOf(comptime name: []const u8) usize {
    return comptime for (names, 0..) |one, i| {
        if (std.mem.eql(u8, one, name)) break i;
    } else unreachable;
}

/// Where each is in two columns: half of the general ones beside the rest, and then in pairs.
pub fn place(i: usize) struct { column: usize, row: usize } {
    const half = ip / 2;
    return if (i < ip) .{ .column = i / half, .row = i % half } else .{ .column = (i - ip) % 2, .row = half + (i - ip) / 2 };
}

pub const Value = union(enum) { whole: usize, xmm: W.Xmm };

pub fn get(cpu: *const W.Cpu, i: usize) Value {
    inline for (names, 0..) |name, n| if (n == i) {
        const x = @field(cpu, name);
        return if (@TypeOf(x) == W.Xmm) .{ .xmm = x } else .{ .whole = @intCast(x) };
    };
    unreachable;
}

/// Names as shown and typed.
pub fn say(a: std.mem.Allocator, cpu: *const W.Cpu, i: usize) []const u8 {
    return switch (get(cpu, i)) {
        .whole => |x| std.fmt.allocPrint(a, "{X}", .{x}) catch "",
        .xmm => |x| lanes.say(a, &x, lanes.formOf(&x)),
    };
}

/// All ways of reading it, a line each.
pub fn explain(a: std.mem.Allocator, cpu: *const W.Cpu, i: usize) []const u8 {
    return switch (get(cpu, i)) {
        .whole => |x| std.fmt.allocPrint(a, "0x{X}\n{d}\n{d}", .{ x, x, @as(isize, @bitCast(x)) }) catch "",
        .xmm => |x| std.fmt.allocPrint(a, "f32: {s}\nf64: {s}\n0x{X:0>32}", .{ lanes.say(a, &x, .f32s), lanes.say(a, &x, .f64s), @as(u128, @bitCast(x.u64x2)) }) catch "",
    };
}

/// Changes it in `cpu`. Hex, with or without `0x`.
pub fn read(cpu: *W.Cpu, i: usize, text: []const u8) error{NotOne}!void {
    inline for (names, 0..) |name, n| if (n == i) {
        const to = &@field(cpu, name);
        if (@TypeOf(to.*) == W.Xmm) return lanes.read(text, lanes.formOf(to), to);
        to.* = @intCast(hex(text) orelse return error.NotOne);
        return;
    };
    unreachable;
}

fn hex(text: []const u8) ?usize {
    var word = std.mem.trim(u8, text, " ");
    if (std.ascii.startsWithIgnoreCase(word, "0x")) word = word[2..];
    return std.fmt.parseInt(usize, word, 16) catch null;
}

/// The flags that are set, like `PF ZF`.
pub fn sayFlags(a: std.mem.Allocator, x: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]struct { u5, []const u8 }{ .{ 0, "CF" }, .{ 2, "PF" }, .{ 4, "AF" }, .{ 6, "ZF" }, .{ 7, "SF" }, .{ 10, "DF" }, .{ 11, "OF" } }) |flag| {
        if ((x >> flag[0]) & 1 == 0) continue;
        if (out.items.len > 0) out.append(a, ' ') catch return "";
        out.appendSlice(a, flag[1]) catch return "";
    }
    return out.items;
}

const tests = struct {
    test "two columns have each of them once" {
        var seen: [2][names.len / 2]bool = @splat(@splat(false));
        for (0..names.len) |i| {
            const at = place(i);
            try std.testing.expect(!seen[at.column][at.row]);
            seen[at.column][at.row] = true;
        }
    }

    test "each said, and changed by what's typed" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var cpu = std.mem.zeroes(W.Cpu);
        for ([_][]const u8{ "1A2B", " 0x1a2b " }) |text| {
            try read(&cpu, ip, text);
            try testing.expectEqualStrings("1A2B", say(a, &cpu, ip));
        }
        try testing.expectError(error.NotOne, read(&cpu, 0, "rbx"));
        const first = indexOf("xmm0");
        try read(&cpu, first, "87.5");
        try testing.expectEqual(87.5, cpu.xmm0.f32x4[0]);
        try testing.expectEqualStrings("87.5", say(a, &cpu, first));
        try testing.expectEqualStrings("PF ZF", sayFlags(a, 0x246));
    }
};

test {
    _ = tests;
}
