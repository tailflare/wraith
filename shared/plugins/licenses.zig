//! A plugin's licences: its own, in `LICENSE`, and those of what it uses, a file each in `licenses/`.

const std = @import("std");
const lib_files = @import("lib_files");
const W = @import("wraith").Wraith;

const Allocator = std.mem.Allocator;

/// Its own.
pub const own_name = "LICENSE";

/// Files named like `10-Example.md`. The number, if there's one, orders them and isn't shown.
pub const folder_name = "licenses";

/// Whether there are any in the plugin's `folder`.
pub fn has(a: Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!bool {
    for ([_][]const u8{ own_name, folder_name }) |name| {
        const path = try std.fs.path.join(a, &.{ folder, name });
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return true else |_| {}
    }
    return false;
}

/// The ones in the plugin's `folder`, its own first, as `title`. `a` should be an arena.
pub fn read(a: Allocator, io: std.Io, folder: []const u8, title: []const u8) ![]const W.PluginLicense {
    var out: std.ArrayList(W.PluginLicense) = .empty;
    if (std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ folder, own_name }), a, .unlimited)) |text| {
        try out.append(a, .{ .name = .from(title), .text = .from(try asIs(a, text)) });
    } else |err| if (err != error.FileNotFound) return err;
    const files = try lib_files.read(a, io, try std.fs.path.join(a, &.{ folder, folder_name }));
    const named = try a.alloc(Named, files.len);
    for (files, named) |f, *to| to.* = .of(f);
    std.mem.sort(Named, named, {}, Named.less);
    for (named) |n| try out.append(a, .{ .name = .from(n.name), .text = .from(if (n.is_markdown) n.text else try asIs(a, n.text)) });
    return out.items;
}

const Named = struct {
    number: u32,
    name: []const u8,
    text: []const u8,
    is_markdown: bool,

    fn of(f: lib_files.File) Named {
        const extension = std.fs.path.extension(f.path);
        const is_markdown = std.ascii.eqlIgnoreCase(extension, ".md");
        const whole = if (is_markdown or std.ascii.eqlIgnoreCase(extension, ".txt")) f.path[0 .. f.path.len - extension.len] else f.path;
        const number, const name = if (std.mem.cutScalar(u8, whole, '-')) |parts| if (std.fmt.parseInt(u32, parts[0], 10)) |n| .{ n, parts[1] } else |_| .{ std.math.maxInt(u32), whole } else .{ std.math.maxInt(u32), whole };
        return .{ .number = number, .name = name, .text = f.data, .is_markdown = is_markdown };
    }

    fn less(_: void, x: Named, y: Named) bool {
        if (x.number != y.number) return x.number < y.number;
        return std.ascii.lessThanIgnoreCase(x.name, y.name);
    }
};

/// Plain text as markdown, line for line.
fn asIs(a: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(a, u8, &.{ "```\n", text, "\n```\n" });
}

const tests = struct {
    const testing = std.testing;

    test "its own first, then by number and name, with plain text kept as it is" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(io, ".", a);
        try testing.expect(!try has(a, io, folder));
        try testing.expectEqual(0, (try read(a, io, folder, "Tools")).len);
        try lib_files.write(a, io, folder, &.{
            .{ .path = "licenses/zlib.txt", .data = "one\ntwo" },
            .{ .path = "licenses/10-Some font.md", .data = "# Font" },
            .{ .path = "licenses/2-Lib-x.md", .data = "x" },
        });
        try testing.expect(try has(a, io, folder));
        try lib_files.write(a, io, folder, &.{
            .{ .path = "LICENSE", .data = "mine" },
            .{ .path = "licenses/zlib.txt", .data = "one\ntwo" },
            .{ .path = "licenses/10-Some font.md", .data = "# Font" },
            .{ .path = "licenses/2-Lib-x.md", .data = "x" },
        });
        const all = try read(a, io, folder, "Tools");
        try testing.expectEqual(4, all.len);
        for (all, [_][2][]const u8{ .{ "Tools", "```\nmine\n```\n" }, .{ "Lib-x", "x" }, .{ "Some font", "# Font" }, .{ "zlib", "```\none\ntwo\n```\n" } }) |one, want| {
            try testing.expectEqualStrings(want[0], one.name.slice());
            try testing.expectEqualStrings(want[1], one.text.slice());
        }
    }
};

test {
    _ = tests;
}
