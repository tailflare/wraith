//! Counts time by who spends it and where. `find` gets an owner's record, and `begin` times a run. Runs nest on the same task, up to the frame they're in: the game's, a tool's, or none.
const atomic = @import("lib_atomic");
const os = @import("lib_os");
const heap = @import("heap.zig");
const Records = @import("records.zig").Records;

pub const Kind = enum {
    /// The game's frames or a tool's, from one to the next.
    frame,

    /// Showing one, waiting for the display included.
    show,

    /// One of a plugin's scopes, by name.
    scope,

    /// Runs of its tasks, each until it waits or ends.
    task,

    /// Its load, start, stop and unload.
    plugin,

    /// Its callbacks in one of a frame's phases.
    phase,

    /// Input handlers, each frame with input.
    input,

    /// Drawing its tools' frames.
    tool,

    /// Calls into a hook, by its address.
    hook,
};

/// In nanoseconds.
pub const Figures = struct {
    calls: u64 = 0,
    total: u64 = 0,
    longest: u64 = 0,
    last: u64 = 0,
};

/// Timings of one thing. Any thread.
pub const Tally = struct {
    /// Held for a few stores, so its figures agree.
    lock: atomic.SpinLock = .{},

    figures: Figures = .{},

    pub fn add(t: *Tally, ns: u64) void {
        t.lock.lock();
        defer t.lock.unlock();
        const f = &t.figures;
        f.calls += 1;
        f.total += ns;
        f.longest = @max(f.longest, ns);
        f.last = ns;
    }

    pub fn get(t: *Tally) Figures {
        t.lock.lock();
        defer t.lock.unlock();
        return t.figures;
    }

    pub fn reset(t: *Tally) void {
        t.lock.lock();
        defer t.lock.unlock();
        t.figures = .{};
    }

    /// For things only timed while `timeCalls` is on. Null when it's off.
    pub fn begin(_: *Tally) ?u64 {
        return if (calls_timed.load(.monotonic)) now() else null;
    }

    pub fn end(t: *Tally, started: ?u64) void {
        t.add(now() -| (started orelse return));
    }
};

var calls_timed: atomic.Value(bool) = .init(false);

/// Whether hooks' and heaps' calls are timed, which slows each a little.
pub fn timeCalls(on: bool) void {
    calls_timed.store(on, .monotonic);
}

/// A record in one place: what it took while running in `within`. Lives forever, like its record.
pub const Node = struct {
    record: *Record,
    within: ?*Node,

    /// Never 0.
    id: u32,

    /// Its record's next.
    next: ?*Node = null,

    tally: Tally = .{},
};

var last_id: atomic.Value(u32) = .init(1);

var game_record: Record = .{ .owner = "", .name = "", .kind = .frame };

/// The game's frames, which all its threads' work is in.
pub var game: Node = .{ .record = &game_record, .within = null, .id = 1 };

/// Work in it isn't part of a frame. Not counted itself.
pub var background: Node = .{ .record = &game_record, .within = null, .id = 0 };

/// What this thread or its task is inside of. `host/fibers` moves it with tasks. Null until first used.
threadlocal var within: ?*Node = null;

/// Whether this is one of our threads that `lib_os` doesn't know about. Set it before anything is timed.
pub var is_ours: ?*const fn () bool = null;

/// What this task's in. Never inlined, nor is `set`, as a task can change threads between two.
pub noinline fn here() *Node {
    if (within) |n| return n;
    const ours = os.thread.isOurs() or if (is_ours) |f| f() else false;
    const n = if (ours) &background else &game;
    within = n;
    return n;
}

/// Who the running code belongs to: a plugin's id, empty for Wraith, or null for the game. Inside a hook it's whoever called the hooked function, as the original runs there too.
pub fn whose() ?[]const u8 {
    var n = here();
    while (n.within) |up| : (n = up) switch (n.record.kind) {
        .hook => {},
        // Doesn't include hooks' calls while they aren't timed
        .task => if (up != &game and up.record.kind != .hook) break,
        else => break,
    };
    return if (n == &game) null else n.record.owner;
}

/// This task's in `n` from here on.
pub noinline fn set(n: *Node) void {
    within = n;
}

/// A run being timed. `end` it on the same task.
pub const Span = struct {
    node: ?*Node,
    outer: *Node,
    started: u64,

    /// Returns how long it took.
    pub fn end(s: Span) u64 {
        const ns = now() -| s.started;
        if (s.node) |n| n.tally.add(ns);
        set(s.outer);
        return ns;
    }
};

/// Ends runs of `r` that never got their `end`, like after an exception.
pub fn leave(r: *const Record) void {
    var at: ?*Node = here();
    while (at) |n| : (at = n.within) if (n.record == r) return set(n.within orelse return);
}

/// Times a run of `r` until its `end`, including anything run inside it. Null counts nothing.
pub fn begin(r: ?*Record) Span {
    const outer = here();
    const node = if (r) |x| x.in(outer) else null;
    if (node) |n| set(n);
    return .{ .node = node, .outer = outer, .started = now() };
}

pub fn callsTimed() bool {
    return calls_timed.load(.monotonic);
}

pub const Record = struct {
    owner: []const u8,
    name: []const u8,
    kind: Kind,

    /// A hook's.
    address: usize = 0,

    next: ?*Record = null,

    /// One for each place it's run in, newest first.
    nodes: atomic.Value(?*Node) = .init(null),

    /// Its node in `n`. Null if it's already inside itself, so nothing is counted twice, or if it can't be made.
    pub fn in(r: *Record, n: *Node) ?*Node {
        var up: ?*Node = n;
        while (up) |x| : (up = x.within) if (x.record == r and x != &background) return null;
        if (r.lookup(n)) |found| return found;
        // Making one can call something hooked, which ends up back here
        if (!records.lock.tryLock()) return null;
        defer records.lock.unlock();
        return r.make(n);
    }

    /// Its node without a parent.
    pub fn top(r: *Record) error{OutOfMemory}!*Node {
        records.lock.lock();
        defer records.lock.unlock();
        return r.make(null) orelse error.OutOfMemory;
    }

    /// Under the lock.
    fn make(r: *Record, n: ?*Node) ?*Node {
        if (r.lookup(n)) |found| return found;
        const new = records.arena.allocator().create(Node) catch return null;
        new.* = .{ .record = r, .within = n, .id = last_id.fetchAdd(1, .monotonic) + 1, .next = r.nodes.load(.monotonic) };
        r.nodes.store(new, .release);
        return new;
    }

    fn lookup(r: *Record, n: ?*Node) ?*Node {
        var at = r.nodes.load(.acquire);
        while (at) |x| : (at = x.next) if (x.within == n) return x;
        return null;
    }

    /// Counts a run here that took `ns`.
    pub fn add(r: *Record, ns: u64) void {
        if (r.in(here())) |n| n.tally.add(ns);
    }

    /// Counts from `started`, a `now`, until now.
    pub fn end(r: *Record, started: u64) void {
        r.add(now() -| started);
    }

    /// The totals from everywhere it runs, with `last` from the newest.
    pub fn get(r: *Record) Figures {
        var all: Figures = .{};
        var at = r.nodes.load(.acquire);
        while (at) |n| : (at = n.next) {
            const f = n.tally.get();
            all.calls += f.calls;
            all.total += f.total;
            all.longest = @max(all.longest, f.longest);
            if (all.last == 0) all.last = f.last;
        }
        return all;
    }

    pub fn reset(r: *Record) void {
        var at = r.nodes.load(.acquire);
        while (at) |n| : (at = n.next) n.tally.reset();
    }

    pub fn same(r: *const Record, other: *const Record) bool {
        return r.kind == other.kind and r.address == other.address;
    }
};

pub var records: Records(Record) = .{};

pub fn find(owner: []const u8, kind: Kind, name: []const u8) error{OutOfMemory}!*Record {
    return records.find(.{ .owner = owner, .name = name, .kind = kind });
}

/// A hook's at `address`.
pub fn findHook(owner: []const u8, address: usize) error{OutOfMemory}!*Record {
    return records.find(.{ .owner = owner, .name = "", .kind = .hook, .address = address });
}

/// Every one but the game's frames, newest first.
pub fn first() ?*Record {
    return records.first();
}

/// Resets everyone's timings, including heap calls.
pub fn resetAll() void {
    game.tally.reset();
    var at = first();
    while (at) |r| : (at = r.next) r.reset();
    var h = heap.first();
    while (h) |r| : (h = r.next) for (&r.calls.values) |*t| t.reset();
}

pub fn now() u64 {
    return os.time.nanos();
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    test "runs add up, found again by owner, kind and name" {
        const r = try find("example.timed", .scope, "drawing");
        try testing.expectEqual(r, try find("example.timed", .scope, "drawing"));
        try testing.expect(r != try find("example.timed", .plugin, "drawing"));
        for ([_]u64{ 5, 20, 10 }) |ns| r.add(ns);
        try testing.expectEqual(Figures{ .calls = 3, .total = 35, .longest = 20, .last = 10 }, r.get());
        resetAll();
        try testing.expectEqual(Figures{}, r.get());
    }

    test "what runs in something is in its time, each place apart" {
        const outer = try find("example.nested", .scope, "outer");
        const inner = try find("example.nested", .scope, "inner");
        const was = here();
        inner.add(5);
        const a = begin(outer);
        const b = begin(inner);
        // In itself it isn't counted again
        const c = begin(outer);
        try testing.expectEqual(null, c.node);
        _ = c.end();
        try testing.expectEqual(b.node.?, here());
        _ = b.end();
        _ = a.end();
        try testing.expectEqual(was, here());
        try testing.expectEqual(a.node.?, b.node.?.within.?);
        try testing.expectEqual(1, b.node.?.tally.get().calls);
        try testing.expectEqual(1, outer.get().calls);
        try testing.expectEqual(2, inner.get().calls);
        try testing.expect(outer.get().total >= b.node.?.tally.get().total);
    }

    test "in a hook's detour it's whoever's called it, and in what's timed in that it's the plugin's" {
        const was = here();
        defer set(was);
        set(&game);
        try testing.expectEqual(null, whose());
        const called = begin(try findHook("example.hooks", 0x1000));
        const detour = begin(try find("example.hooks", .task, ""));
        try testing.expectEqual(null, whose());
        const drawing = begin(try find("example.draws", .phase, "ui"));
        try testing.expectEqualStrings("example.draws", whose().?);
        const again = begin(try findHook("example.hooks", 0x2000));
        try testing.expectEqualStrings("example.draws", whose().?);
        for ([_]Span{ again, drawing, detour, called }) |s| _ = s.end();
        // Its tasks elsewhere count as the plugin's
        set(&background);
        try testing.expectEqualStrings("", whose().?);
        const working = begin(try find("example.hooks", .task, ""));
        try testing.expectEqualStrings("example.hooks", whose().?);
        _ = working.end();
    }

    test "a thread of ours holds up no one's frame" {
        const Other = struct {
            fn run(is: *bool) void {
                is.* = here() == &background;
            }
        };
        var is = false;
        (try os.thread.spawn("test", &is, Other.run)).join();
        try testing.expect(is);
    }

    test "a heap's calls are timed while they're asked to be" {
        const r = try heap.find("example.timed", "calls");
        const a = r.allocator();
        a.destroy(try a.create(u64));
        for (&r.calls.values) |*t| try testing.expectEqual(0, t.get().calls);
        timeCalls(true);
        defer timeCalls(false);
        a.destroy(try a.create(u64));
        try testing.expectEqual(1, r.calls.getPtr(.alloc).get().calls);
        try testing.expectEqual(1, r.calls.getPtr(.free).get().calls);
        resetAll();
        try testing.expectEqual(0, r.calls.getPtr(.free).get().calls);
    }
};

test {
    _ = tests;
}
