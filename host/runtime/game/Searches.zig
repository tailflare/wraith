//! `Wraith.Searches`: value searches through `host_mem.Search`, on their own threads, with the game paused if asked.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const mem = @import("host_mem");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Game = @import("Game.zig");
const Things = @import("../Things.zig");
const Tasks = @import("../Tasks.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Error = W.SearchError.Error;
const Span = mem.Search.Span;
const atomic = os.atomic;

const gpa = usage.heap.named("searches");

/// The most threads a pass has.
const most = 8;

/// Resume the game if nothing is read for this long, as a read may be waiting on a paused thread.
const stuck_after = 2 * std.time.ns_per_s;

/// Files are told apart by it.
var opened: atomic.Value(u32) = .init(0);

/// A plugin's `Things`, as its searches.
pub const Api = opaque {
    pub fn open(x: *Api, options: W.SearchOptions) skry.Result(W.SearchError, W.Search) {
        const things = x.of();
        const s = Search.create(things, options) catch |err| return .from(rt.explain(things.tasks.runtime, switch (err) {
            error.Unsuited => error.Unsuited,
            else => error.Failed,
        }, "{s}", .{switch (err) {
            error.Unsuited => "unknown value type",
            error.OutOfMemory => "out of memory",
            error.Closing => "the plugin's unloading",
            error.NoRoots => "no folder for its file",
            else => @errorName(err),
        }}));
        return .from(W.Search.from(s));
    }

    pub fn show(_: *Api, kind: W.ValueKind, bytes: []const u8, big: bool) []const u8 {
        const a = Answers.fresh() catch return "";
        var room: [8]u8 = undefined;
        return mem.values.format(kind, mem.values.turned(kind, big, bytes, &room), a.alloc(u8, @max(512, bytes.len * 3)) catch return "");
    }

    fn of(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }
};

const Search = struct {
    thing: Things.Thing,
    engine: mem.Search,
    options: W.SearchOptions,

    /// Guards `said` and `engine`, though a running pass owns the engine.
    lock: os.sync.Mutex = .{},

    /// `progress` is the engine's.
    said: W.SearchState = .{},

    /// It's to end, and so is its pass.
    over: atomic.Value(bool) = .init(false),

    fn create(things: *Things, options: W.SearchOptions) !*Search {
        if (!mem.values.known(options.kind)) return error.Unsuited;
        const io = things.tasks.fibers.io();
        const dir = try (things.settings.store.chosen.roots orelse return error.NoRoots).searches(gpa);
        defer gpa.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const path = try std.fmt.allocPrint(gpa, "{s}\\{d}-{d}.bin", .{ dir, std.os.windows.GetCurrentProcessId(), opened.fetchAdd(1, .monotonic) });
        defer gpa.free(path);
        const s = try gpa.create(Search);
        errdefer gpa.destroy(s);
        s.* = .{
            .thing = .{ .things = things, .end = ended, .destroy = destroy },
            .engine = try .init(gpa, path, .{ .kind = options.kind, .aligned = options.aligned, .ignore_case = options.ignoreCase, .big = options.bigEndian }),
            .options = options,
        };
        errdefer s.engine.deinit();
        try things.add(&s.thing);
        return s;
    }

    fn ended(t: *Things.Thing) void {
        t.as(Search).over.store(true, .release);
    }

    fn destroy(t: *Things.Thing) void {
        const s = t.as(Search);
        s.engine.deinit();
        gpa.destroy(s);
    }

    pub fn first(s: *Search, compare: W.SearchCompare, value: []const u8, to: []const u8) Pass.Promise {
        return Pass.start(s, true, compare, value, to);
    }

    pub fn next(s: *Search, compare: W.SearchCompare, value: []const u8, to: []const u8) Pass.Promise {
        return Pass.start(s, false, compare, value, to);
    }

    pub fn undo(s: *Search) bool {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.said.running or !s.engine.undo()) return false;
        s.said.took = 0;
        s.say();
        return true;
    }

    pub fn state(s: *Search) W.SearchState {
        s.lock.lock();
        defer s.lock.unlock();
        var said = s.said;
        said.progress = if (said.running) s.engine.progress() else 1;
        return said;
    }

    pub fn hits(s: *Search, from: u64, count: u32) skry.ConstSlice(W.SearchHit) {
        const a = Answers.fresh() catch return .empty;
        s.lock.lock();
        defer s.lock.unlock();
        if (s.said.running) return .empty;
        const n: usize = @intCast(@min(count, s.engine.count() -| from));
        const out = a.alloc(W.SearchHit, n) catch return .empty;
        return .from(out[0..s.engine.page(from, out)]);
    }

    pub fn drop(s: *Search) void {
        s.thing.drop();
    }

    /// What the engine has now. Under the lock, with no pass running.
    fn say(s: *Search) void {
        s.said.count = s.engine.count();
        s.said.passes = s.engine.passes;
        s.said.size = @intCast(s.engine.size);
        s.said.undoes = s.engine.undoes;
    }
};

/// One of a search's, as a task of its plugin's that has a thread to itself.
const Pass = struct {
    search: *Search,
    resolver: rt.Resolver,
    first: bool,
    compare: W.SearchCompare,

    /// Holds a copy of the typed text, which is only valid until it starts.
    arena: std.heap.ArenaAllocator,

    value: []const u8 = "",
    to: []const u8 = "",

    const R = skry.Result(W.SearchError, u64);
    const Promise = Skry.Promise(R);

    fn start(s: *Search, is_first: bool, compare: W.SearchCompare, value: []const u8, to: []const u8) Promise {
        const tasks = s.thing.things.tasks;
        const pair = rt.make(tasks.runtime, Promise) catch return .none;
        pair.resolver.carry_on(tasks.queue());
        const p = gpa.create(Pass) catch {
            pair.resolver.fail(.gone);
            return pair.promise;
        };
        p.* = .{ .search = s, .resolver = pair.resolver, .first = is_first, .compare = compare, .arena = .init(gpa) };
        p.begin(value, to) catch |err| {
            rt.resolve(p.resolver, R.from(p.fail(err)));
            p.free();
            return pair.promise;
        };
        s.thing.ref();
        if (!tasks.serve(p, run)) {
            p.over(null);
            p.resolver.fail(.gone);
            p.finish();
        }
        return pair.promise;
    }

    /// Its search is busy from here.
    fn begin(p: *Pass, value: []const u8, to: []const u8) !void {
        if (!mem.values.known(p.compare)) return error.NoCompare;
        p.value = try p.arena.allocator().dupe(u8, value);
        p.to = try p.arena.allocator().dupe(u8, to);
        const s = p.search;
        s.lock.lock();
        defer s.lock.unlock();
        if (s.said.running) return error.Busy;
        s.said.running = true;
    }

    /// It isn't busy, having taken `took` if it got to its end.
    fn over(p: *Pass, took: ?u64) void {
        const s = p.search;
        s.lock.lock();
        defer s.lock.unlock();
        s.said.running = false;
        if (took) |ns| s.said.took = ns;
        s.say();
    }

    fn finish(p: *Pass) void {
        const s = p.search;
        p.free();
        s.thing.unref();
    }

    fn free(p: *Pass) void {
        p.arena.deinit();
        gpa.destroy(p);
    }

    fn run(p: *Pass) void {
        p.search.thing.things.tasks.fibers.runBlocking(p, onThread);
    }

    fn onThread(p: *Pass) void {
        defer Tasks.letGo();
        const started = os.time.nanos();
        const result = p.look();
        // First, so the callback can start another
        p.over(if (result) |_| os.time.nanos() - started else |_| null);
        if (result) |n| rt.resolve(p.resolver, R.from(n)) else |err| switch (err) {
            error.Cancelled => p.resolver.fail(.cancelled),
            else => rt.resolve(p.resolver, R.from(p.fail(err))),
        }
        p.finish();
    }

    fn cancelled(p: *const Pass) bool {
        const s = p.search;
        return s.over.load(.acquire) or s.thing.things.tasks.closing.load(.acquire) or p.resolver.cancelled();
    }

    fn look(p: *Pass) !u64 {
        const s = p.search;
        const e = &s.engine;
        const a = p.arena.allocator();
        if (!p.first) try e.next(p.compare, p.value, p.to);
        var looking: Looking = .{ .engine = e };
        const all = try looking.make(a, @max(e.size, mem.values.sizeBound(s.options.kind, p.value)));
        defer for (all) |*x| x.worker.deinit(gpa);
        if (p.first) {
            // After the search, which is Wraith's own too
            const images = try Game.images(a);
            const o = s.options;
            const spans = try mem.Search.spans(a, .{
                .writable = o.writable,
                .mapped = o.mapped,
                .from = o.from,
                .to = if (o.to == 0) std.math.maxInt(usize) else o.to,
            }, try ours(a, images));
            try e.first(spans, p.compare, p.value, p.to);
        }
        // From here to `end` nothing's allocated, as a stopped thread may hold a lock
        try looking.start(all);
        const pause = s.options.pause or p.compare == .unknown;
        var stopped: ?os.freeze.Frozen = if (pause) p.stop(a) else null;
        looking.go.store(true, .release);
        var read: usize = 0;
        var since = os.time.nanos();
        while (looking.left.load(.acquire) > 0) {
            if (p.cancelled()) e.cancel();
            const done = e.done.load(.monotonic);
            if (done != read) {
                read = done;
                since = os.time.nanos();
            } else if (stopped != null and os.time.nanos() - since > stuck_after) letGo(&stopped);
            os.thread.sleepMs(1);
        }
        letGo(&stopped);
        looking.join(all);
        s.lock.lock();
        defer s.lock.unlock();
        try e.end();
        return e.count();
    }

    /// Stops the game's threads. Null if they can't be.
    fn stop(p: *Pass, a: std.mem.Allocator) ?os.freeze.Frozen {
        const images = Game.images(a) catch return null;
        return os.freeze.threads(std.heap.page_allocator, .{ .loader_lock = true, .except = .{ .ctx = @ptrCast(@constCast(&images)), .func = isOurs } }) catch |err| {
            p.search.thing.things.settings.store.log.print(.warn, p.search.thing.things.id, "can't pause the game to search: {t}", .{err});
            return null;
        };
    }

    fn letGo(stopped: *?os.freeze.Frozen) void {
        if (stopped.*) |*x| x.deinit();
        stopped.* = null;
    }

    fn isOurs(ctx: ?*anyopaque, thread: os.freeze.Info) bool {
        const images: *const []Span = @ptrCast(@alignCast(ctx.?));
        return for (images.*) |i| {
            if (i.has(thread.start)) break true;
        } else false;
    }

    fn fail(p: *Pass, err: anyerror) Error {
        const r = p.search.thing.things.tasks.runtime;
        const kind = @tagName(p.search.options.kind);
        return switch (err) {
            error.Busy => rt.explain(r, error.Busy, "still searching", .{}),
            error.Empty => rt.explain(r, error.InvalidValue, "it needs a value", .{}),
            error.InvalidValue => rt.explain(r, error.InvalidValue, "not {s} {s}", .{ if (kind[0] == 'i') "an" else "a", kind }),
            error.Overflow => rt.explain(r, error.InvalidValue, "too big for {s} {s}", .{ if (kind[0] == 'i') "an" else "a", kind }),
            error.TooLong => rt.explain(r, error.InvalidValue, "it's too long", .{}),
            error.OtherLength => rt.explain(r, error.InvalidValue, "it has to be {d} bytes, like the first", .{p.search.said.size}),
            error.NoCompare => rt.explain(r, error.Unsuited, "unknown comparison", .{}),
            error.Unsuited => rt.explain(r, error.Unsuited, "{s} can't be compared like that{s}", .{ kind, if (p.first) " in a first search" else "" }),
            error.NoFirst => rt.explain(r, error.Unsuited, "start with a first search", .{}),
            error.DiskFull => rt.explain(r, error.Failed, "not enough disk space for the results", .{}),
            error.OpenFailed, error.TooBig => rt.explain(r, error.Failed, "can't create its file", .{}),
            error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
            else => rt.explain(r, error.Failed, "{t}", .{err}),
        };
    }
};

/// The threads of one pass. Made before the game is paused, as starting threads takes locks.
const Looking = struct {
    engine: *mem.Search,
    ready: atomic.Value(u32) = .init(0),
    go: atomic.Value(bool) = .init(false),
    left: atomic.Value(u32) = .init(0),

    const One = struct {
        of: *Looking,
        worker: mem.Search.Worker,
        thread: ?os.thread.Thread = null,

        fn run(x: *One) void {
            const l = x.of;
            _ = l.ready.fetchAdd(1, .release);
            while (!l.go.load(.acquire)) os.thread.sleepMs(1);
            l.engine.work(&x.worker);
            _ = l.left.fetchSub(1, .release);
        }
    };

    /// For values up to `room` bytes. At least one, and one fewer than the cores, so the game has one.
    fn make(l: *Looking, a: std.mem.Allocator, room: usize) ![]One {
        const cores = std.Thread.getCpuCount() catch 2;
        const all = try a.alloc(One, std.math.clamp(cores -| 1, 1, most));
        for (all, 0..) |*x, i| x.* = .{ .of = l, .worker = mem.Search.Worker.init(gpa, room) catch |err| {
            if (i == 0) return err;
            return all[0..i];
        } };
        return all;
    }

    fn start(l: *Looking, all: []One) !void {
        for (all, 0..) |*x, i| {
            l.left.store(@intCast(i + 1), .release);
            x.thread = os.thread.spawn("Wraith search", x, One.run) catch |err| {
                l.left.store(@intCast(i), .release);
                if (i == 0) return err;
                break;
            };
        }
        const n = l.left.load(.monotonic);
        while (l.ready.load(.acquire) < n) os.thread.sleepMs(1);
    }

    fn join(_: *Looking, all: []One) void {
        for (all) |x| if (x.thread) |t| t.join();
    }
};

/// Wraith's own memory, which searches skip: heaps, code and thread stacks.
fn ours(a: std.mem.Allocator, images: []const Span) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    try out.appendSlice(a, images);
    var each: os.thread.Each = .{};
    defer each.deinit();
    while (each.next()) |t| for (images) |i| if (i.has(t.start)) {
        try out.append(a, .{ .start = t.stack.start, .len = t.stack.len });
        break;
    };
    // Last, with the timings of the others
    const pages = try usage.pages.copy(a);
    try out.ensureUnusedCapacity(a, pages.len);
    for (pages) |x| out.appendAssumeCapacity(.{ .start = x.start, .len = x.len });
    return out.items;
}

const tests = struct {
    const testing = std.testing;
    const test_io = std.Io.Threaded.global_single_threaded.io();

    /// A plugin that searches, and a value of the game's.
    const Trial = struct {
        h: @import("../Harness.zig"),
        tmp: testing.TmpDir,
        path: [:0]const u8,
        values: []u32,

        fn init(t: *Trial) !void {
            t.tmp = testing.tmpDir(.{});
            t.path = try t.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            try t.h.init(true);
            t.h.chosen.roots = .in(t.path);
            try mem.probe.init();
            t.values = try testing.allocator.alloc(u32, 1 << 16);
            @memset(t.values, 0);
        }

        fn deinit(t: *Trial) void {
            testing.allocator.free(t.values);
            t.h.deinit();
            mem.probe.deinit();
            testing.allocator.free(t.path);
            t.tmp.cleanup();
        }

        fn open(t: *Trial, options: W.SearchOptions) !W.Search {
            return t.h.plugins[0].searches().open(options);
        }

        fn got(t: *Trial, p: anytype) !u64 {
            return rt.await(test_io, p) catch |err| {
                std.debug.print("{t}: {s}\n", .{ err, rt.explanation(t.h.runtime, err) });
                return err;
            };
        }

        /// What `s` read at `value`, if it found it.
        fn find(_: *Trial, s: W.Search, value: *const u32) ?u64 {
            var from: u64 = 0;
            while (true) {
                const some = s.hits(from, 10_000);
                if (some.len == 0) return null;
                for (some) |x| if (x.address == @intFromPtr(value)) return x.value;
                from += some.len;
            }
        }
    };

    test "a value is searched for as it changes, with the game stopped or not, and undone" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const value = &t.values[40_000];
        for ([_]bool{ false, true }) |pause| {
            value.* = 0x5EA2C411;
            const s = try t.open(.{ .kind = .u32, .pause = pause });
            defer s.drop();
            try testing.expectEqual(0, s.state().passes);
            const found = try t.got(s.first(.equal, "0x5EA2C411", ""));
            try testing.expectEqual(0x5EA2C411, t.find(s, value));
            // Straight after, as it isn't busy once it's told
            value.* += 1;
            try testing.expect(try t.got(s.next(.increasedBy, "1", "")) >= 1);
            try testing.expectEqual(0x5EA2C412, t.find(s, value));
            const now = s.state();
            try testing.expect(!now.running and now.passes == 2 and now.size == 4 and now.undoes and now.took > 0);
            try testing.expect(s.undo());
            try testing.expectEqual(found, s.state().count);
            try testing.expectEqual(0x5EA2C411, t.find(s, value));
        }
        try testing.expectEqualStrings("1.5", t.h.plugins[0].searches().show(.f32, std.mem.asBytes(&@as(f32, 1.5)), false));
    }

    test "a big endian value is searched for as it changes, and shown" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const value = &t.values[40_000];
        value.* = @byteSwap(@as(u32, 0x5EA2C4FF));
        const s = try t.open(.{ .kind = .u32, .bigEndian = true });
        defer s.drop();
        _ = try t.got(s.first(.equal, "0x5EA2C4FF", ""));
        try testing.expectEqual(value.*, t.find(s, value));
        // It carries into the next byte
        value.* = @byteSwap(@as(u32, 0x5EA2C500));
        _ = try t.got(s.next(.increasedBy, "1", ""));
        try testing.expectEqual(value.*, t.find(s, value));
        try testing.expectEqualStrings("258", t.h.plugins[0].searches().show(.u16, &.{ 1, 2 }, true));
    }

    test "only the memory asked for is searched" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const start = @intFromPtr(t.values.ptr);
        const s = try t.open(.{ .kind = .u32, .from = start + 4 * 100, .to = start + 4 * 200 });
        defer s.drop();
        @memset(t.values, 0x5EA2C413);
        try testing.expectEqual(100, try t.got(s.first(.equal, "0x5EA2C413", "")));
        try testing.expectEqual(start + 4 * 100, s.hits(0, 1)[0].address);
    }

    test "an unknown value is found by how it changes" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const s = try t.open(.{ .kind = .i32 });
        defer s.drop();
        const value = &t.values[123];
        value.* = 100;
        try testing.expect(try t.got(s.first(.unknown, "", "")) >= t.values.len);
        value.* = 93;
        _ = try t.got(s.next(.decreasedBy, "7", ""));
        try testing.expectEqual(93, t.find(s, value));
        _ = try t.got(s.next(.unchanged, "", ""));
        value.* = 94;
        _ = try t.got(s.next(.between, "90", "95"));
        try testing.expectEqual(94, t.find(s, value));
    }

    test "what it can't do is said, and one under way stops as it's cancelled, dropped or its plugin unloads" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const r = t.h.runtime;
        const s = try t.open(.{ .kind = .i8 });
        const expect = struct {
            fn expect(runtime: rt.Runtime, err: anyerror, why: []const u8, p: Pass.Promise) !void {
                try testing.expectError(err, rt.await(test_io, p));
                try testing.expectEqualStrings(why, rt.explanation(runtime, err));
            }
        }.expect;
        try expect(r, error.Unsuited, "start with a first search", s.next(.equal, "1", ""));
        try expect(r, error.Unsuited, "start with a first search", s.first(.changed, "", ""));
        try expect(r, error.InvalidValue, "not an i8", s.first(.equal, "one", ""));
        try expect(r, error.InvalidValue, "too big for an i8", s.first(.equal, "256", ""));
        try expect(r, error.InvalidValue, "it needs a value", s.first(.between, "1", ""));
        try testing.expectError(error.Unsuited, t.h.plugins[0].searches().open(.{ .kind = @fromBackingInt(99) }));

        const first = s.first(.unknown, "", "");
        try expect(r, error.Busy, "still searching", s.first(.unknown, "", ""));
        try testing.expectEqual(0, s.hits(0, 10).len);
        _ = first.cancel();
        while (s.state().running) os.thread.sleepMs(1);
        const was = s.state();
        try testing.expect(was.passes == 0 and was.count == 0);
        s.first(.unknown, "", "").drop();
        s.drop();

        // Left running, and open
        const left = try t.open(.{ .kind = .u8 });
        left.first(.unknown, "", "").drop();
    }
};

test {
    _ = tests;
}
