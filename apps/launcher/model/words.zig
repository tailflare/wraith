//! Turns games' details into text.

const std = @import("std");
const W = @import("wraith").Wraith;
const Win32 = @import("lib_os").sys.Win32;

/// Its name, else its id.
pub fn nameOf(g: *const W.Install) []const u8 {
    return g.name.optional() orelse g.id.slice();
}

/// Like `3 days ago`, from Unix seconds.
pub fn ago(a: std.mem.Allocator, unix: i64) error{OutOfMemory}![]const u8 {
    return since(a, now() - unix);
}

/// In Unix seconds.
pub fn now() i64 {
    var t: Win32.Foundation.FILETIME = undefined;
    Win32.System.SystemInformation.GetSystemTimeAsFileTime(&t);
    const ticks = (@as(u64, t.dwHighDateTime) << 32) | t.dwLowDateTime;
    return @intCast(ticks / 10_000_000 - 11_644_473_600);
}

fn since(a: std.mem.Allocator, seconds: i64) error{OutOfMemory}![]const u8 {
    const day = 86400;
    for ([_]struct { i64, []const u8 }{ .{ day * 365, "year" }, .{ day * 30, "month" }, .{ day * 7, "week" }, .{ day, "day" }, .{ 3600, "hour" } }) |unit| {
        const n = @divTrunc(seconds, unit[0]);
        if (n >= 1) return std.fmt.allocPrint(a, "{d} {s}{s} ago", .{ n, unit[1], if (n == 1) "" else "s" });
    }
    return "just now";
}

/// Ignores case, and sorts numbers by value.
pub fn orderNames(x: []const u8, y: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const n = digits(x, &i);
            const m = digits(y, &j);
            const order = std.math.order(n.len, m.len).differ() orelse std.mem.order(u8, n, m);
            if (order != .eq) return order;
            continue;
        }
        const order = std.math.order(std.ascii.toLower(x[i]), std.ascii.toLower(y[j]));
        if (order != .eq) return order;
        i += 1;
        j += 1;
    }
    return std.math.order(x.len - i, y.len - j);
}

/// Reads the number at `at` without leading zeros, and moves past it.
fn digits(s: []const u8, at: *usize) []const u8 {
    const from = at.*;
    while (at.* < s.len and std.ascii.isDigit(s[at.*])) at.* += 1;
    return std.mem.trimStart(u8, s[from..at.*], "0");
}

/// Like `Unity 2021.3.16 · IL2CPP`.
pub fn detected(a: std.mem.Allocator, d: W.EngineInfo) error{OutOfMemory}![]const u8 {
    const version = d.version.slice();
    const variant = d.variant.slice();
    return std.mem.concat(a, u8, &.{ d.label.slice(), if (version.len > 0) " " else "", version, if (variant.len > 0) " · " else "", variant });
}

/// The player's pick of a game's exe, or the one it's known to be.
pub fn exeOf(g: *const W.Install, picked: ?[]const u8) ?[]const u8 {
    return picked orelse g.launch.gameExe.optional();
}

pub fn size(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    const n: f64 = @floatFromInt(bytes);
    if (bytes >= 1 << 30) return std.fmt.allocPrint(a, "{d:.1} GB", .{n / (1 << 30)});
    if (bytes >= 1 << 20) return std.fmt.allocPrint(a, "{d:.0} MB", .{n / (1 << 20)});
    return std.fmt.allocPrint(a, "{d:.0} KB", .{@max(n / 1024, 1)});
}

/// `path` relative to `folder`, if it's inside.
pub fn within(folder: []const u8, path: []const u8) []const u8 {
    const f = std.mem.trimEnd(u8, folder, "\\");
    return if (path.len > f.len + 1 and std.ascii.startsWithIgnoreCase(path, f) and path[f.len] == '\\') path[f.len + 1 ..] else path;
}

/// Splits a command line into words, with quotes around ones with spaces.
pub fn split(a: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == ' ') {
            i += 1;
            continue;
        }
        const quoted = line[i] == '"';
        const from = if (quoted) i + 1 else i;
        const end = std.mem.findScalarPos(u8, line, from, if (quoted) '"' else ' ') orelse line.len;
        try out.append(a, line[from..end]);
        i = end + 1;
    }
    return out.items;
}

/// Splits a command line into an exe path and arguments, at the closing quote, `.exe` or first space.
pub fn command(line: []const u8) struct { []const u8, []const u8 } {
    const typed = std.mem.trim(u8, line, " ");
    if (typed.len > 0 and typed[0] == '"') {
        const end = std.mem.findScalarPos(u8, typed, 1, '"') orelse typed.len;
        return .{ typed[1..end], typed[@min(end + 1, typed.len)..] };
    }
    var i: usize = 0;
    const end = while (std.ascii.findIgnoreCasePos(typed, i, ".exe")) |at| : (i = at + 1) {
        if (at + 4 == typed.len or typed[at + 4] == ' ') break at + 4;
    } else std.mem.findScalar(u8, typed, ' ') orelse typed.len;
    return .{ typed[0..end], typed[end..] };
}

test "an exe's path and what's after it" {
    const exe = "C:\\My Games\\a.exe";
    for ([_][3][]const u8{
        .{ "", "", "" },
        .{ " \"" ++ exe ++ "\" -x", exe, " -x" },
        .{ "\"" ++ exe, exe, "" },
        .{ exe ++ " -x b.exe", exe, " -x b.exe" },
        .{ "C:\\a.exes\\b.EXE", "C:\\a.exes\\b.EXE", "" },
        .{ "game -x", "game", " -x" },
    }) |one| {
        const path, const rest = command(one[0]);
        try std.testing.expectEqualStrings(one[1], path);
        try std.testing.expectEqualStrings(one[2], rest);
    }
}

test "names in order" {
    const t = std.testing;
    try t.expectEqual(.lt, orderNames("Portal 2", "portal 10"));
    try t.expectEqual(.lt, orderNames("Portal", "Portal 2"));
    try t.expectEqual(.eq, orderNames("Half-Life 02", "half-life 2"));
    try t.expectEqual(.gt, orderNames("b", "A"));
}

test "how long ago" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { i64, []const u8 }{ .{ -5, "just now" }, .{ 3599, "just now" }, .{ 3600, "1 hour ago" }, .{ 86400 * 13, "1 week ago" }, .{ 86400 * 800, "2 years ago" } }) |one| try std.testing.expectEqualStrings(one[1], try since(a, one[0]));
}

test "what's typed, a game's files and sizes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const line = try split(a, "\"C:\\My Games\\a.exe\"  -windowed \"\" -x");
    try t.expectEqual(4, line.len);
    try t.expectEqualStrings("C:\\My Games\\a.exe", line[0]);
    try t.expectEqualStrings("-windowed", line[1]);
    try t.expectEqualStrings("", line[2]);
    try t.expectEqualStrings("bin\\a.exe", within("C:\\Game\\", "c:\\game\\bin\\a.exe"));
    try t.expectEqualStrings("C:\\Games\\a.exe", within("C:\\Game", "C:\\Games\\a.exe"));
    try t.expectEqualStrings("1 KB", try size(a, 3));
    try t.expectEqualStrings("12 MB", try size(a, 12 << 20));
    try t.expectEqualStrings("1.5 GB", try size(a, 3 << 29));
}
