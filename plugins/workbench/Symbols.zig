//! Symbol names for code, looked up on demand and cached. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Frame = @import("panels/memory/place.zig").Frame;
const wraith = @import("wraith");
const W = wraith.Wraith;

const Symbols = @This();

const Asking = @TypeOf(@as(W.Usage, undefined).describe(undefined));

a: std.mem.Allocator,
api: W.Api,
arena: std.heap.ArenaAllocator,

/// By address. Empty if it couldn't be read.
known: std.hash_map.Auto(usize, []const u8) = .empty,

wanted: std.ArrayList(usize) = .empty,

/// Addresses `asking` is for.
asked: std.ArrayList(usize) = .empty,
asking: ?Asking = null,

/// Clears past this, as a running thread is always somewhere new.
const most = 1 << 15;

pub fn init(a: std.mem.Allocator, api: W.Api) Symbols {
    return .{ .a = a, .api = api, .arena = .init(a) };
}

pub fn deinit(s: *Symbols) void {
    if (s.asking) |p| p.drop();
    s.asked.deinit(s.a);
    s.wanted.deinit(s.a);
    s.known.deinit(s.a);
    s.arena.deinit();
}

/// Call each frame.
pub fn follow(s: *Symbols) void {
    if (s.asking != null) {
        const got = lib_view.answered(&s.asking) orelse return;
        s.take(got) catch {};
        s.asked.clearRetainingCapacity();
    }
    if (s.wanted.items.len == 0) return;
    std.mem.swap(std.ArrayList(usize), &s.wanted, &s.asked);
    const p = s.api.usage().describe(s.asked.items);
    if (p.table != null) s.asking = p else s.asked.clearRetainingCapacity();
}

fn take(s: *Symbols, got: anyerror![]wraith.skry.String) !void {
    if (s.known.count() > most) {
        s.known.clearRetainingCapacity();
        _ = s.arena.reset(.retain_capacity);
    }
    const found = try got;
    try s.known.ensureUnusedCapacity(s.a, @intCast(s.asked.items.len));
    for (s.asked.items, found) |address, text| s.known.putAssumeCapacity(address, try short(s.arena.allocator(), text.slice()));
}

/// Null until known.
pub fn of(s: *Symbols, address: usize) ?[]const u8 {
    if (s.known.get(address)) |text| return if (text.len > 0) text else null;
    for ([_][]const usize{ s.wanted.items, s.asked.items }) |all| if (std.mem.findScalar(usize, all, address) != null) return null;
    s.wanted.append(s.a, address) catch {};
    return null;
}

/// Like `update main.zig:34`, or `ntdll.dll!NtClose` without a line. Empty without either.
fn short(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, text, '!') == null) return "";
    const f: Frame = .read(text);
    if (f.at.len > 0) return std.fmt.allocPrint(a, "{s} {s}", .{ f.function, f.at });
    return a.dupe(u8, text[0 .. std.mem.findLast(u8, text, "+0x") orelse text.len]);
}

const tests = struct {
    test "a line of what's known of it" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualStrings("update main.zig:34", try short(a, "game.exe!update+0x12 main.zig:34"));
        try std.testing.expectEqualStrings("ntdll.dll!NtClose", try short(a, "ntdll.dll!NtClose+0x14"));
        try std.testing.expectEqualStrings("", try short(a, "game.exe+0x1234"));
    }
};

test {
    _ = tests;
}
