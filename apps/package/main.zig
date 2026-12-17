//! `wraith-package <dist> <out>`: a release from what `zig build dist` makes, as repo.wraith.io has it. Signs with `WRAITH_RELEASE_KEY`, which must match the key the build trusts.

const std = @import("std");
const build_info = @import("build_info");
const installing = @import("shared_install");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) {
        std.debug.print("usage: wraith-package <dist> <out>\n", .{});
        return 2;
    }
    const secret = init.environ_map.get("WRAITH_RELEASE_KEY") orelse {
        std.debug.print("WRAITH_RELEASE_KEY isn't set\n", .{});
        return 1;
    };
    const public = installing.keys.publicOf(secret) catch {
        std.debug.print("WRAITH_RELEASE_KEY isn't a key\n", .{});
        return 1;
    };
    if (!std.mem.eql(u8, &public, build_info.releases_key)) {
        std.debug.print("WRAITH_RELEASE_KEY isn't the key Wraith trusts, {s}. Its public half is {s}\n", .{ build_info.releases_key, &public });
        return 1;
    }
    var why: installing.Why = .{ .a = a };
    installing.pack(a, init.io, args[1], args[2], build_info.version, secret, &why) catch |err| {
        std.debug.print("{s}\n", .{if (err == error.OutOfMemory) "out of memory" else why.text});
        return 1;
    };
    std.debug.print("Wraith {s} is in {s}\n", .{ build_info.version, args[2] });
    return 0;
}
