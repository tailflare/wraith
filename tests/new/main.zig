//! `zig build test-new`: makes a project with `wraith new` for each language and build, then builds it.

const std = @import("std");

const Case = struct { name: []const u8, args: []const []const u8 };

const cases = [_]Case{
    .{ .name = "NewZig", .args = &.{ "--lang", "zig", "--engine", "unity" } },
    .{ .name = "NewCZig", .args = &.{ "--lang", "c", "--build", "zig" } },
    .{ .name = "NewCCmake", .args = &.{ "--lang", "c", "--build", "cmake" } },
    .{ .name = "NewCppZig", .args = &.{ "--lang", "cpp", "--build", "zig" } },
    .{ .name = "NewCppCmake", .args = &.{ "--lang", "cpp", "--build", "cmake" } },
    .{ .name = "NewRust", .args = &.{ "--lang", "rust" } },
    .{ .name = "NewCsAot", .args = &.{ "--lang", "cs", "--runtime", "aot" } },
    .{ .name = "NewCsClr", .args = &.{ "--lang", "cs", "--runtime", "clr" } },
    .{ .name = "NewLua", .args = &.{ "--lang", "lua" } },
    .{ .name = "NewJs", .args = &.{ "--lang", "js" } },
    .{ .name = "NewTs", .args = &.{ "--lang", "ts" } },
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) {
        std.debug.print("usage: test-new <wraith.exe> <empty folder to use>\n", .{});
        return 2;
    }
    const wraith = args[1];
    const root = args[2];
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);
    var failed: usize = 0;
    for (cases) |c| {
        const folder = try std.fs.path.join(a, &.{ root, c.name });
        const made = try std.mem.concat(a, []const u8, &.{ &.{ wraith, "new", folder, "--yes", "--name", c.name, "--owner", "example", "--arch", "both" }, c.args });
        if (!try ran(a, io, c.name, made) or !try ran(a, io, c.name, &.{ wraith, "build", folder })) failed += 1;
    }
    if (failed == 0) {
        cwd.deleteTree(io, root) catch {};
        return 0;
    }
    std.debug.print("{d} of {d} failed, left in {s}\n", .{ failed, cases.len, root });
    return 1;
}

/// Runs `argv`, printing its output only if it fails.
fn ran(a: std.mem.Allocator, io: std.Io, name: []const u8, argv: []const []const u8) !bool {
    const r = try std.process.run(a, io, .{ .argv = argv });
    if (r.term == .exited and r.term.exited == 0) return true;
    std.debug.print("{s}: {s} {s} failed\n{s}{s}\n", .{ name, std.fs.path.basename(argv[0]), argv[1], r.stdout, r.stderr });
    return false;
}
