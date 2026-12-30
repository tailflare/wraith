//! A value search, narrowed down by each pass, which can be undone. Results go in a temporary file until there are few.
//!
//! Call `first` or `next`, then `work` on each thread with its own `Worker`, then `end`. Don't move the search once started.

const Search = @This();

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const values = @import("values.zig");
const probe = @import("probe.zig");

const Allocator = std.mem.Allocator;
const Mapped = os.Mapped;
const atomic = os.atomic;

pub const Kind = values.Kind;
pub const Compare = values.Compare;

/// Memory to search, or not to.
pub const Span = struct {
    start: usize,
    len: usize,

    pub fn has(s: Span, address: usize) bool {
        return address -% s.start < s.len;
    }
};

pub const Options = struct {
    kind: Kind,

    /// Only values at addresses a multiple of their size.
    aligned: bool = true,

    /// For text.
    ignore_case: bool = false,

    /// Numbers are stored big endian.
    big: bool = false,

    /// Results are listed in memory once there are this few.
    list_below: usize = 1 << 18,
};

pub const Error = error{ OutOfMemory, OpenFailed, TooBig, InvalidValue, Overflow, TooLong, Empty, Unsuited, OtherLength, NoFirst };

const Chunk = struct {
    at: usize,

    /// With the ends of values that start near its end.
    stored: u32,

    /// Where its two slots are in the file, one for each side.
    offset: u64,

    found: [2]u32 = .{ 0, 0 },

    fn slot(c: Chunk, all: []u8, side: u1) Slot {
        const len = slotLen(c.stored);
        const bytes = all[@as(usize, side) * len ..][0..len];
        return .{ .values = bytes[0..c.stored], .bits = @alignCast(std.mem.bytesAsSlice(u64, bytes[bitsAt(c.stored)..])) };
    }
};

const Slot = struct { values: []u8, bits: []u64 };

/// What a pass found.
const Side = struct {
    total: u64 = 0,

    /// Null while it's in the file.
    list: ?List = null,

    fn clear(s: *Side, gpa: Allocator) void {
        if (s.list) |*l| l.deinit(gpa);
        s.* = .{};
    }
};

const List = struct {
    at: []usize,
    values: []u8,

    /// Used while building it.
    bits: []u64,

    /// How many are used. The rest is spare.
    len: usize,

    fn init(gpa: Allocator, n: usize, size: usize) Allocator.Error!List {
        const at = try gpa.alloc(usize, n);
        errdefer gpa.free(at);
        const bytes = try gpa.alloc(u8, n * size);
        errdefer gpa.free(bytes);
        return .{ .at = at, .values = bytes, .bits = try gpa.alloc(u64, values.words(n)), .len = n };
    }

    fn deinit(l: *List, gpa: Allocator) void {
        gpa.free(l.at);
        gpa.free(l.values);
        gpa.free(l.bits);
    }

    /// Removes the ones whose bit isn't set.
    fn compact(l: *List, size: usize) void {
        var n: usize = 0;
        for (l.at[0..l.len], 0..) |at, i| {
            if (l.bits[i / 64] & (@as(u64, 1) << @intCast(i % 64)) == 0) continue;
            l.at[n] = at;
            @memmove(l.values[n * size ..][0..size], l.values[i * size ..][0..size]);
            n += 1;
        }
        l.len = n;
    }
};

/// Chunks a worker takes at once, so its window moves forward.
const chunks_per_job = 16;

/// Of a list, whole words of bits.
const list_per_job = 4096;

gpa: Allocator,
path: []const u8,
options: Options,

/// How many bytes each value has, and between where they can start.
size: usize = 0,

stride: usize = 1,
chunks: []Chunk = &.{},
file: ?Mapped = null,

/// The last pass's results are in `sides[turn]`. The other side has the ones before, and is overwritten next.
sides: [2]Side = .{ .{}, .{} },

turn: u1 = 0,

/// The other side has the results from before the last pass.
undoes: bool = false,

/// What `current` looks for, if it's text or bytes.
pattern: []?u8 = &.{},

current: values.Test,

/// Passes done.
passes: u32 = 0,

jobs: usize = 0,
next_job: atomic.Value(usize) = .init(0),
done: atomic.Value(usize) = .init(0),
cancelled: atomic.Value(bool) = .init(false),

/// The file couldn't be written.
full: atomic.Value(bool) = .init(false),

/// Results too big for memory go in a file at `path`, which is deleted when closed.
pub fn init(gpa: Allocator, path: []const u8, options: Options) Allocator.Error!Search {
    return .{ .gpa = gpa, .path = try gpa.dupe(u8, path), .options = options, .current = .{ .kind = options.kind, .compare = .unknown } };
}

pub fn deinit(s: *Search) void {
    s.restart();
    s.gpa.free(s.pattern);
    s.gpa.free(s.path);
}

/// With nothing found.
fn restart(s: *Search) void {
    for (&s.sides) |*side| side.clear(s.gpa);
    s.closeFile();
    s.passes = 0;
    s.undoes = false;
}

fn closeFile(s: *Search) void {
    if (s.file) |*f| f.close();
    s.file = null;
    s.gpa.free(s.chunks);
    s.chunks = &.{};
}

/// Bytes of memory a chunk covers, whole pages.
fn chunkLen() usize {
    return std.mem.alignForward(usize, 64 * 1024, std.heap.pageSize());
}

/// Begins the first pass over `spans`, starting over.
pub fn first(s: *Search, over: []const Span, compare: Compare, a: []const u8, b: []const u8) Error!void {
    if (values.needsBefore(compare)) return error.NoFirst;
    if (!values.suits(compare, s.options.kind)) return error.Unsuited;

    // All of memory is almost never any one text
    if (compare == .notEqual and values.sizeOf(s.options.kind) == null) return error.Unsuited;
    try s.parse(compare, a, b);
    s.restart();
    s.size = s.current.size();
    s.stride = if (s.options.aligned) values.alignmentOf(s.options.kind) else 1;
    try s.plan(over);
    s.begin(s.chunks.len, chunks_per_job);
}

/// Starts a pass over the results.
pub fn next(s: *Search, compare: Compare, a: []const u8, b: []const u8) Error!void {
    if (s.passes == 0) return error.NoFirst;
    if (compare == .unknown or !values.suits(compare, s.options.kind)) return error.Unsuited;
    try s.parse(compare, a, b);
    const other = &s.sides[1 - s.turn];
    s.undoes = false;
    other.clear(s.gpa);
    const list = s.sides[s.turn].list orelse return s.begin(s.chunks.len, chunks_per_job);
    // It's empty now
    s.closeFile();
    other.list = try .init(s.gpa, list.len, s.size);
    @memcpy(other.list.?.at, list.at[0..list.len]);
    @memset(other.list.?.bits, ~@as(u64, 0));
    s.begin(list.len, list_per_job);
}

fn parse(s: *Search, compare: Compare, a: []const u8, b: []const u8) Error!void {
    const kind = s.options.kind;
    var t: values.Test = .{ .kind = kind, .compare = compare, .ignore_case = s.options.ignore_case, .big = s.options.big, .pattern = s.current.pattern };
    const n = values.given(compare);
    if (values.sizeOf(kind) != null) {
        if (n >= 1) t.a = try values.parseOperand(kind, a);
        if (n >= 2) t.b = try values.parseOperand(kind, b);
    } else if (n >= 1) {
        const p = try values.parsePattern(s.gpa, kind, a);
        if (s.passes > 0 and p.len != s.size and compare != .unknown) {
            s.gpa.free(p);
            return error.OtherLength;
        }
        s.gpa.free(s.pattern);
        s.pattern = p;
        t.pattern = p;
    }
    s.current = t;
}

fn begin(s: *Search, n: usize, each: usize) void {
    s.jobs = std.math.divCeil(usize, n, each) catch unreachable;
    s.next_job.store(0, .monotonic);
    s.done.store(0, .monotonic);
    s.cancelled.store(false, .monotonic);
    s.full.store(false, .monotonic);
}

/// Splits `over` into chunks, each with its room in the file.
fn plan(s: *Search, over: []const Span) Error!void {
    const len = chunkLen();
    var chunks: std.ArrayList(Chunk) = .empty;
    errdefer chunks.deinit(s.gpa);
    var offset: u64 = 0;
    for (over) |span| {
        const stop = span.start + span.len;
        var at = std.mem.alignForward(usize, span.start, s.stride);
        while (at + s.size <= stop) {
            const n = @min(len, stop - at);
            // A value starting near the end runs into the next
            const stored = n + if (s.stride < s.size) @min(s.size - 1, stop - at - n) else 0;
            try chunks.append(s.gpa, .{ .at = at, .stored = @intCast(stored), .offset = offset });
            offset += 2 * slotLen(stored);
            at += n;
        }
    }
    const file: Mapped = try .create(s.gpa, s.path, @max(offset, 1));
    errdefer {
        var f = file;
        f.close();
    }
    s.chunks = try chunks.toOwnedSlice(s.gpa);
    s.file = file;
}

/// A chunk's values, then its bits, to whole pages.
fn slotLen(stored: usize) usize {
    return std.mem.alignForward(usize, bitsAt(stored) + values.words(stored) * 8, std.heap.pageSize());
}

fn bitsAt(stored: usize) usize {
    return std.mem.alignForward(usize, stored, 8);
}

/// One thread's buffers and view of the file, for a pass.
pub const Worker = struct {
    window: ?Mapped.Window = null,
    now: []u8,
    bits: []u64,

    /// The longest value it has room for.
    room: usize,

    /// Space for values up to `room` bytes. See `values.sizeBound`.
    pub fn init(gpa: Allocator, room: usize) Allocator.Error!Worker {
        const now = try gpa.alloc(u8, chunkLen() + room);
        errdefer gpa.free(now);
        return .{ .now = now, .bits = try gpa.alloc(u64, values.words(chunkLen() + room)), .room = room };
    }

    pub fn deinit(w: *Worker, gpa: Allocator) void {
        if (w.window) |*x| x.close();
        gpa.free(w.now);
        gpa.free(w.bits);
    }
};

/// Processes chunks until there are none left or it's cancelled. Doesn't allocate.
pub fn work(s: *Search, w: *Worker) void {
    std.debug.assert(s.size <= w.room);
    if (s.file) |*f| if (w.window == null) {
        w.window = .{ .of = f };
    };
    while (!s.cancelled.load(.monotonic)) {
        const job = s.next_job.fetchAdd(1, .monotonic);
        if (job >= s.jobs) break;
        if (s.sides[1 - s.turn].list) |*to| s.listJob(to, job) else {
            const from = job * chunks_per_job;
            for (s.chunks[from..@min(from + chunks_per_job, s.chunks.len)]) |*c| {
                c.found[1 - s.turn] = s.chunkJob(&w.window.?, w, c) catch return s.giveUp();
            }
        }
        _ = s.done.fetchAdd(1, .monotonic);
    }
}

fn giveUp(s: *Search) void {
    s.full.store(true, .monotonic);
    s.cancel();
}

/// Returns how many it found. Results go on the side the last pass isn't using.
fn chunkJob(s: *Search, window: *Mapped.Window, w: *Worker, c: *const Chunk) error{Full}!u32 {
    const n = values.slots(c.stored, s.size, s.stride);
    if (n == 0 or (s.passes > 0 and c.found[s.turn] == 0)) return 0;
    const now = w.now[0..c.stored];
    // Gone since
    if (!probe.read(c.at, now)) return 0;
    const bits = w.bits[0..values.words(n)];
    var before: []const u8 = &.{};
    if (s.passes > 0) {
        const last = c.slot(try slotsOf(window, c), s.turn);
        @memcpy(bits, last.bits[0..bits.len]);
        before = last.values;
    } else {
        @memset(bits, ~@as(u64, 0));
        // Past the last value
        if (n % 64 != 0) bits[bits.len - 1] = (@as(u64, 1) << @intCast(n % 64)) - 1;
    }
    const found = if (s.current.compare == .unknown) n else values.narrow(s.current, now, before, s.stride, bits);
    if (found == 0) return 0;
    const to = c.slot(try slotsOf(window, c), 1 - s.turn);
    // Faults if the disk's full
    if (!probe.write(@intFromPtr(to.values.ptr), now) or !probe.write(@intFromPtr(to.bits.ptr), std.mem.sliceAsBytes(bits))) return error.Full;
    return @intCast(found);
}

fn slotsOf(window: *Mapped.Window, c: *const Chunk) error{Full}![]u8 {
    return window.at(c.offset, 2 * slotLen(c.stored)) catch error.Full;
}

fn listJob(s: *Search, to: *List, job: usize) void {
    const from = job * list_per_job;
    const end_ = @min(from + list_per_job, to.len);
    const now = to.values[from * s.size .. end_ * s.size];
    const bits = to.bits[from / 64 ..][0..values.words(end_ - from)];
    for (to.at[from..end_], 0..) |at, i| {
        const value = now[i * s.size ..][0..s.size];
        if (probe.read(at, value)) continue;
        @memset(value, 0);
        bits[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
    }
    _ = values.narrow(s.current, now, s.sides[s.turn].list.?.values[from * s.size .. end_ * s.size], s.size, bits);
}

/// Stops the pass soon. `end` still follows.
pub fn cancel(s: *Search) void {
    s.cancelled.store(true, .monotonic);
}

/// From 0 to 1.
pub fn progress(s: *const Search) f32 {
    if (s.jobs == 0) return 1;
    const done: f32 = @floatFromInt(@min(s.done.load(.monotonic), s.jobs));
    return done / @as(f32, @floatFromInt(s.jobs));
}

/// Call once every `work` has returned. On error, the results are those before the pass.
pub fn end(s: *Search) (Allocator.Error || error{ Cancelled, DiskFull })!void {
    const to = 1 - s.turn;
    const side = &s.sides[to];
    errdefer if (s.passes == 0) s.restart() else side.clear(s.gpa);
    if (s.full.load(.monotonic)) return error.DiskFull;
    if (s.cancelled.load(.monotonic)) return error.Cancelled;
    if (side.list) |*l| {
        l.compact(s.size);
        side.total = l.len;
    } else {
        side.total = 0;
        for (s.chunks) |c| side.total += c.found[to];
        if (side.total <= s.options.list_below) try s.listSide(to);
    }
    s.undoes = s.passes > 0;
    s.turn = to;
    s.passes += 1;
    if (s.passes == 1 and side.list != null) s.closeFile();
}

/// Moves the results on `to` from the file to memory.
fn listSide(s: *Search, to: u1) Allocator.Error!void {
    const side = &s.sides[to];
    var l: List = try .init(s.gpa, @intCast(side.total), s.size);
    l.len = 0;
    var it = s.hitsFrom(to, 0);
    defer it.window.close();
    while (it.next()) |hit| {
        l.at[l.len] = hit.at;
        @memcpy(l.values[l.len * s.size ..][0..s.size], hit.value);
        l.len += 1;
    }
    side.total = l.len;
    side.list = l;
}

/// Goes back to the results before the last pass, once. Not during a pass.
pub fn undo(s: *Search) bool {
    if (!s.undoes) return false;
    s.sides[s.turn].clear(s.gpa);
    s.turn = 1 - s.turn;
    s.passes -= 1;
    s.undoes = false;
    return true;
}

/// How many were found.
pub fn count(s: *const Search) u64 {
    return s.sides[s.turn].total;
}

/// Fills `out` with results, starting at `from`. Not during a pass.
pub fn page(s: *Search, from: u64, out: []W.SearchHit) usize {
    if (s.sides[s.turn].list) |l| {
        if (from >= l.len) return 0;
        const start: usize = @intCast(from);
        const n = @min(out.len, l.len - start);
        for (out[0..n], start..) |*h, i| h.* = hitOf(l.at[i], l.values[i * s.size ..][0..s.size]);
        return n;
    }
    var it = s.hitsFrom(s.turn, from);
    defer it.window.close();
    var n: usize = 0;
    while (n < out.len) : (n += 1) {
        const hit = it.next() orelse break;
        out[n] = hitOf(hit.at, hit.value);
    }
    return n;
}

fn hitOf(at: usize, value: []const u8) W.SearchHit {
    var bytes: [8]u8 = @splat(0);
    const n = @min(value.len, bytes.len);
    @memcpy(bytes[0..n], value[0..n]);
    return .{ .address = at, .value = std.mem.readInt(u64, &bytes, .little) };
}

/// Reads results from the file, starting at `from`, skipping whole chunks before it.
fn hitsFrom(s: *Search, side: u1, from: u64) Hits {
    var it: Hits = .{ .s = s, .side = side, .window = .{ .of = if (s.file) |*f| f else undefined } };
    var skip = from;
    while (it.chunk < s.chunks.len and skip >= s.chunks[it.chunk].found[side]) : (it.chunk += 1) skip -= s.chunks[it.chunk].found[side];
    it.skip = @intCast(skip);
    return it;
}

const Hits = struct {
    s: *Search,
    side: u1,
    window: Mapped.Window,
    chunk: usize = 0,
    skip: usize = 0,
    word: usize = 0,
    left: u64 = 0,

    /// The chunk's, once it's got to.
    slot: ?Slot = null,

    const Got = struct { at: usize, value: []const u8 };

    fn next(it: *Hits) ?Got {
        const s = it.s;
        while (it.chunk < s.chunks.len) {
            const c = s.chunks[it.chunk];
            const slot = it.slot orelse {
                if (c.found[it.side] == 0) {
                    it.chunk += 1;
                    continue;
                }
                it.slot = c.slot(slotsOf(&it.window, &c) catch {
                    it.chunk += 1;
                    continue;
                }, it.side);
                it.word = 0;
                it.left = it.slot.?.bits[0];
                continue;
            };
            const words = values.words(values.slots(c.stored, s.size, s.stride));
            while (it.left == 0 and it.word + 1 < words) {
                it.word += 1;
                it.left = slot.bits[it.word];
            }
            if (it.left == 0) {
                it.chunk += 1;
                it.slot = null;
                continue;
            }
            const at = (it.word * 64 + @ctz(it.left)) * s.stride;
            it.left &= it.left - 1;
            if (it.skip > 0) {
                it.skip -= 1;
                continue;
            }
            return .{ .at = c.at + at, .value = slot.values[at..][0..s.size] };
        }
        return null;
    }
};

pub const Include = struct {
    /// Only memory that can be written, which is where a game's values are.
    writable: bool = true,

    /// Files and memory shared with other programs, which can be huge.
    mapped: bool = false,

    /// Only memory from here, up to `to`.
    from: usize = 0,

    to: usize = std.math.maxInt(usize),
};

/// Readable memory matching `include`, without `skip`. Leaves out guard pages and uncached memory.
pub fn spans(gpa: Allocator, include: Include, skip: []const Span) Allocator.Error![]Span {
    const sorted = try gpa.dupe(Span, skip);
    defer gpa.free(sorted);
    std.mem.sort(Span, sorted, {}, startsFirst);
    var at: usize = 0;
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);
    var cur = include.from;
    while (os.memory.regionFrom(cur)) |r| {
        const stop = r.start + r.len;
        if (stop <= r.start or r.start >= include.to or include.to <= include.from) break;
        cur = stop;
        if (r.uncached or (include.writable and !r.writable) or (!include.mapped and r.kind == .mapped)) continue;
        const start = @max(r.start, include.from);
        try cutOut(gpa, &out, .{ .start = start, .len = @min(stop, include.to) - start }, sorted, &at);
    }
    return out.toOwnedSlice(gpa);
}

fn startsFirst(_: void, x: Span, y: Span) bool {
    return x.start < y.start;
}

/// `span` less each of `skip`, sorted by start. Spans come in order, so `at` only moves on.
fn cutOut(gpa: Allocator, out: *std.ArrayList(Span), span: Span, skip: []const Span, at: *usize) Allocator.Error!void {
    var start = span.start;
    const stop = span.start + span.len;
    while (at.* < skip.len and skip[at.*].start + skip[at.*].len <= start) at.* += 1;
    var i = at.*;
    while (start < stop) {
        while (i < skip.len and skip[i].start + skip[i].len <= start) i += 1;
        if (i == skip.len or skip[i].start >= stop) {
            try out.append(gpa, .{ .start = start, .len = stop - start });
            return;
        }
        const k = skip[i];
        if (k.start > start) try out.append(gpa, .{ .start = start, .len = k.start - start });
        start = @max(start, k.start + k.len);
        i += 1;
    }
}

const tests = struct {
    const testing = std.testing;

    test "skips cut spans, overlapping, nested and past the end" {
        var out: std.ArrayList(Span) = .empty;
        defer out.deinit(testing.allocator);
        const skip = [_]Span{
            .{ .start = 0, .len = 105 },
            .{ .start = 110, .len = 20 },
            .{ .start = 112, .len = 3 },
            .{ .start = 125, .len = 10 },
            .{ .start = 190, .len = 50 },
        };
        var at: usize = 0;
        try cutOut(testing.allocator, &out, .{ .start = 100, .len = 100 }, &skip, &at);
        try cutOut(testing.allocator, &out, .{ .start = 300, .len = 10 }, &skip, &at);
        try testing.expectEqualSlices(Span, &.{
            .{ .start = 105, .len = 5 },
            .{ .start = 135, .len = 55 },
            .{ .start = 300, .len = 10 },
        }, out.items);
    }

    test "only the memory asked for is searched" {
        const all = try testing.allocator.alloc(u8, 3 << 16);
        defer testing.allocator.free(all);
        const from = @intFromPtr(all.ptr) + 100;
        const got = try spans(testing.allocator, .{ .from = from, .to = from + (1 << 16) }, &.{});
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(Span, &.{.{ .start = from, .len = 1 << 16 }}, got);
        const none = try spans(testing.allocator, .{ .from = from, .to = from }, &.{});
        defer testing.allocator.free(none);
        try testing.expectEqual(0, none.len);
    }

    /// A search on one thread, with its file in its own folder.
    const Trial = struct {
        tmp: testing.TmpDir,
        s: Search,

        fn init(options: Options) !Trial {
            var tmp = testing.tmpDir(.{});
            errdefer tmp.cleanup();
            const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(dir);
            const path = try std.fs.path.join(testing.allocator, &.{ dir, "search.bin" });
            defer testing.allocator.free(path);
            return .{ .tmp = tmp, .s = try .init(testing.allocator, path, options) };
        }

        fn deinit(t: *Trial) void {
            t.s.deinit();
            t.tmp.cleanup();
        }

        fn run(t: *Trial) !u64 {
            var w: Worker = try .init(testing.allocator, t.s.size);
            defer w.deinit(testing.allocator);
            t.s.work(&w);
            try t.s.end();
            return t.s.count();
        }

        fn next(t: *Trial, compare: Compare, value: []const u8) !u64 {
            try t.s.next(compare, value, "");
            return t.run();
        }

        fn hit(t: *Trial, i: u64) !W.SearchHit {
            var got: [1]W.SearchHit = undefined;
            try testing.expectEqual(1, t.s.page(i, &got));
            return got[0];
        }
    };

    fn spanOf(memory: anytype) Span {
        const bytes = std.mem.sliceAsBytes(memory);
        return .{ .start = @intFromPtr(bytes.ptr), .len = bytes.len };
    }

    test "values are found, then fewer of them, in the file and then in a list, and the last pass undone" {
        var t: Trial = try .init(.{ .kind = .u32, .list_below = 16 });
        defer t.deinit();
        // More than a chunk, every 7th a 5
        const memory = try testing.allocator.alloc(u32, chunkLen() / 4 * 3);
        defer testing.allocator.free(memory);
        for (memory, 0..) |*v, i| v.* = if (i % 7 == 0) 5 else @intCast(i + 100);
        try t.s.first(&.{spanOf(memory)}, .equal, "5", "");
        const fives = (memory.len + 6) / 7;
        try testing.expectEqual(fives, try t.run());
        try testing.expect(t.s.sides[t.s.turn].list == null);
        try testing.expect(!t.s.undo());

        // Half of them go up
        for (memory, 0..) |*v, i| if (i % 14 == 0) {
            v.* = 9;
        };
        const nines = (memory.len + 13) / 14;
        try testing.expectEqual(0, try t.next(.decreased, ""));
        // Undo, so it uses the values from before
        try testing.expect(t.s.undo());
        try testing.expectEqual(fives, t.s.count());
        try testing.expect(!t.s.undo());
        try testing.expectEqual(nines, try t.next(.increased, ""));
        try testing.expectEqual(W.SearchHit{ .address = @intFromPtr(&memory[14]), .value = 9 }, try t.hit(1));

        // Cancelling leaves it unchanged
        try t.s.next(.equal, "9", "");
        t.s.cancel();
        try testing.expectError(error.Cancelled, t.run());
        try testing.expectEqual(nines, t.s.count());

        // Few enough to list
        memory[14] = 8;
        try testing.expectEqual(1, try t.next(.decreasedBy, "1"));
        try testing.expect(t.s.sides[t.s.turn].list != null);
        try testing.expectEqual(W.SearchHit{ .address = @intFromPtr(&memory[14]), .value = 8 }, try t.hit(0));
        // Back in the file
        try testing.expect(t.s.undo());
        try testing.expectEqual(nines, t.s.count());
        try testing.expectEqual(W.SearchHit{ .address = @intFromPtr(&memory[14]), .value = 9 }, try t.hit(1));
        try testing.expectEqual(1, try t.next(.changed, ""));

        // And from a list to another
        memory[14] = 7;
        try testing.expectEqual(0, try t.next(.unchanged, ""));
        try testing.expect(t.s.file == null);
        try testing.expect(t.s.undo());
        try testing.expectEqual(1, try t.next(.decreased, ""));
        try testing.expectEqual(4, t.s.passes);
    }

    test "an unknown value finds everything, and values across chunks are found" {
        var t: Trial = try .init(.{ .kind = .u16, .aligned = false, .list_below = 0 });
        defer t.deinit();
        const memory = try testing.allocator.alloc(u8, chunkLen() * 2);
        defer testing.allocator.free(memory);
        @memset(memory, 0);
        try testing.expectError(error.NoFirst, t.s.first(&.{spanOf(memory)}, .changed, "", ""));
        try t.s.first(&.{spanOf(memory)}, .unknown, "", "");
        try testing.expectEqual(memory.len - 1, try t.run());

        // One across the chunks' edge
        const edge = chunkLen() - 1;
        std.mem.writeInt(u16, memory[edge..][0..2], 0x1234, .little);
        try testing.expectEqual(1, try t.next(.equal, "0x1234"));
        try testing.expectEqual(@intFromPtr(&memory[edge]), (try t.hit(0)).address);
    }

    test "text is found with case ignored, and memory that's skipped isn't searched" {
        var t: Trial = try .init(.{ .kind = .text, .ignore_case = true });
        defer t.deinit();
        var memory = "a Hello, then HELLO, then hello".*;
        const all = spanOf(&memory);
        var out: std.ArrayList(Span) = .empty;
        defer out.deinit(testing.allocator);
        // Not the second
        var at: usize = 0;
        try cutOut(testing.allocator, &out, all, &.{.{ .start = all.start + 14, .len = 5 }}, &at);
        try testing.expectEqual(2, out.items.len);

        try t.s.first(out.items, .equal, "hello", "");
        try testing.expectEqual(2, try t.run());
        memory[2] = 'J';
        try testing.expectError(error.OtherLength, t.s.next(.equal, "jell", ""));
        try testing.expectEqual(1, try t.next(.changed, ""));
    }
};

test {
    _ = tests;
}
