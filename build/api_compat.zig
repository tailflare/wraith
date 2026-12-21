//! `zig build api-compat`: fails if plugins built with the last release's `.skb` won't work with these, at the same
//! API level.

const std = @import("std");
const lang = @import("skry_lang");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.skip();
    const last = args.next() orelse return error.Usage;
    const now = args.next() orelse return error.Usage;
    const cwd = std.Io.Dir.cwd();

    const levels = [2]i128{ try levelIn(a, io, last), try levelIn(a, io, now) };
    if (levels[0] != levels[1]) return std.debug.print("the API level went from {d} to {d}, so anything can change\n", .{ levels[0], levels[1] });

    var broken = false;
    var dir = try cwd.openDir(io, last, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const name = std.mem.cutSuffix(u8, e.name, ".skb") orelse continue;
        const old = try read(a, io, last, name);
        const new = read(a, io, now, name) catch |err| {
            if (err != error.FileNotFound) return err;
            std.debug.print("{s} is gone\n", .{name});
            broken = true;
            continue;
        };
        const changes = try lang.compat.compare(a, &old, &new);
        if (changes.breaks.len == 0) continue;
        broken = true;
        std.debug.print("{s} breaks plugins built with the last release:\n", .{name});
        for (changes.breaks) |x| std.debug.print("  {s}\n", .{x});
    }
    if (broken) {
        std.debug.print("raise api_level in api/plugins/entry.skry, or keep what plugins use\n", .{});
        std.process.exit(1);
    }
}

fn read(a: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8) !lang.Unit {
    var problem: []const u8 = "";
    return lang.skb.readFolder(a, io, std.Io.Dir.cwd(), folder, name, &problem) catch |err| {
        if (problem.len > 0) std.debug.print("{s}/{s}.skb: {s}\n", .{ folder, name, problem });
        return err;
    };
}

fn levelIn(a: std.mem.Allocator, io: std.Io, folder: []const u8) !i128 {
    const u = try read(a, io, folder, "Wraith");
    const d = u.decl(u.find("Wraith.api_level") orelse return error.NoLevel);
    return d.kind.constant.value.int;
}
