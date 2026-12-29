//! `wraith-helper_<arch>`: does risky work in its own process. Serves `Wraith.Link.Helper` on stdin and stdout.
//! Its one other job is `--allow`, which it's started as administrator for.

const std = @import("std");
const os = @import("lib_os");
const Served = @import("Served.zig");
const allow = @import("allow.zig");

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("shared_core");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 4 and std.mem.eql(u8, args[1], "--allow")) return allow.run(init.arena.allocator(), init.io, args[2], args[3]);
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
    _ = allow;
    _ = @import("crash.zig");
}
