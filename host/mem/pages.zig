//! RWX pages for code we write, near a target or anywhere.
const asm_ = @import("host_asm");
const os = @import("lib_os");

pub const size = os.memory.page_size;
pub const Slice = os.memory.PageSlice;

/// Allocates within `near_range` of `target`, or null if there's no space.
pub const allocNear = os.memory.allocNear;

pub const allocNearSpan = os.memory.allocNearSpan;
pub const allocAny = os.memory.allocAny;
pub const free = os.memory.free;

/// For when nothing near `target` is free. A module's far pages share a zone, so they can reach each other.
pub fn allocFar(target: usize, len: usize) !Slice {
    if (asm_.near_reaches_all) return allocAny(len);
    const key = zoneKey(target);
    if (zoneOf(key)) |at| {
        if (try allocNearSpan(at -| zone_span / 2, at +| zone_span / 2, len)) |page| return page;
    }
    const page = try allocAny(len);
    remember(key, @intFromPtr(page.ptr));
    return page;
}

/// The far zone for `target`: its module, or the 2GB around it.
pub fn zoneKey(target: usize) usize {
    return (os.module.containingBase(target) orelse target) & ~@as(usize, 0x7FFF_FFFF);
}

/// Half the reach either side, so any two pages in a zone reach each other.
const zone_span: usize = if (asm_.near_reaches_all) 0 else asm_.near_range;

const Zone = struct { key: usize, at: usize };
var zones: [32]Zone = @splat(.{ .key = 0, .at = 0 });
var zones_lock: os.sync.Mutex = .{};

fn zoneOf(key: usize) ?usize {
    zones_lock.lock();
    defer zones_lock.unlock();
    for (zones) |z| if (z.at != 0 and z.key == key) return z.at;
    return null;
}

fn remember(key: usize, at: usize) void {
    zones_lock.lock();
    defer zones_lock.unlock();
    // A full table starts over, which only costs a new zone
    const slot = for (&zones) |*z| {
        if (z.at == 0 or z.key == key) break z;
    } else &zones[0];
    slot.* = .{ .key = key, .at = at };
}

const tests = struct {
    const std = @import("std");

    test "far pages for one module reach each other" {
        if (asm_.near_reaches_all) return error.SkipZigTest;
        const base = os.module.mainBase();
        const a = try allocFar(base, 64);
        defer free(a);
        const b = try allocFar(base + 0x100, 64);
        defer free(b);
        const from = @intFromPtr(a.ptr);
        const to = @intFromPtr(b.ptr);
        try std.testing.expect(asm_.encodeNearJmp(from, to + b.len - 1) != null and asm_.encodeNearJmp(to, from + a.len - 1) != null);
    }
};

test {
    _ = tests;
}
