//! Filters the game's assets again as they change. There can be hundreds of thousands, so it runs as a task and not too often. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;

const Finding = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).find(undefined));

/// Seconds between, at least.
const every = 0.5;

/// How long an old query's are left, in seconds.
const late = 0.3;

a: std.mem.Allocator,
api: W.Assets,
time: W.Time,
numbers: std.ArrayList(u32) = .empty,
asking: ?Asking = null,

/// The results are for an old query.
stale: bool = true,

/// `numbers` are for a query that's changed since, at this time.
changed: ?f64 = null,

/// The value of `Assets.changes` when that was asked.
changes: u32 = 0,

/// Its last value, and when it became that.
newest: u32 = 0,
moved: f64 = 0,
began: f64 = 0,

/// When it can be asked again.
next: f64 = 0,

pub fn init(a: std.mem.Allocator, api: W.Api) Finding {
    return .{ .a = a, .api = api.assets(), .time = api.time() };
}

pub fn deinit(f: *Finding) void {
    if (f.asking) |p| _ = p.cancel();
    f.numbers.deinit(f.a);
}

/// The query changed, so what's being found is out of date.
pub fn again(f: *Finding) void {
    if (f.asking) |p| _ = p.cancel();
    f.asking = null;
    f.stale = true;
    f.changed = f.time.real();
}

/// Whether what's there is for an older query, and the new one's taking long enough to notice.
pub fn isLate(f: *const Finding, now: f64) bool {
    return now - (f.changed orelse return false) > late;
}

pub fn isFinding(f: *const Finding) bool {
    return f.asking != null or f.stale;
}

/// Each frame it's seen. True as `numbers` are new.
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
