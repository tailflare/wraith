//! Filters the game's assets again as they change. There can be hundreds of thousands, so it runs as a task and not too often. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;

const Finding = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).find(undefined));

/// Least seconds between searches.
const every = 0.5;

/// Seconds an old query's results stay.
const late = 0.3;

a: std.mem.Allocator,
api: W.Assets,
time: W.Time,
numbers: std.ArrayList(u32) = .empty,
asking: ?Asking = null,

stale: bool = true,

/// When the query changed, while `numbers` are for the old one.
changed: ?f64 = null,

changes: u32 = 0,

/// The last `Assets.changes`, and when it changed.
newest: u32 = 0,
moved: f64 = 0,
began: f64 = 0,

next: f64 = 0,

pub fn init(a: std.mem.Allocator, api: W.Api) Finding {
    return .{ .a = a, .api = api.assets(), .time = api.time() };
}

pub fn deinit(f: *Finding) void {
    if (f.asking) |p| _ = p.cancel();
    f.numbers.deinit(f.a);
}

/// For a changed query. Cancels the running search.
pub fn again(f: *Finding) void {
    if (f.asking) |p| _ = p.cancel();
    f.asking = null;
    f.stale = true;
    f.changed = f.time.real();
}

/// The results are for an old query, and the new one is noticeably slow.
pub fn isLate(f: *const Finding, now: f64) bool {
    return now - (f.changed orelse return false) > late;
}

pub fn isFinding(f: *const Finding) bool {
    return f.asking != null or f.stale;
}

/// Call each frame while visible. True when `numbers` are new.
pub fn follow(f: *Finding, now: f64, query: W.AssetQuery) bool {
    var is_new = false;
    const changes = f.api.changes();
    if (changes != f.newest) f.moved = now;
    f.newest = changes;
    if (f.asking != null) {
        const got = lib_view.answered(&f.asking) orelse return false;
        f.next = now + @max(every, 4 * (now - f.began));
        if (f.take(got)) is_new = true else |_| f.stale = true;
    }
    if (!f.stale and (f.newest == f.changes or (now < f.next and now - f.moved < every))) return is_new;
    const p = f.api.find(query);
    if (p.table == null) return is_new;
    f.asking = p;
    f.stale = false;
    f.changes = changes;
    f.began = now;
    return is_new;
}

fn take(f: *Finding, got: anyerror![]const u32) !void {
    const found = try got;
    try f.numbers.ensureTotalCapacity(f.a, found.len);
    f.numbers.clearRetainingCapacity();
    f.numbers.appendSliceAssumeCapacity(found);
    f.changed = null;
}
