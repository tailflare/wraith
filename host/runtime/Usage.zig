//! `Wraith.Usage`: what `lib_usage` counted, and the process's memory.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const StringPool = @import("lib_memory").StringPool;
const Fibers = @import("host_fibers").Fibers;
const hook = @import("host_hook");
const mem = @import("host_mem");
const wraith = @import("wraith");
const jobs = @import("jobs.zig");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const gpa = usage.heap.named("usage");

const Usage = @This();

const Asked = Skry.Promise(skry.Slice(W.HeapTrace));
const Described = Skry.Promise(skry.Slice(skry.String));

/// What makes its promises, and where the slow ones are looked up.
runtime: rt.Runtime,
fibers: *Fibers,
looking: Fibers.Group = .{},
places: Places = .{},

/// Before its fibers go, and once nothing asks.
pub fn deinit(u: *Usage) void {
    u.looking.wait(u.fibers);
    usage.traces.stop();
    usage.timing.timeCalls(false);
    u.places.deinit();
    os.symbols.release();
}

pub fn figures(u: *Usage) Skry.Promise(W.UsageFigures) {
    return jobs.now(u.runtime, W.UsageFigures, {}, struct {
        fn work(_: void, a: std.mem.Allocator) !W.UsageFigures {
            return read(a);
        }
    }.work);
}

pub fn resetTimings(u: *Usage) Skry.Done {
    usage.timing.resetAll();
    hook.registry.resetTimes();
    return u.done();
}

pub fn timeCalls(u: *Usage, on: bool) Skry.Done {
    usage.timing.timeCalls(on);
    return u.done();
}

pub fn trace(u: *Usage, heaps: []const W.HeapName) Skry.Done {
    u.places.over.store(true, .release);
    if (heaps.len == 0) usage.traces.stop() else usage.traces.follow(heaps, struct {
        fn picked(all: []const W.HeapName, r: *const usage.heap.Record) bool {
            for (all) |one| if (std.mem.eql(u8, one.owner.slice(), r.owner) and std.mem.eql(u8, one.name.slice(), r.name)) return true;
            return false;
        }
    }.picked);
    return u.done();
}

/// In a task, as the first look at a module's symbols reads them from disk.
pub fn traces(u: *Usage) Asked {
    const pair = rt.make(u.runtime, Asked) catch return .none;
    u.looking.start(u.fibers, Look{ .usage = u, .resolver = pair.resolver }, Look.run) catch pair.resolver.fail(.internal);
    return pair.promise;
}

pub fn describe(u: *Usage, addresses: []const usize) Described {
    const pair = rt.make(u.runtime, Described) catch return .none;
    // Nobody else has them until this returns
    const all = rt.holding(&pair.resolver).dupe(usize, addresses) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    u.looking.start(u.fibers, Describing{ .usage = u, .resolver = pair.resolver, .addresses = all }, Describing.run) catch pair.resolver.fail(.internal);
    return pair.promise;
}

fn done(u: *Usage) Skry.Done {
    return .ready(u.runtime);
}

/// Names for allocation places, saved between looks so each is only looked up once.
const Places = struct {
    lock: os.sync.Mutex = .{},

    /// Tracing's started over, and a module can have gone and another be where it was.
    over: os.atomic.Value(bool) = .init(false),

    by_address: std.hash_map.Auto(usize, skry.String) = .empty,

    /// Text that results point to.
    names: StringPool = .init(gpa),

    /// One's text, till it's in `names`.
    said: std.heap.ArenaAllocator = .init(gpa),

    found: std.ArrayList(usage.traces.Trace) = .empty,

    fn deinit(p: *Places) void {
        p.by_address.deinit(gpa);
        p.names.deinit();
        p.said.deinit();
        p.found.deinit(gpa);
    }

    fn at(p: *Places, address: usize) error{OutOfMemory}!skry.String {
        if (p.by_address.get(address)) |name| return name;
        // One back, as it's the return address, which can be on the next line
        _ = p.said.reset(.retain_capacity);
        const a = p.said.allocator();
        const text = try os.symbols.describe(a, address -| 1) orelse try std.fmt.allocPrint(a, "{X}", .{address});
        const name: skry.String = .from(try p.names.intern(text));
        try p.by_address.put(gpa, address, name);
        return name;
    }

    /// Where the heaps followed are allocated from, in `a`.
    fn traces(p: *Places, a: std.mem.Allocator) error{OutOfMemory}![]W.HeapTrace {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.over.swap(false, .acquire)) p.by_address.clearRetainingCapacity();
        try usage.traces.copy(gpa, &p.found);
        const out = try a.alloc(W.HeapTrace, p.found.items.len);
        var deep: usize = 0;
        for (p.found.items) |*t| deep += t.len;
        var frames = try a.alloc(skry.String, deep);
        for (out, p.found.items) |*to, *t| {
            for (frames[0..t.len], t.callers()) |*frame, address| frame.* = try p.at(address);
            to.* = .{
                .heap = .{ .owner = .from(t.heap.owner), .name = .from(t.heap.name) },
                .liveBytes = t.live_bytes,
                .liveAllocs = t.live_allocs,
                .allocs = t.allocs,
                .frames = .from(frames[0..t.len]),
            };
            frames = frames[t.len..];
        }
        return out;
    }
};

const Look = struct {
    usage: *Usage,
    resolver: rt.Resolver,

    fn run(l: Look) void {
        l.usage.fibers.runBlocking(l, answer);
    }

    fn answer(l: Look) void {
        const found = l.usage.places.traces(rt.holding(&l.resolver)) catch return l.resolver.fail(.internal);
        rt.resolve(l.resolver, skry.Slice(W.HeapTrace).from(found));
    }
};

const Describing = struct {
    usage: *Usage,
    resolver: rt.Resolver,
    addresses: []const usize,

    fn run(x: Describing) void {
        x.usage.fibers.runBlocking(x, answer);
    }

    fn answer(x: Describing) void {
        const found = x.look(rt.holding(&x.resolver)) catch return x.resolver.fail(.internal);
        rt.resolve(x.resolver, skry.Slice(skry.String).from(found));
    }

    fn look(x: Describing, a: std.mem.Allocator) error{OutOfMemory}![]skry.String {
        const out = try a.alloc(skry.String, x.addresses.len);
        for (out, x.addresses) |*to, at| to.* = .from(try os.symbols.describe(a, at) orelse try std.fmt.allocPrint(a, "{X}", .{at}));
        return out;
    }
};

/// The current usage, in `a`, except for names, which are never freed. Skips unused ones.
fn read(a: std.mem.Allocator) error{OutOfMemory}!W.UsageFigures {
    // Each in one block, as they're read over and over
    var heap = usage.heap.first();
    var heaps: std.ArrayList(W.HeapUsage) = try .initCapacity(a, chain(heap));
    while (heap) |h| : (heap = h.next) {
        const allocs = h.allocs.load(.monotonic);
        if (allocs == 0) continue;
        heaps.appendAssumeCapacity(.{
            .owner = .from(h.owner),
            .name = .from(h.name),
            .liveBytes = h.live_bytes.load(.monotonic),
            .peakBytes = h.peak_bytes.load(.monotonic),
            .liveAllocs = h.live_allocs.load(.monotonic),
            .allocs = allocs,
        });
    }
    var timings: std.ArrayList(W.TimingUsage) = .empty;
    try readTimings(a, &timings);
    heap = usage.heap.first();
    while (heap) |h| : (heap = h.next) for (std.enums.values(usage.heap.Record.Call)) |call| {
        const f = h.calls.getPtr(call).get();
        if (f.calls == 0) continue;
        const name = if (h.name.len == 0) @tagName(call) else try std.fmt.allocPrint(a, "{s} {t}", .{ h.name, call });
        try timings.append(a, timed(.heap, h.owner, name, f));
    };
    const m = os.process.memory();
    return .{
        .heaps = .from(heaps.items),
        .timings = .from(timings.items),
        .process = .{ .workingSet = m.working_set, .peakWorkingSet = m.peak_working_set, .privateBytes = m.private },
    };
}

/// Every timing, each after what it ran inside.
fn readTimings(a: std.mem.Allocator, to: *std.ArrayList(W.TimingUsage)) error{OutOfMemory}!void {
    const game = usage.timing.game.tally.get();
    var first = timed(.frame, "", "", game);
    first.id = usage.timing.game.id;
    try to.append(a, first);
    var said: std.hash_map.Auto(*const usage.timing.Node, void) = .empty;
    try said.put(a, &usage.timing.game, {});
    try said.put(a, &usage.timing.background, {});
    var at = usage.timing.first();
    while (at) |r| : (at = r.next) {
        var node = r.nodes.load(.acquire);
        while (node) |n| : (node = n.next) if (n.tally.get().calls > 0) try readNode(a, to, &said, n);
    }
}

fn readNode(a: std.mem.Allocator, to: *std.ArrayList(W.TimingUsage), said: *std.hash_map.Auto(*const usage.timing.Node, void), n: *usage.timing.Node) error{OutOfMemory}!void {
    if ((try said.getOrPut(a, n)).found_existing) return;
    if (n.within) |w| try readNode(a, to, said, w);
    const r = n.record;
    const name = if (r.kind == .hook) try mem.Symbols.local.describe(a, r.address) orelse try std.fmt.allocPrint(a, "{X}", .{r.address}) else r.name;
    var out = timed(switch (r.kind) {
        inline else => |k| @field(W.TimingKind, @tagName(k)),
    }, r.owner, name, n.tally.get());
    out.id = n.id;
    out.within = if (n.within) |w| w.id else 0;
    try to.append(a, out);
}

fn timed(kind: W.TimingKind, owner: []const u8, name: []const u8, f: usage.timing.Figures) W.TimingUsage {
    return .{ .id = 0, .within = 0, .kind = kind, .owner = .from(owner), .name = .from(name), .calls = f.calls, .total = f.total, .longest = f.longest, .last = f.last };
}

/// How many there are from `from` on. New ones go before it.
fn chain(from: anytype) usize {
    var n: usize = 0;
    var at = from;
    while (at) |r| : (at = r.next) n += 1;
    return n;
}

/// `r` as a `Wraith.Heap`.
pub fn heapOf(r: *usage.heap.Record) W.Heap {
    return heapBy(r);
}

/// `x`, which has an `allocator`, as a `Wraith.Heap`.
pub fn heapBy(x: anytype) W.Heap {
    return .from(@as(*Heap(@typeInfo(@TypeOf(x)).pointer.child), @ptrCast(x)));
}

fn Heap(comptime Of: type) type {
    return opaque {
        const Self = @This();

        fn allocator(h: *Self) std.mem.Allocator {
            const x: *Of = @ptrCast(@alignCast(h));
            return x.allocator();
        }

        pub fn alloc(h: *Self, size: usize, alignment: usize, caller: usize) ?*anyopaque {
            return h.allocator().rawAlloc(@max(size, 1), aligned(alignment) orelse return null, caller);
        }

        pub fn resize(h: *Self, memory: *anyopaque, size: usize, alignment: usize, to: usize, caller: usize) bool {
            return h.allocator().rawResize(bytesOf(memory, size), aligned(alignment) orelse return false, @max(to, 1), caller);
        }

        pub fn remap(h: *Self, memory: *anyopaque, size: usize, alignment: usize, to: usize, caller: usize) ?*anyopaque {
            return h.allocator().rawRemap(bytesOf(memory, size), aligned(alignment) orelse return null, @max(to, 1), caller);
        }

        pub fn free(h: *Self, memory: *anyopaque, size: usize, alignment: usize, caller: usize) void {
            h.allocator().rawFree(bytesOf(memory, size), aligned(alignment) orelse return, caller);
        }
    };
}

fn aligned(alignment: usize) ?std.mem.Alignment {
    if (alignment > 4096 or !std.math.isPowerOfTwo(alignment)) return null;
    return .fromByteUnits(alignment);
}

/// No bytes are held as one, so they have an address of their own.
fn bytesOf(memory: *anyopaque, size: usize) []u8 {
    return @as([*]u8, @ptrCast(memory))[0..@max(size, 1)];
}

fn calls(f: W.UsageFigures, owner: []const u8) ?u64 {
    for (f.timings.slice()) |t| if (std.mem.eql(u8, t.owner.slice(), owner)) return t.calls;
    return null;
}

const tests = struct {
    const Scopes = @import("Scopes.zig");

    const testing = std.testing;

    test "a heap holds what it's asked for, counted" {
        const r = try usage.heap.find("example.usage", "things");
        const h = heapOf(r);
        const p = h.alloc(100, 64, 0).?;
        try testing.expect(@intFromPtr(p) % 64 == 0);
        const nothing = h.alloc(0, 1, 0).?;
        try testing.expectEqual(101, r.live_bytes.load(.monotonic));
        try testing.expectEqual(null, h.alloc(8, 3, 0));
        h.free(nothing, 0, 1, 0);
        h.free(p, 100, 64, 0);
        try testing.expectEqual(0, r.live_bytes.load(.monotonic));
    }

    test "a plugin's allocation is traced to the caller it gives" {
        const r = try usage.heap.find("example.usage", "traced");
        const Picked = struct {
            fn only(want: *const usage.heap.Record, x: *const usage.heap.Record) bool {
                return x == want;
            }
        };
        usage.traces.follow(@as(*const usage.heap.Record, r), Picked.only);
        defer usage.traces.stop();
        const h = heapOf(r);
        // Not on the stack, so it's last
        const p = h.alloc(16, 8, 0x1234).?;
        defer h.free(p, 16, 8, 0x1234);
        var all: std.ArrayList(usage.traces.Trace) = .empty;
        defer all.deinit(testing.allocator);
        try usage.traces.copy(testing.allocator, &all);
        try testing.expectEqual(1, all.items.len);
        const callers = all.items[0].callers();
        try testing.expectEqual(0x1234, callers[callers.len - 1]);
    }

    test "figures, by owner and name" {
        const skry_rt = @import("skry_rt");
        const runtime: rt.Runtime = .from(try skry_rt.Runtime.create(testing.allocator));
        defer runtime.drop();
        var fibers: Fibers = undefined;
        try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
        defer fibers.deinit();
        var u: Usage = .{ .runtime = runtime, .fibers = &fibers };
        defer u.deinit();
        const w: W.Usage = .from(&u);
        const r = try usage.heap.find("example.figures", "");
        const bytes = try r.allocator().alloc(u8, 10);
        defer r.allocator().free(bytes);
        const scope = (try Scopes.find("example.figures", "drawing")).api();
        scope.leave(scope.enter());

        defer skry_rt.letGo();
        const f = try rt.await(testing.io, w.figures());
        const heap = for (f.heaps.slice()) |h| {
            if (std.mem.eql(u8, h.owner.slice(), "example.figures")) break h;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(10, heap.liveBytes);
        try testing.expectEqual(1, heap.allocs);
        try testing.expectEqual(1, calls(f, "example.figures"));
        // Parents come first
        for (f.timings.slice(), 0..) |t, i| if (t.within != 0) {
            for (f.timings.slice()[0..i]) |x| {
                if (x.id == t.within) break;
            } else return error.TestUnexpectedResult;
        };
        try testing.expect(f.process.privateBytes > 0);

        try rt.await(testing.io, w.resetTimings());
        try testing.expectEqual(null, calls(try rt.await(testing.io, w.figures()), "example.figures"));

        // Traces allocations until told to stop, and times calls while asked to
        try rt.await(testing.io, w.trace(&[_]W.HeapName{.{ .owner = .from("example.figures"), .name = .empty }}));
        try rt.await(testing.io, w.timeCalls(true));
        const more = try r.allocator().alloc(u8, 30);
        defer r.allocator().free(more);
        try rt.await(testing.io, w.timeCalls(false));
        const found = (try rt.await(testing.io, w.traces()));
        try testing.expectEqual(1, found.len);
        try testing.expectEqualStrings("example.figures", found[0].heap.owner.slice());
        try testing.expectEqual(30, found[0].liveBytes);
        const said = for (found[0].frames.slice()) |frame| {
            if (std.mem.find(u8, frame.slice(), " Usage.zig:") != null) break true;
        } else false;
        try testing.expect(said);
        try testing.expectEqual(1, calls(try rt.await(testing.io, w.figures()), "example.figures"));
        try rt.await(testing.io, w.trace(&.{}));
        try testing.expectEqual(0, (try rt.await(testing.io, w.traces())).len);
    }
};

test {
    _ = tests;
}
