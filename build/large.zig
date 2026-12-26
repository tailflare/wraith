//! Copies a 32-bit exe and its PDB, set to take 4 GB of addresses, which Zig has no option for.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const exe = try cwd.readFileAlloc(init.io, args[1], a, .unlimited);
    const header = std.mem.readInt(u32, exe[0x3c..][0..4], .little);
    if (!std.mem.eql(u8, exe[header..][0..4], "PE\x00\x00")) return error.NotAnExe;
    // The characteristics' IMAGE_FILE_LARGE_ADDRESS_AWARE
    exe[header + 4 + 18] |= 0x20;
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = exe });
    try cwd.copyFile(args[2], cwd, args[4], init.io, .{});
}
