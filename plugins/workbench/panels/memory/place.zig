//! Which of the calls in a trace is the one that says where it is.

const std = @import("std");

/// Files between the caller and the heap: allocators, containers, promises and calls into Wraith.
const files = [_][]const u8{ "Allocator.zig", "ArenaAllocator.zig", "array_list.zig", "array_hash_map.zig", "hash_map.zig", "heap.zig", "promise.zig", "skryrt.zig", "Fibers.zig", "wraith.zig", "skry.zig", "fmt.zig", "Writer.zig", "unicode.zig" };
const functions = [_][]const u8{ "alloc", "holdAlloc", "remap", "resize", "ImGui::MemAlloc", "ImGui_MemAlloc", "operator new" };

/// The first of `frames` that isn't one of those, or 0.
pub fn of(frames: []const []const u8) usize {
    for (frames, 0..) |text, i| {
        const f: Frame = .read(text);
        const plumbing = for (files) |one| {
            if (std.mem.eql(u8, f.file, one)) break true;
        } else for (functions) |one| {
            if (std.mem.eql(u8, f.function, one)) break true;
        } else std.mem.startsWith(u8, f.function, "ImVector");
        if (!plumbing) return i;
    }
    return 0;
}

/// The parts of `game.exe!update+0x12 main.zig:34`. Other text is all function.
pub const Frame = struct {
    function: []const u8,
    file: []const u8 = "",

    /// With its line.
    at: []const u8 = "",

    pub fn read(text: []const u8) Frame {
        const bang = std.mem.findScalar(u8, text, '!') orelse return .{ .function = text };
        const rest = text[bang + 1 ..];
        const plus = std.mem.findLast(u8, rest, "+0x") orelse return .{ .function = rest };
        var f: Frame = .{ .function = rest[0..plus] };
        const space = std.mem.findScalar(u8, rest[plus..], ' ') orelse return f;
        f.at = rest[plus + space + 1 ..];
        f.file = f.at[0 .. std.mem.findScalarLast(u8, f.at, ':') orelse f.at.len];
        return f;
    }
};

const tests = struct {
    test "the first call that isn't an allocator's" {
        const frames = [_][]const u8{ "a.dll!alloc+0x1 root.zig:20", "a.dll!dupe+0x40 Allocator.zig:400", "a.dll!take+0x12 Memory.zig:34", "a.dll!draw+0x9 Dock.zig:5" };
        try std.testing.expectEqual(2, of(&frames));
        try std.testing.expectEqual(0, of(frames[0..2]));
        const f: Frame = .read(frames[2]);
        try std.testing.expectEqualStrings("take", f.function);
        try std.testing.expectEqualStrings("Memory.zig", f.file);
        try std.testing.expectEqualStrings("Memory.zig:34", f.at);
        try std.testing.expectEqualStrings("game.exe+0x10", Frame.read("game.exe+0x10").function);
    }
};

test {
    _ = tests;
}
