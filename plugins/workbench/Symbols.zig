//! Symbol names for code, looked up when needed and cached. Only used on the tool's thread.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Frame = @import("panels/memory/place.zig").Frame;
const W = @import("wraith").Wraith;

const Symbols = @This();

const io = std.Io.Threaded.global_single_threaded.io();

const Asking = @TypeOf(@as(W.Usage, undefined).describe(undefined));

a: std.mem.Allocator,
api: W.Api,
arena: std.heap.ArenaAllocator,

/// By address, empty for one that couldn't be read.
known: std.hash_map.Auto(usize, []const u8) = .empty,
wanted: std.ArrayList(usize) = .empty,

/// What `asking` is of.
asked: std.ArrayList(usize) = .empty,
asking: ?Asking = null,

/// More than this and it starts again, as a running thread's always somewhere new.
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

/// Once a frame.
pub fn follow(s: *Symbols) void {
    if (s.asking) |p| {
        if (!p.settled()) return;
        s.asking = null;
        s.take(p) catch {};
        s.asked.clearRetainingCapacity();
    }
    if (s.wanted.items.len == 0) return;
    std.mem.swap(std.ArrayList(usize), &s.wanted, &s.asked);
    const p = s.api.usage().describe(.from(s.asked.items));
    if (p.table != null) s.asking = p else s.asked.clearRetainingCapacity();
}

fn take(s: *Symbols, p: Asking) !void {
    if (s.known.count() > most) {
        s.known.clearRetainingCapacity();
        _ = s.arena.reset(.retain_capacity);
    }
    const found = (try rt.await(io, p)).slice();
    try s.known.ensureUnusedCapacity(s.a, @intCast(s.asked.items.len));
    for (s.asked.items, found) |address, text| s.known.putAssumeCapacity(address, try short(s.arena.allocator(), text.slice()));
}

/// Null if it can't be told, or not yet.
pub fn of(s: *Symbols, address: usize) ?[]const u8 {
    if (s.known.get(address)) |text| return if (text.len > 0) text else null;
    for ([_][]const usize{ s.wanted.items, s.asked.items }) |all| if (std.mem.findScalar(usize, all, address) != null) return null;
    s.wanted.append(s.a, address) catch {};
    return null;
}

/// `update main.zig:34` for one with a line, else like `ntdll.dll!NtClose`. Empty for one with neither.
fn short(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, text, '!') == null) return "";
    const f: Frame = .read(text);
    if (f.at.len > 0) return std.fmt.allocPrint(a, "{s} {s}", .{ f.function, f.at });
    return a.dupe(u8, text[0 .. std.mem.findLast(u8, text, "+0x") orelse text.len]);
}

test "a line of what's known of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("update main.zig:34", try short(a, "game.exe!update+0x12 main.zig:34"));
    try std.testing.expectEqualStrings("ntdll.dll!NtClose", try short(a, "ntdll.dll!NtClose+0x14"));
    try std.testing.expectEqualStrings("", try short(a, "game.exe+0x1234"));
}
