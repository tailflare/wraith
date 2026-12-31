//! Wwise's `.pck`: banks and sounds in one file, some in several languages.

const std = @import("std");
const reading = @import("../reading.zig");
const int = reading.int;

const Package = @This();

banks: []const File = &.{},
sounds: []const File = &.{},
languages: []const Language = &.{},

pub const File = struct { id: u64, at: u64, size: u64, language: u32 };

const Language = struct { id: u32, name: []const u8 };

/// `file` is a `W.ByteReader` or bytes. `deinit` it.
pub fn read(a: std.mem.Allocator, file: anytype) reading.Error!Package {
    const start = try reading.read(a, file, 0, 8);
    defer a.free(start);
    if (!std.mem.eql(u8, start[0..4], "AKPK")) return error.Unreadable;
    const head = try reading.read(a, file, 8, int(u32, start, 4));
    defer a.free(head);
    if (head.len < 16) return error.Unreadable;
    // Its version, then the size of each table. Older ones don't have the last
    var sizes: [4]u32 = @splat(0);
    for (sizes[0..3], 1..) |*s, i| s.* = int(u32, head, i * 4);
    var at: usize = 16;
    if (at + sum(sizes[0..3]) < head.len) {
        if (head.len < 20) return error.Unreadable;
        sizes[3] = int(u32, head, 16);
        at = 20;
    }
    if (at + sum(&sizes) > head.len) return error.Unreadable;
    var tables: [4][]const u8 = undefined;
    for (sizes, &tables) |size, *t| {
        t.* = head[at..][0..size];
        at += size;
    }
    var p: Package = .{};
    errdefer p.deinit(a);
    p.languages = try languagesIn(a, tables[0]);
    p.banks = try filesIn(a, &.{.{ tables[1], u32 }});
    p.sounds = try filesIn(a, &.{ .{ tables[2], u32 }, .{ tables[3], u64 } });
    return p;
}

fn sum(sizes: []const u32) u64 {
    var all: u64 = 0;
    for (sizes) |s| all += s;
    return all;
}

pub fn deinit(p: *Package, a: std.mem.Allocator) void {
    a.free(p.banks);
    a.free(p.sounds);
    for (p.languages) |l| a.free(l.name);
    a.free(p.languages);
}

/// Null for what's in none, like most effects.
pub fn languageOf(p: *const Package, f: File) ?[]const u8 {
    if (f.language == 0) return null;
    for (p.languages) |l| if (l.id == f.language) return l.name;
    return null;
}

/// Each table's bytes, and the type of its ids.
fn filesIn(a: std.mem.Allocator, tables: anytype) reading.Error![]const File {
    var files: std.ArrayList(File) = .empty;
    errdefer files.deinit(a);
    inline for (tables.*) |given| {
        const table, const Id = given;
        const wide = @sizeOf(Id) + 16;
        if (table.len >= 4) {
            const count = int(u32, table, 0);
            if (count > (table.len - 4) / wide) return error.Unreadable;
            for (0..count) |i| {
                const row = table[4 + i * wide ..][0..wide];
                const rest = row[@sizeOf(Id)..];
                try files.append(a, .{
                    .id = int(Id, row, 0),
                    // In blocks, or bytes if that's 0
                    .at = @as(u64, int(u32, rest, 8)) * @max(1, int(u32, rest, 0)),
                    .size = int(u32, rest, 4),
                    .language = int(u32, rest, 12),
                });
            }
        }
    }
    return files.toOwnedSlice(a);
}

fn languagesIn(a: std.mem.Allocator, table: []const u8) reading.Error![]const Language {
    if (table.len < 4) return &.{};
    const count = int(u32, table, 0);
    if (count > (table.len - 4) / 8) return error.Unreadable;
    var all: std.ArrayList(Language) = .empty;
    errdefer {
        for (all.items) |l| a.free(l.name);
        all.deinit(a);
    }
    try all.ensureTotalCapacityPrecise(a, count);
    for (0..count) |i| {
        const at = int(u32, table, 4 + i * 8);
        if (at >= table.len) return error.Unreadable;
        all.appendAssumeCapacity(.{ .id = int(u32, table, 8 + i * 8), .name = try textIn(a, table[at..]) });
    }
    return all.toOwnedSlice(a);
}

/// UTF-16 on Windows, and UTF-8 elsewhere.
fn textIn(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    if (bytes.len < 2 or bytes[1] != 0) return a.dupe(u8, std.mem.sliceTo(bytes, 0));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    // Languages are named in ASCII
    var i: usize = 0;
    while (i + 1 < bytes.len and int(u16, bytes, i) != 0) : (i += 2) try out.append(a, std.math.cast(u7, int(u16, bytes, i)) orelse '?');
    return out.toOwnedSlice(a);
}

const tests = struct {
    const testing = std.testing;

    fn number(comptime n: u32) *const [4]u8 {
        return comptime &std.mem.toBytes(std.mem.nativeToLittle(u32, n));
    }

    const languages = number(2) ++ number(20) ++ number(0) ++ number(28) ++ number(1) ++ "s\x00f\x00x\x00\x00\x00" ++ "J\x00P\x00\x00\x00\x00\x00";
    const bank = number(1) ++ number(5) ++ number(1) ++ number(60) ++ number(200) ++ number(0);
    const sounds = number(2) ++ number(7) ++ number(16) ++ number(3) ++ number(20) ++ number(0) ++ number(8) ++ number(0) ++ number(4) ++ number(330) ++ number(1);
    const external = number(1) ++ number(9) ++ number(1) ++ number(1) ++ number(2) ++ number(340) ++ number(1);

    test "a package's banks and sounds are found, with their languages" {
        const a = testing.allocator;
        const tables = languages ++ bank ++ sounds ++ external;
        const file: []const u8 = "AKPK" ++ comptime number(20 + tables.len) ++ number(1) ++ number(languages.len) ++ number(bank.len) ++ number(sounds.len) ++ number(external.len) ++ tables;
        var p: Package = try .read(a, file);
        defer p.deinit(a);
        try testing.expectEqualSlices(File, &.{.{ .id = 5, .at = 200, .size = 60, .language = 0 }}, p.banks);
        try testing.expectEqualSlices(File, &.{
            .{ .id = 7, .at = 320, .size = 3, .language = 0 },
            .{ .id = 8, .at = 330, .size = 4, .language = 1 },
            .{ .id = (1 << 32) | 9, .at = 340, .size = 2, .language = 1 },
        }, p.sounds);
        try testing.expectEqual(null, p.languageOf(p.sounds[0]));
        try testing.expectEqualStrings("JP", p.languageOf(p.sounds[1]).?);
    }

    test "an older one has no table of sounds from outside" {
        const a = testing.allocator;
        const tables = languages ++ bank ++ sounds;
        const file: []const u8 = "AKPK" ++ comptime number(16 + tables.len) ++ number(1) ++ number(languages.len) ++ number(bank.len) ++ number(sounds.len) ++ tables;
        var p: Package = try .read(a, file);
        defer p.deinit(a);
        try testing.expectEqual(2, p.sounds.len);
        for ([_][]const u8{ "", "BKHD....", file[0 .. file.len - 1] }) |bad| try testing.expectError(error.Unreadable, read(a, bad));
    }
};

test {
    _ = tests;
}
