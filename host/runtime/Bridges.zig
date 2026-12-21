//! The bridge between two units, made the first time something crosses between them. Each unit's owner drops its
//! bridges as it goes.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const skry_rt = @import("skry_rt");
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Bridges = @This();

const log = std.log.scoped(.plugins);

a: Allocator,
lock: os.sync.Mutex = .{},
all: std.ArrayList(Entry) = .empty,

/// A unit as code built with it sees it.
pub const Side = struct { unit: *const Unit, variant: usize };

/// A bridge, and which of its sides the first unit asked for is.
pub const Found = struct { bridge: *skry_rt.Bridge, first: skry_rt.Bridge.Side };

const Entry = struct {
    /// The old side first.
    sides: [2]Side,

    /// Null if neither works as the other, as `why` says.
    bridge: ?*skry_rt.Bridge,
    why: []const u8,
};

/// Once no unit has any.
pub fn deinit(b: *Bridges) void {
    for (b.all.items) |e| b.free(e);
    b.all.deinit(b.a);
}

/// The bridge between `x` and `y`, the older its old side. Null if neither works as the other, `why` saying why in `a`.
pub fn between(b: *Bridges, a: Allocator, x: Side, y: Side, why: *[]const u8) error{OutOfMemory}!?Found {
    b.lock.lock();
    defer b.lock.unlock();
    for (b.all.items) |e| for ([_]u1{ 0, 1 }) |i| if (same(e.sides[i], x) and same(e.sides[1 - i], y)) {
        const bridge = e.bridge orelse {
            why.* = try a.dupe(u8, e.why);
            return null;
        };
        return .{ .bridge = bridge, .first = @fromBackingInt(@intCast(i)) };
    };
    try b.all.ensureUnusedCapacity(b.a, 1);
    const e = try b.make(x, y);
    b.all.appendAssumeCapacity(e);
    const bridge = e.bridge orelse {
        log.warn("{s}", .{e.why});
        why.* = try a.dupe(u8, e.why);
        return null;
    };
    return .{ .bridge = bridge, .first = if (e.sides[0].unit == x.unit) .old else .new };
}

/// Drops the bridges with `u`, as nothing uses it any more.
pub fn forget(b: *Bridges, u: *const Unit) void {
    b.lock.lock();
    defer b.lock.unlock();
    var i: usize = 0;
    while (i < b.all.items.len) {
        const e = b.all.items[i];
        if (e.sides[0].unit != u and e.sides[1].unit != u) {
            i += 1;
            continue;
        }
        b.free(e);
        _ = b.all.swapRemove(i);
    }
}

fn make(b: *Bridges, x: Side, y: Side) error{OutOfMemory}!Entry {
    var scratch: std.heap.ArenaAllocator = .init(b.a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const forward = try lang.compat.compareShared(s, x.unit, y.unit);
    const sides: [2]Side = if (forward.breaks.len == 0) .{ x, y } else if ((try lang.compat.compareShared(s, y.unit, x.unit)).breaks.len == 0) .{ y, x } else {
        return .{ .sides = .{ x, y }, .bridge = null, .why = try std.fmt.allocPrint(b.a, "can't convert between two versions: {s}", .{try std.mem.join(s, ", ", forward.breaks)}) };
    };
    var problems: std.ArrayList([]const u8) = .empty;
    const made = skry_rt.Bridge.create(b.a, sides[0].unit, sides[0].variant, sides[1].unit, sides[1].variant, s, &problems) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .sides = sides, .bridge = null, .why = try std.fmt.allocPrint(b.a, "can't bridge two versions: {t}", .{err}) };
    };
    const bridge = made orelse return .{ .sides = sides, .bridge = null, .why = try std.fmt.allocPrint(b.a, "can't bridge two versions: {s}", .{try std.mem.join(s, ", ", problems.items)}) };
    return .{ .sides = sides, .bridge = bridge, .why = "" };
}

fn free(b: *Bridges, e: Entry) void {
    if (e.bridge) |x| x.destroy();
    b.a.free(e.why);
}

fn same(x: Side, y: Side) bool {
    return x.unit == y.unit and x.variant == y.variant;
}
