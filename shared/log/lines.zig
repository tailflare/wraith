//! Wraith's log as the lines a panel shows.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

/// Entries from `from` on, in `arena`. If out of memory, ask again.
pub fn since(arena: *std.heap.ArenaAllocator, log: W.Log, from: u64) Ui.LinesPage {
    const page = log.since(from);
    const entries = page.entries.slice();
    if (entries.len == 0) return .{ .lines = .empty, .next = page.next };
    _ = arena.reset(.retain_capacity);
    const lines = arena.allocator().alloc(Ui.Line, entries.len) catch return .{ .lines = .empty, .next = from };
    for (lines, entries) |*to, *e| to.* = of(e);
    return .{ .lines = .from(lines), .next = page.next };
}

/// As long as `e`'s text.
pub fn of(e: *const W.LogEntry) Ui.Line {
    return .{
        .level = switch (e.level) {
            .err => .err,
            .warn => .warn,
            .debug => .debug,
            .trace => .trace,
            else => .info,
        },
        .at = e.at,
        .from = .from(nameOf(e.scope.slice())),
        .text = e.message,
    };
}

/// Wraith's own parts, and plugins, go without its name.
fn nameOf(scope: []const u8) []const u8 {
    const ours = "wraith.";
    return if (std.mem.startsWith(u8, scope, ours)) scope[ours.len..] else scope;
}

const tests = struct {
    test nameOf {
        try std.testing.expectEqualStrings("hook", nameOf("wraith.hook"));
        try std.testing.expectEqualStrings("example.plugin", nameOf("example.plugin"));
    }
};

test {
    _ = tests;
}
