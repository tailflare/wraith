//! What sounds were called in Wwise, from the `SoundbanksInfo.xml` or `.json` some games leave beside their banks.

const std = @import("std");

const Names = @This();

all: std.hash_map.Auto(u64, []const u8) = .empty,

pub fn deinit(n: *Names, a: std.mem.Allocator) void {
    var it = n.all.valueIterator();
    while (it.next()) |name| a.free(name.*);
    n.all.deinit(a);
}

pub fn isInfo(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "SoundbanksInfo.xml") or std.ascii.eqlIgnoreCase(name, "SoundbanksInfo.json");
}

pub fn of(n: *const Names, sound: u64) ?[]const u8 {
    return n.all.get(sound);
}

/// Adds those in `text`, a whole file.
pub fn add(n: *Names, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
    const is_xml = std.mem.startsWith(u8, std.mem.trimStart(u8, text, "\xef\xbb\xbf \r\n\t"), "<");
    const id_mark, const name_mark, const end = if (is_xml) .{ "<File Id=\"", "<ShortName>", "</" } else .{ "\"Id\": \"", "\"ShortName\": \"", "\"" };
    // Each sound has its id first, then its name
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, name_mark)) |found| {
        const before = text[at..found];
        const start = found + name_mark.len;
        at = std.mem.indexOfPos(u8, text, start, end) orelse return;
        const id_at = (std.mem.lastIndexOf(u8, before, id_mark) orelse continue) + id_mark.len;
        const id = std.fmt.parseInt(u64, std.mem.sliceTo(before[id_at..], '"'), 10) catch continue;
        const entry = try n.all.getOrPut(a, id);
        if (entry.found_existing) continue;
        entry.value_ptr.* = plain(a, text[start..at]) catch |err| {
            n.all.removeByPtr(entry.key_ptr);
            return err;
        };
    }
}

/// A file's name, without its folder and ending.
fn plain(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const name = path[if (std.mem.lastIndexOfAny(u8, path, "\\/")) |i| i + 1 else 0..];
    const stem = if (std.ascii.endsWithIgnoreCase(name, ".wav")) name[0 .. name.len - ".wav".len] else name;
    const spaced = try std.mem.replaceOwned(u8, a, stem, "&apos;", "'");
    defer a.free(spaced);
    return std.mem.replaceOwned(u8, a, spaced, "&amp;", "&");
}

const tests = struct {
    const testing = std.testing;

    fn expectNames(text: []const u8) !void {
        const a = testing.allocator;
        var n: Names = .{};
        defer n.deinit(a);
        try n.add(a, text);
        try testing.expectEqual(2, n.all.count());
        try testing.expectEqualStrings("Loop 1.1", n.of(12).?);
        try testing.expectEqualStrings("Hit", n.of(34).?);
        try testing.expectEqual(null, n.of(56));
    }

    test "sounds are named by either kind of file" {
        try expectNames(
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<SoundBank Id="99"><ShortName>Music</ShortName><Media>
            \\<File Id="12" Language="SFX"><ShortName>Music\Boss\Loop 1.1.wav</ShortName></File>
            \\<File Id="34" Language="SFX"><ShortName>Hit.wav</ShortName></File>
            \\<File Id="12" Language="SFX"><ShortName>Loop 1.1.wav</ShortName></File>
        );
        try expectNames(
            \\{ "SoundBanks": [ { "Media": [
            \\  { "Id": "12", "Language": "SFX", "ShortName": "Music\\Boss\\Loop 1.1.wav" },
            \\  { "Id": "34", "ShortName": "Hit.wav" } ] } ] }
        );
    }
};

test {
    _ = tests;
}
