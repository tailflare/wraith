//! Memory for directly returned text and lists, per task. Two buffers alternate, so a call can use the previous result.

const std = @import("std");
const usage = @import("lib_usage");
const skry_rt = @import("skry_rt");
const wraith = @import("wraith");
const Turns = @import("lib_memory").Turns(2);
const W = wraith.Wraith;
const skry = wraith.skry;

const Answers = @This();

const gpa = usage.heap.named("answers");

turns: Turns = .init(gpa),

/// Memory for calls into the game, reused as there may be one each frame.
inner: ?Turns = null,

var each: skry_rt.task_local.TaskLocal(Answers) = .{};

pub fn deinit(x: *Answers) void {
    x.turns.deinit();
    if (x.inner) |*t| t.deinit();
}

/// Memory for one call's answer. Frees the one before last.
pub fn fresh() error{OutOfMemory}!std.mem.Allocator {
    const x = each.get() orelse return error.OutOfMemory;
    return x.turns.next();
}

/// Sets aside this task's answers while something runs inside its call. `restore` puts them back.
pub fn setAside() ?Turns {
    const x = each.get() orelse return null;
    const outer = x.turns;
    x.turns = x.inner orelse .init(gpa);
    x.inner = null;
    return outer;
}

/// Empties the memory used inside and keeps it for the next call.
pub fn restore(aside: ?Turns) void {
    const outer = aside orelse return letGo();
    const x = each.get() orelse return;
    x.turns.clear();
    // One from deeper in, which this has instead
    if (x.inner) |*t| t.deinit();
    x.inner = x.turns;
    x.turns = outer;
}

/// Empties this task's as it ends, with the room it had left for the next on its stack.
pub fn clear() void {
    const x = each.there() orelse return;
    x.turns.clear();
}

/// Frees this task's when it ends, as its stack is reused.
pub fn letGo() void {
    const x = each.there() orelse return;
    x.deinit();
    x.* = .{};
}

const tests = struct {
    test "an answer outlasts the next call, and what runs inside a call into the game" {
        defer letGo();
        const a = try (try fresh()).dupe(u8, "first");
        const b = try (try fresh()).dupe(u8, "second");
        try std.testing.expectEqualStrings("first", a);
        const aside = setAside();
        for (0..3) |_| _ = try (try fresh()).dupe(u8, "inside");
        restore(aside);
        try std.testing.expectEqualStrings("first", a);
        try std.testing.expectEqualStrings("second", b);
    }

    test "what runs inside a call into the game allocates nothing once it's warm" {
        defer letGo();
        for (0..2) |_| {
            const aside = setAside();
            _ = try (try fresh()).dupe(u8, "inside");
            restore(aside);
        }
        const x = each.get().?;
        const inner = x.inner.?.arenas[0].queryCapacity() + x.inner.?.arenas[1].queryCapacity();
        for (0..3) |_| {
            const aside = setAside();
            _ = try (try fresh()).dupe(u8, "inside");
            restore(aside);
        }
        try std.testing.expectEqual(inner, x.inner.?.arenas[0].queryCapacity() + x.inner.?.arenas[1].queryCapacity());
    }
};

test {
    _ = tests;
}
