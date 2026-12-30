//! Marks threads handing a call to a task, so hooks they hit run directly. No thread-locals, as those can hit hooks too.
const os = @import("lib_os");

const Slot = os.atomic.Value(u32);

/// Thread ids, each within `reach` of where it hashes to.
var slots: [256 + reach]Slot = @splat(.init(0));

const reach = 8;

/// Claims a slot for this thread until `leave`. Null if it has one or they're all taken.
pub fn enter() ?*Slot {
    const id = os.thread.currentId();
    const near = nearOf(id);
    for (near) |*s| if (s.load(.monotonic) == id) return null;
    for (near) |*s| if (s.load(.monotonic) == 0 and s.cmpxchgStrong(0, id, .monotonic, .monotonic) == null) return s;
    return null;
}

pub fn leave(s: *Slot) void {
    s.store(0, .monotonic);
}

fn nearOf(id: u32) *[reach]Slot {
    // Windows' ids are multiples of 4
    return slots[(id >> 2) % (slots.len - reach) ..][0..reach];
}

const tests = struct {
    const std = @import("std");

    test "once per thread at a time" {
        const s = enter().?;
        try std.testing.expectEqual(null, enter());
        const Other = struct {
            fn run(ok: *bool) void {
                const mine = enter() orelse return;
                ok.* = true;
                leave(mine);
            }
        };
        var ok = false;
        const t = try os.thread.spawn("test", &ok, Other.run);
        t.join();
        try std.testing.expect(ok);
        leave(s);
        leave(enter().?);
    }
};

test {
    _ = tests;
}
