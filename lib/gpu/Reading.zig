//! A texture's levels, or those of a cube's sides, on their way to memory, each in a `Shared`.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Shared = @import("Shared.zig");
const Viewer = @import("d3d11/Viewer.zig");

const Reading = @This();

a: std.mem.Allocator,

/// The biggest first, each side's after the last side's.
levels: []*Shared,
is_cube: bool = false,

pub const Which = struct {
    /// Only levels no bigger than this, or the smallest if they all are. 0 for all.
    largest: u32 = 0,

    /// Only the first of those.
    is_one: bool = false,

    /// Of an array or cube, or a slice of a 3D one. Its last if it has fewer.
    layer: u32 = 0,

    /// All six sides from `layer` on.
    is_cube: bool = false,
};

/// On the thread the game presents on. The device's `send` comes next, then `sent`.
pub fn start(a: std.mem.Allocator, d: root.Device, texture: root.Texture, which: Which, why: *root.Unsupported) root.Error!Reading {
    var levels: std.ArrayList(*Shared) = .empty;
    errdefer {
        for (levels.items) |x| x.release();
        levels.deinit(a);
    }
    for (0..if (which.is_cube) 6 else 1) |side| {
        const layer = which.layer +| @as(u32, @intCast(side));
        try levels.ensureUnusedCapacity(a, 1);
        const first = try d.share(texture, .{ .level = if (which.largest == 0) .{ .at = 0 } else .{ .within = which.largest }, .layer = layer, .is_exact = true }, why);
        levels.appendAssumeCapacity(first);
        if (which.is_cube and first.of.full[0] != first.of.full[1]) {
            why.* = .not_square;
            return error.Unsupported;
        }
        if (which.is_one) continue;
        try levels.ensureUnusedCapacity(a, @max(first.of.levels, 1) - first.of.level);
        for (first.of.level + 1..first.of.levels) |l| levels.appendAssumeCapacity(try d.share(texture, .{ .level = .{ .at = @intCast(l) }, .layer = layer, .is_exact = true }, why));
    }
    return .{ .a = a, .levels = try levels.toOwnedSlice(a), .is_cube = which.is_cube };
}

/// They're with the GPU by mark `at`.
pub fn sent(r: Reading, d: root.Device, at: u64) void {
    for (r.levels) |x| d.sent(x, at);
}

/// Whether `get` has nothing to wait for but our own device.
pub fn isDone(r: Reading) bool {
    return for (r.levels) |x| {
        if (x.state.load(.acquire) == .coming) break false;
    } else true;
}

/// False if they aren't all there after `ms`, or won't be.
pub fn wait(r: Reading, ms: u32) bool {
    const until = os.time.nanos() + @as(u64, ms) * std.time.ns_per_ms;
    return for (r.levels) |x| {
        if (!x.wait(@intCast((until -| os.time.nanos()) / std.time.ns_per_ms))) break false;
    } else true;
}

/// All of them, allocated with `a`, once they're there. Waits for our own device.
pub fn get(r: Reading, reader: *Viewer.Reader, a: std.mem.Allocator) root.Error!root.Read {
    var out = try reader.read(r.a, a, r.levels[0]);
    if (r.levels.len == 1) return out;
    var pixels: std.ArrayList(u8) = .fromOwnedSlice(out.pixels);
    errdefer pixels.deinit(a);
    for (r.levels[1..]) |x| {
        const level = try reader.read(r.a, a, x);
        defer a.free(level.pixels);
        try pixels.appendSlice(a, level.pixels);
    }
    out.pixels = try pixels.toOwnedSlice(a);
    out.levels = @intCast(if (r.is_cube) r.levels.len / 6 else r.levels.len);
    out.is_cube = r.is_cube;
    return out;
}

pub fn drop(r: Reading) void {
    for (r.levels) |x| x.release();
    r.a.free(r.levels);
}

/// All of it at once, for tests.
pub fn now(a: std.mem.Allocator, d: root.Device, texture: root.Texture, which: Which, why: *root.Unsupported) !root.Read {
    const r = try start(a, d, texture, which, why);
    defer r.drop();
    r.sent(d, try d.send(&.{}));
    return r.settled(a, d);
}

/// What's been sent, waited for here, for tests.
pub fn settled(r: Reading, a: std.mem.Allocator, d: root.Device) !root.Read {
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (!r.isDone() and os.time.nanos() < until) : (os.thread.sleepMs(1)) try d.step();
    var reader: Viewer.Reader = .{};
    defer reader.deinit();
    return r.get(&reader, a);
}
