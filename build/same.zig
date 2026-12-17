//! Fails with its third argument unless the files its first two name hold the same.

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const x = try cwd.readFileAlloc(init.io, args[1], a, .limited(1 << 24));
    const y = cwd.readFileAlloc(init.io, args[2], a, .limited(1 << 24)) catch "";
    if (std.mem.eql(u8, x, y)) return 0;
    std.debug.print("{s}\n", .{args[3]});
    return 1;
}
