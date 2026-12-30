//! What an exe's built for, from its PE header.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Error = error{ NotFound, Denied, NotAnExe, Unsupported };

pub fn ofExe(io: std.Io, exe: []const u8) Error!W.Arch {
    var buf: [4096]u8 = undefined;
    const head = std.Io.Dir.cwd().readFile(io, exe, &buf) catch |err| return switch (err) {
        error.FileNotFound => error.NotFound,
        error.AccessDenied => error.Denied,
        else => error.NotAnExe,
    };
    if (head.len < 0x40 or !std.mem.eql(u8, head[0..2], "MZ")) return error.NotAnExe;
    const pe: usize = std.mem.readInt(u32, head[0x3C..0x40], .little);
    if (pe + 6 > head.len or !std.mem.eql(u8, head[pe..][0..4], "PE\x00\x00")) return error.NotAnExe;
    return switch (@as(std.coff.IMAGE.FILE.MACHINE, @fromBackingInt(std.mem.readInt(u16, head[pe + 4 ..][0..2], .little)))) {
        .I386 => .x86,
        .AMD64 => .x64,
        else => error.Unsupported,
    };
}

pub const tests = struct {
    test ofExe {
        const testing = std.testing;
        const Tree = @import("tests.zig").Tree;
        var tree: Tree = try .init(&.{"empty.exe"});
        defer tree.deinit();
        try tree.write("old.exe", &fake(.I386));
        try tree.write("new.exe", &fake(.AMD64));
        try testing.expectEqual(.x86, try ofExe(testing.io, tree.path("old.exe")));
        try testing.expectEqual(.x64, try ofExe(testing.io, tree.path("new.exe")));
        try testing.expectError(error.NotAnExe, ofExe(testing.io, tree.path("empty.exe")));
        try testing.expectError(error.NotFound, ofExe(testing.io, tree.path("gone.exe")));
    }

    /// The start of an exe for `machine`, for tests.
    pub fn fake(machine: std.coff.IMAGE.FILE.MACHINE) [0x46]u8 {
        var head: [0x46]u8 = @splat(0);
        head[0..2].* = "MZ".*;
        head[0x3C] = 0x40;
        head[0x40..0x44].* = "PE\x00\x00".*;
        std.mem.writeInt(u16, head[0x44..0x46], @backingInt(machine), .little);
        return head;
    }
};

test {
    _ = tests;
}
