//! What plugins are called, by id. The tool's thread's.

const std = @import("std");
const rt = @import("skry_rt_zig");
const StringPool = @import("lib_memory").StringPool;
const W = @import("wraith").Wraith;

const Titles = @This();

const io = std.Io.Threaded.global_single_threaded.io();

api: W.Api,
a: std.mem.Allocator,
names: StringPool,
by_id: std.hash_map.String([]const u8) = .empty,

/// Asked since the last frame, so an id no plugin has is asked after once in each.
fresh: bool = false,

pub fn init(a: std.mem.Allocator, api: W.Api) Titles {
    return .{ .api = api, .a = a, .names = .init(a) };
}

pub fn deinit(t: *Titles) void {
    t.by_id.deinit(t.a);
    t.names.deinit();
}

/// Once a frame.
pub fn frame(t: *Titles) void {
    t.fresh = false;
}

/// `id`'s, or the id itself if it has gone. Wraith's own is empty.
pub fn of(t: *Titles, id: []const u8) []const u8 {
    if (id.len == 0) return "Wraith";
    if (t.by_id.get(id)) |title| return title;
    if (!t.fresh) t.ask() catch {};
    return t.by_id.get(id) orelse id;
}

fn ask(t: *Titles) !void {
    t.fresh = true;
    const all = (try rt.await(io, t.api.plugins().list())).slice();
    t.by_id.clearRetainingCapacity();
    for (all) |p| try t.by_id.put(t.a, try t.names.intern(p.id.slice()), try t.names.intern(p.title.slice()));
}
