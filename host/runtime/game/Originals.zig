//! The game's code before any hooks: copied from memory at start, and read from disk in a task.

const std = @import("std");
const atomic = @import("lib_atomic");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const mem = @import("host_mem");
const L = @import("shared_link").Link;

const Originals = @This();

const log = std.log.scoped(.originals);

const snapshot_gpa = usage.heap.named("game code");
const disk_gpa = usage.heap.named("game exe");

fibers: *Fibers,
snapshot: ?mem.CodeSnapshot = null,
disk: ?mem.DiskImage = null,

/// 1 once the exe's read, or couldn't be, as a futex.
read: atomic.Value(u32) = .init(0),

reading: Fibers.Group = .{},

/// Used by `provideDisk`, as there's only one game.
var current: ?*Originals = null;

/// Copies the code before anything hooks. `held` has the bytes from before our loader. Don't move it until `release`.
pub fn take(o: *Originals, fibers: *Fibers, held: *const L.Held) void {
    o.* = .{ .fibers = fibers };
    o.snapshot = copied();
    if (o.snapshot) |*s| {
        s.put(@intCast(held.at), held.was[0..held.size]);
        s.install();
    }
    current = o;
    _ = mem.originals.setProvider(.disk, provideDisk);
    o.reading.start(fibers, o, readDisk) catch o.done();
}

/// Copies the code again, once a packed game has unpacked it. Before anything asks for it.
pub fn takeUnpacked(o: *Originals) void {
    _ = mem.originals.setProvider(.disk, null);
    o.reading.wait(o.fibers);
    if (o.disk) |*d| d.deinit();
    o.disk = null;
    if (o.snapshot) |*s| s.deinit();
    o.snapshot = copied();
    if (o.snapshot) |*s| s.install();
}

fn copied() ?mem.CodeSnapshot {
    return mem.CodeSnapshot.take(snapshot_gpa, mem.Module.main().base) catch |err| {
        log.warn("can't copy the game's code: {t}", .{err});
        return null;
    };
}

/// Once nothing asks for either.
pub fn release(o: *Originals) void {
    _ = mem.originals.setProvider(.disk, null);
    o.reading.wait(o.fibers);
    current = null;
    if (o.snapshot) |*s| s.deinit();
    if (o.disk) |*d| d.deinit();
}

/// The exe's copy of `start..start+len`. Waits until it's loaded.
fn provideDisk(start: usize, len: usize) ?[*]const u8 {
    const o = current orelse return null;
    while (o.read.load(.acquire) == 0) o.fibers.futexWait(&o.read.raw, 0, false, null) catch unreachable;
    return (o.disk orelse return null).find(start, len);
}

fn done(o: *Originals) void {
    o.read.store(1, .release);
    o.fibers.futexWake(&o.read.raw, std.math.maxInt(u32));
}

fn readDisk(o: *Originals) void {
    defer o.done();
    o.disk = fromDisk(o.fibers.io()) catch |err| return log.warn("can't read the game's exe: {t}", .{err});
}

fn fromDisk(io: std.Io) !mem.DiskImage {
    const main = mem.Module.main();
    const path = try main.path(disk_gpa) orelse return error.NoPath;
    defer disk_gpa.free(path);
    const file = try std.Io.Dir.cwd().readFileAlloc(io, path, disk_gpa, .unlimited);
    defer disk_gpa.free(file);
    return .fromFile(disk_gpa, file, main.base);
}

const tests = struct {
    test "both copies hold the exe's code, and neither answers once released" {
        const testing = std.testing;
        var fibers: Fibers = undefined;
        try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
        defer fibers.deinit();
        var o: Originals = undefined;
        const text = try mem.Module.main().code();
        const held: L.Held = .{ .at = text.start + 64, .size = 2, .was = @splat(0xF1) };
        o.take(&fibers, &held);
        const live: [*]const u8 = @ptrFromInt(text.start);
        for ([_]mem.CodeSource{ .snapshot, .disk }) |source| {
            try testing.expectEqualSlices(u8, live[0..64], mem.originals.find(source, text.start, text.len).?[0..64]);
            try testing.expectEqual(null, mem.originals.find(source, text.start, text.len + 1));
        }
        try testing.expectEqualSlices(u8, &.{ 0xF1, 0xF1, live[66] }, mem.originals.find(.snapshot, text.start + 64, 3).?);
        // As it is in memory now, once that's unpacked
        o.takeUnpacked();
        try testing.expectEqualSlices(u8, live[64..67], mem.originals.find(.snapshot, text.start + 64, 3).?);
        try testing.expectEqual(null, mem.originals.find(.disk, text.start, 16));
        o.release();
        for ([_]mem.CodeSource{ .snapshot, .disk }) |source| try testing.expectEqual(null, mem.originals.find(source, text.start, 16));
    }
};

test {
    _ = tests;
}
