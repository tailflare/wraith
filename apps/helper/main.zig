//! `wraith-helper_<arch>`: serves `Wraith.Link.Helper` on stdin and stdout, for risky work.
//! Also runs `--allow`, as administrator.

const std = @import("std");
const os = @import("lib_os");
const Served = @import("Served.zig");
const allow = @import("allow.zig");

// skry_dyn's assembly is always linked, and calls back into it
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
    // Now, as a display driver thread may be stuck
    os.process.abort(0);
}

test {
    _ = Served;
    _ = allow;
    _ = @import("crash.zig");
}
