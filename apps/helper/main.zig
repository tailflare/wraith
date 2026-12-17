//! `wraith-helper_<arch>`: does risky work in its own process. Serves `Wraith.Link.Helper` on stdin and stdout.

const std = @import("std");
const os = @import("lib_os");
const Served = @import("Served.zig");

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("shared_core");
}

pub fn main(init: std.process.Init) !void {
    Served.run(init.gpa, init.arena.allocator(), init.io) catch |err| {
        if (err != error.NotAPipe) return err;
        std.debug.print("Wraith starts this when it needs it.\n", .{});
        std.process.exit(1);
    };
    // Now, as a thread may be stuck in the display's driver
    os.process.abort(0);
}

test {
    _ = Served;
    _ = @import("crash.zig");
}
