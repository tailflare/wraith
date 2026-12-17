//! The workbench's watches: what uses memory, and what instructions use. Results stay until watched again. Only four run at once. Tool thread only.

const std = @import("std");
const W = @import("wraith").Wraith;

const Watching = @This();

a: std.mem.Allocator,
api: W.Api,

/// Started first, first.
all: std.ArrayList(*One) = .empty,

pub const For = enum {
    writes,
    reads,

    /// What an instruction uses.
    used,
};

pub const One = struct {
    api: W.Api,
    what: For,
    address: usize,
    watch: W.Watch,
    running: bool = true,

    /// When it started, then how long it ran once it's stopped, in seconds.
    time: f64,

    /// Holds its uses, from the last check.
    arena: std.heap.ArenaAllocator,
    uses: []const W.WatchUse = &.{},
    missed: u64 = 0,
    seen: f64 = -1,

    /// The last clicked row's instruction, or its address if that's what it's for.
    picked: usize = 0,

    /// It was stopped to make room for another.
    ousted: bool = false,

    const every = 0.2;

    pub fn look(x: *One) void {
        if (x.seen >= 0 and (x.api.time().real() - x.seen < every or !x.running)) return;
        x.read();
    }

    fn read(x: *One) void {
        x.seen = x.api.time().real();
        _ = x.arena.reset(.retain_capacity);
        x.uses = &.{};
        const uses = x.watch.uses().slice();
        const all = x.arena.allocator().alloc(W.WatchUse, uses.len) catch return;
        @memcpy(all, uses);
        x.uses = all;
        x.missed = x.watch.missed();
    }

    /// For how long, in seconds.
    pub fn lasted(x: *const One) f64 {
        return if (x.running) x.api.time().real() - x.time else x.time;
    }

    pub fn stop(x: *One) void {
        if (!x.running) return;
        x.watch.stop();
        x.time = x.api.time().real() - x.time;
        x.running = false;
        x.read();
    }
};

pub fn deinit(s: *Watching) void {
    for (s.all.items) |x| s.free(x);
    s.all.deinit(s.a);
}

fn free(s: *Watching, x: *One) void {
    x.watch.drop();
    x.arena.deinit();
    s.a.destroy(x);
}

/// The last started at `address`, on memory or an instruction there.
pub fn at(s: *const Watching, address: usize, instruction: bool) ?*One {
    var i = s.all.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.all.items[i];
        if (x.address == address and (x.what == .used) == instruction) return x;
    }
    return null;
}

/// The one started at `address` for `what`.
pub fn find(s: *const Watching, what: For, address: usize) ?*One {
    for (s.all.items) |x| if (x.address == address and x.what == what) return x;
    return null;
}

pub fn remove(s: *Watching, x: *One) void {
    s.free(s.all.orderedRemove(std.mem.findScalar(*One, s.all.items, x) orelse return));
}

pub fn running(s: *const Watching) usize {
    var n: usize = 0;
    for (s.all.items) |x| {
        if (x.running) n += 1;
    }
    return n;
}

/// Afresh, if `address` was watched for it already. With four running, the first of them stops.
pub fn start(s: *Watching, what: For, address: usize, size: usize) (error{OutOfMemory} || W.WatchError.Error)!void {
    if (s.find(what, address)) |x| s.remove(x);
    try s.all.ensureUnusedCapacity(s.a, 1);
    const x = try s.a.create(One);
    errdefer s.a.destroy(x);
    const watch = while (true) {
        const watches = s.api.watches();
        break (switch (what) {
            .used => watches.instruction(address),
            .writes, .reads => watches.memory(address, @intCast(@min(size, 8)), if (what == .writes) .writes else .reads),
        }).get() catch |err| {
            if (err != error.NoneFree) return err;
            const first = for (s.all.items) |one| {
                if (one.running) break one;
            } else return err;
            first.stop();
            first.ousted = true;
            continue;
        };
    };
    x.* = .{ .what = what, .address = address, .watch = watch, .api = s.api, .time = s.api.time().real(), .arena = .init(s.a) };
    s.all.appendAssumeCapacity(x);
}
