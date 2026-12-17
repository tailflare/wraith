//! Filters the game's assets again as they change. There can be hundreds of thousands, so it runs as a task and not too often. Tool thread only.

const std = @import("std");
const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;

const Finding = @This();

const io = std.Io.Threaded.global_single_threaded.io();

const Asking = @TypeOf(@as(W.Assets, undefined).find(undefined));

/// Seconds between, at least.
const every = 0.5;

a: std.mem.Allocator,
api: W.Assets,
numbers: std.ArrayList(u32) = .empty,
asking: ?Asking = null,

/// The results are for an old query.
stale: bool = true,

/// The value of `Assets.changes` when that was asked.
changes: u32 = 0,
began: f64 = 0,

/// When it can be asked again.
next: f64 = 0,

pub fn init(a: std.mem.Allocator, api: W.Api) Finding {
    return .{ .a = a, .api = api.assets() };
}

pub fn deinit(f: *Finding) void {
    if (f.asking) |p| p.drop();
    f.numbers.deinit(f.a);
}

/// The query changed, so what's being found is out of date.
pub fn again(f: *Finding) void {
    if (f.asking) |p| p.drop();
    f.asking = null;
    f.stale = true;
}

/// Each frame it's seen. True as `numbers` are new.
pub fn follow(f: *Finding, now: f64, query: W.AssetQuery) bool {
    var is_new = false;
    if (f.asking) |p| {
        if (!p.settled()) return false;
        f.asking = null;
        f.next = now + @max(every, 4 * (now - f.began));
        if (f.take(p)) is_new = true else |_| {}
    }
    const changes = f.api.changes();
    if (!f.stale and (changes == f.changes or now < f.next)) return is_new;
    const p = f.api.find(query);
    if (p.table == null) return is_new;
    f.asking = p;
    f.stale = false;
    f.changes = changes;
    f.began = now;
    return is_new;
}

fn take(f: *Finding, p: Asking) !void {
    const found = (try rt.await(io, p)).slice();
    try f.numbers.ensureTotalCapacity(f.a, found.len);
    f.numbers.clearRetainingCapacity();
    f.numbers.appendSliceAssumeCapacity(found);
}
