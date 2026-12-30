//! Claims on the visible bytes, with their colours and names.

const std = @import("std");
const copied = @import("lib_memory").copied;
const W = @import("wraith").Wraith;
const units = @import("../units.zig");
const Titles = @import("../Titles.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Marks = @This();

arena: std.heap.ArenaAllocator,
all: []const W.Claim = &.{},

pub fn init(a: std.mem.Allocator) Marks {
    return .{ .arena = .init(a) };
}

pub fn deinit(m: *Marks) void {
    m.arena.deinit();
}

/// The current ones on the `size` bytes at `address`. Ones in copies of the game's code are skipped.
pub fn take(m: *Marks, api: W.Api, address: usize, size: usize, source: W.CodeSource) void {
    m.all = &.{};
    _ = m.arena.reset(.retain_capacity);
    if (source != .live or size == 0) return;
    const got = copied(m.arena.allocator(), api.claims().at(address, size)) catch return;
    m.all = got;
}

/// The changes touching the `size` bytes at `address`: ones over the game's own code or data first, then changes, then Wraith's allocations.
pub fn on(m: *const Marks, address: usize, size: usize) ?*const W.Claim {
    var best: ?*const W.Claim = null;
    for (m.all) |*claim| {
        if (claim.start >= address +| size or address >= claim.start +| claim.size) continue;
        if (best == null or rank(claim.kind) < rank(best.?.kind)) best = claim;
    }
    return best;
}

fn rank(kind: W.ClaimKind) u8 {
    return switch (kind) {
        .hook, .patch => 0,
        .changed => 1,
        .changedBefore => 2,
        .code, .memory => 3,
        .reserved => 5,
        else => 4,
    };
}

pub fn color(kind: W.ClaimKind, colors: Ui.Colors) u32 {
    return switch (kind) {
        .code, .memory, .relay, .cave, .reserved => colors.success,
        .changed, .changedBefore => colors.hot,
        .breakpoint => colors.dangerLight,
        else => colors.warn,
    };
}

/// As `color`, where it's described.
pub fn tone(kind: W.ClaimKind) Ui.Tone {
    return switch (kind) {
        .code, .memory, .relay, .cave, .reserved => .success,
        .changed, .changedBefore => .main,
        .breakpoint => .danger,
        else => .warning,
    };
}

/// Like `Drift Trainer's hook`.
pub fn say(a: std.mem.Allocator, titles: *Titles, claim: *const W.Claim) []const u8 {
    const what = switch (claim.kind) {
        .changed => return "changed outside Wraith",
        .changedBefore => return "changed before Wraith",
        .hook => switch (claim.hook.get() orelse .function) {
            .pointer => "pointer hook",
            .mid => "mid hook",
            .inject => "inject",
            else => "hook",
        },
        .patch => "patch",
        .memory => "memory",
        .breakpoint => "breakpoint",
        .relay => "relay",
        .cave => "cave",
        .reserved => "reserved place",
        else => if (claim.hook.get()) |hook| (if (hook == .inject) "injected code" else "hook code") else "code",
    };
    // Code shared by the hooks on one address has no owner
    if (claim.plugin.slice().len == 0) return what;
    return units.say(a, "{s}'s {s}", .{ titles.of(claim.plugin.slice()), what });
}

const tests = struct {
    test "what's over the game's code comes before what's put there" {
        var m: Marks = .init(std.testing.allocator);
        defer m.deinit();
        m.all = &.{ .{ .start = 0x10, .size = 0x20, .kind = .memory }, .{ .start = 0x14, .size = 5, .kind = .patch } };
        try std.testing.expectEqual(.memory, m.on(0x10, 1).?.kind);
        try std.testing.expectEqual(.patch, m.on(0x18, 1).?.kind);
        try std.testing.expectEqual(.patch, m.on(0x10, 8).?.kind);
        try std.testing.expectEqual(null, m.on(0x30, 4));
    }
};

test {
    _ = tests;
}
