//! Answers still on their way, looked at each frame instead of waited for.
const wraith_ui = @import("wraith_ui");
const skry = wraith_ui.skry;
const Failure = wraith_ui.Skry.Failure.Error;

/// What the promise in `slot`, which can be optional, came to, leaving the slot empty. Null while it's on its way, or without one. What it points at lasts until this thread's next answer.
pub fn answered(slot: anytype) ?Answer(@TypeOf(slot.*)) {
    const is_optional = @typeInfo(@TypeOf(slot.*)) == .optional;
    const p = if (is_optional) (slot.* orelse return null) else slot.*;
    if (p.table == null or !p.settled()) return null;
    slot.* = if (is_optional) null else .none;
    return taken(p);
}

fn taken(p: anytype) Answer(@TypeOf(p)) {
    defer p.drop();
    var out: Value(@TypeOf(p)) = undefined;
    try p.take(&out);
    return skry.idiom(out);
}

fn Value(comptime P: type) type {
    return @typeInfo(@typeInfo(@TypeOf(P.take)).@"fn".param_types[1].?).pointer.child;
}

/// In Zig's types: a result's own errors join the promise's.
fn Answer(comptime Slot: type) type {
    const I = skry.Idiom(Value(if (@typeInfo(Slot) == .optional) @typeInfo(Slot).optional.child else Slot));
    return switch (@typeInfo(I)) {
        .error_union => |u| (Failure || u.error_set)!u.payload,
        else => Failure!I,
    };
}

const tests = struct {
    const std = @import("std");

    const Fake = struct {
        table: ?*State,

        const State = struct { is_settled: bool = false, drops: u32 = 0, value: Failure!u32 = 7 };

        const none: Fake = .{ .table = null };

        fn settled(f: Fake) bool {
            return f.table.?.is_settled;
        }

        fn take(f: Fake, out: *u32) Failure!void {
            out.* = try f.table.?.value;
        }

        fn drop(f: Fake) void {
            f.table.?.drops += 1;
        }
    };

    test "given once, as it's settled, and dropped" {
        const testing = std.testing;
        var state: Fake.State = .{};
        var slot: Fake = .{ .table = &state };
        try testing.expect(answered(&slot) == null);
        try testing.expect(slot.table != null);
        state.is_settled = true;
        try testing.expectEqual(7, try answered(&slot).?);
        try testing.expect(answered(&slot) == null);
        try testing.expectEqual(1, state.drops);

        state.value = error.gone;
        var maybe: ?Fake = .{ .table = &state };
        try testing.expectError(error.gone, answered(&maybe).?);
        try testing.expect(maybe == null and answered(&maybe) == null);
        try testing.expectEqual(2, state.drops);
    }
};

test {
    _ = tests;
}
