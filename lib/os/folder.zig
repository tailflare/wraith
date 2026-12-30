//! What's in a folder, with the sizes and times Windows lists with the names.

const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Storage.FileSystem;

pub const Entry = struct {
    name: []const u8,
    is_folder: bool,

    /// A symbolic link, a junction, or a file that's kept online.
    is_link: bool,

    /// Hidden, or one of the system's.
    is_hidden: bool,

    size: u64,

    /// Milliseconds since 1970.
    modified: i64,
};

const hidden = 0x2;
const system = 0x4;
const directory = 0x10;
const reparse_point = 0x400;

/// 1970, as Windows counts from 1601 in 100 ns.
const unix_epoch = 116_444_736_000_000_000;

/// Every entry of `dir`, opened with `iterate`, in the folder's order. All in `a`, preferably an arena.
pub fn entriesAlloc(a: std.mem.Allocator, dir: std.Io.Dir) error{ OutOfMemory, Unexpected }![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    const Info = F.FILE_FULL_DIR_INFO;
    const room = try a.alignedAlloc(u8, .of(Info), 64 << 10);
    defer a.free(room);
    while (sys.ok(F.GetFileInformationByHandleEx(@fromBackingInt(@bitCast(@intFromPtr(dir.handle))), .FileFullDirectoryInfo, room.ptr, @intCast(room.len)))) {
        var at: usize = 0;
        while (true) {
            const e: *const Info = @ptrCast(@alignCast(room.ptr + at));
            const wide = @as([*]const u16, @ptrCast(&e.FileName))[0 .. e.FileNameLength / 2];
            const attributes: u32 = e.FileAttributes;
            if (!isDots(wide)) try out.append(a, .{
                .name = try std.unicode.wtf16LeToWtf8Alloc(a, wide),
                .is_folder = attributes & directory != 0,
                .is_link = attributes & reparse_point != 0,
                .is_hidden = attributes & (hidden | system) != 0,
                .size = @intCast(e.EndOfFile),
                .modified = @divFloor(e.LastWriteTime - unix_epoch, 10_000),
            });
            if (e.NextEntryOffset == 0) break;
            at += e.NextEntryOffset;
        }
    }
    const why = sys.Win32.Foundation.GetLastError();
    return if (why != .ERROR_NO_MORE_FILES and why != .ERROR_FILE_NOT_FOUND) error.Unexpected else out.items;
}

/// `.` or `..`.
fn isDots(name: []const u16) bool {
    for (name) |c| if (c != '.') return false;
    return name.len <= 2;
}

const tests = struct {
    const testing = std.testing;

    test entriesAlloc {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try testing.expectEqual(0, (try entriesAlloc(arena.allocator(), tmp.dir)).len);
        try tmp.dir.createDirPath(testing.io, "Folder");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "...a.txt", .data = "four" });
        // Its handle has listed it once
        var again = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer again.close(testing.io);
        const all = try entriesAlloc(arena.allocator(), again);
        try testing.expectEqual(2, all.len);
        for (all) |e| {
            const is_file = std.mem.eql(u8, e.name, "...a.txt");
            try testing.expectEqual(!is_file, e.is_folder);
            if (is_file) try testing.expectEqual(4, e.size);
            try testing.expect(e.modified > 1_600_000_000_000);
        }
    }
};

test {
    _ = tests;
}
