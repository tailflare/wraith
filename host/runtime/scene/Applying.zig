//! Puts edits in the game at one point of its frame, and the game's own values back at another.

const std = @import("std");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const wraith = @import("wraith");
const Difference = @import("Difference.zig");
const Overriding = @import("Overriding.zig");
const Phases = @import("../graphics/Phases.zig");
const Reader = @import("Reader.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const usage = @import("lib_usage");
const Allocator = std.mem.Allocator;
const W = wraith.Wraith;

const Applying = @This();

scene: *Scene,

/// Null for the scene's own, which go on as it's read and come off before the game's next update.
span: ?Span = null,

/// What its phases call.
going_on: Phases.Edits = undefined,

going_off: Phases.Edits = undefined,

/// Held as they're put on or taken off, but by rounds of a pipeline with fields.
lock: os.sync.Mutex = .{},

/// They're on, by `thread`.
is_on: os.atomic.Value(bool) = .init(false),

thread: os.atomic.Value(u32) = .init(0),

// Changed on the game's thread, under the scene's lock

entries: std.array_hash_map.Auto(Key, Entry) = .empty,

/// What entities were with edits on, which is what's read of them while they're off.
seen: std.array_hash_map.Auto(Key, Seen) = .empty,

/// Held edits whose value isn't in the game right now, so each is said once.
waiting: std.array_hash_map.Auto(Key, void) = .empty,

round: u64 = 0,

/// For `began` and `ended` without a round of their own, under `lock`.
going: Going,

/// Those of rounds that can run at once, while they're unused. Under the scene's lock.
spare: std.ArrayList(*Going) = .empty,

/// How many of those there are, used or not.
made: usize = 0,

/// One time they're put on or taken off.
pub const Going = struct {
    /// Only these entities', or null for all.
    only: ?[]const W.EntityId = null,

    round: u64 = 0,
    puts: std.ArrayList(Put) = .empty,

    /// Its memory.
    arena: std.heap.ArenaAllocator,

    pub fn has(g: *const Going, entity: W.EntityId) bool {
        return std.mem.findScalar(W.EntityId, g.only orelse return true, entity) != null;
    }

    fn clear(g: *Going, a: Allocator) void {
        for (g.puts.items) |*x| x.deinit(a);
        g.puts.clearRetainingCapacity();
        _ = g.arena.reset(.retain_capacity);
    }

    fn deinit(g: *Going, a: Allocator) void {
        g.puts.deinit(a);
        g.arena.deinit();
    }
};

pub const Point = struct {
    phase: *Phases.Phase,
    when: W.When,

    pub fn moment(x: Point) *Phases.Moment {
        return x.phase.moment(x.when).?;
    }
};

/// Where they're put on, and where they come off, if they do.
pub const Span = struct {
    from: Point,
    to: ?Point = null,

    pub fn is(x: Span, y: Span) bool {
        return std.meta.eql(x, y);
    }
};

pub const Key = struct { kind: *Scene.Kind, entity: W.EntityId };

const Entry = struct {
    /// The game's, as it was put back.
    was: *Stored,

    /// As it's read back with the edit on.
    with: *Stored,

    /// As it's read back once it's off, which rounding can change.
    left: ?*Stored = null,

    on: bool = true,
    round: u64,

    fn unref(x: Entry) void {
        x.was.unref();
        x.with.unref();
        if (x.left) |y| y.unref();
    }
};

const Seen = struct { value: *Stored, round: u64 };

/// What's to be done to one of the game's values.
pub const Put = struct {
    kind: *Scene.Kind,
    entity: W.EntityId,
    what: union(enum) {
        /// It lasts.
        holding: Scene.Holding,

        /// It's done once.
        set: Scene.Set,

        /// It was taken off, and is to stay on.
        stays: Scene.Edited,

        /// Its edit's gone, but still on.
        gone,
    },

    // Worked out on the game's thread
    by: ?*Reader = null,
    was: dyn.Value = undefined,
    to: ?dyn.Value = null,

    fn deinit(x: *Put, a: Allocator) void {
        if (x.by) |w| Scene.letGo(w);
        switch (x.what) {
            .holding => |h| h.unref(),
            .set => |*y| y.deinit(a),
            .stays => |y| y.unref(),
            .gone => {},
        }
    }
};

pub fn deinit(d: *Applying) void {
    const a = d.scene.a;
    for (d.entries.values()) |x| x.unref();
    d.entries.deinit(a);
    for (d.seen.values()) |x| x.value.unref();
    d.seen.deinit(a);
    d.waiting.deinit(a);
    d.going.deinit(a);
    for (d.spare.items) |g| {
        g.deinit(a);
        a.destroy(g);
    }
    d.spare.deinit(a);
}

/// Has its phases put them on and take them off, from now on.
pub fn follow(d: *Applying, phases: *Phases) void {
    const span = d.span.?;
    d.going_on = .{ .context = d, .call = began };
    d.going_off = .{ .context = d, .call = ended };
    if (span.to) |to| phases.addEdits(&to.moment().off, &d.going_off);
    phases.addEdits(&span.from.moment().on, &d.going_on);
}

fn began(context: *anyopaque, round: ?*const Phases.Round) void {
    const d: *Applying = @ptrCast(@alignCast(context));
    d.within(round orelse return d.putOn(), put);
}

fn ended(context: *anyopaque, round: ?*const Phases.Round) void {
    const d: *Applying = @ptrCast(@alignCast(context));
    d.within(round orelse return d.takeOff(), takeAll);
}

/// Does `what` for the entities `round` is for, as others do for theirs.
fn within(d: *Applying, round: *const Phases.Round, comptime what: fn (*Applying, *Going) void) void {
    if (round.entities.items.len == 0) return;
    const span = usage.timing.begin(d.scene.timed.edits);
    defer _ = span.end();
    const g = d.takeGoing() catch return d.lost();
    defer d.giveGoing(g);
    g.only = round.entities.items;
    what(d, g);
}

fn takeGoing(d: *Applying) error{OutOfMemory}!*Going {
    const s = d.scene;
    s.lock.lock();
    defer s.lock.unlock();
    if (d.spare.pop()) |g| return g;
    try d.spare.ensureTotalCapacity(s.a, d.made + 1);
    const g = try s.a.create(Going);
    g.* = .{ .arena = .init(s.a) };
    d.made += 1;
    return g;
}

fn giveGoing(d: *Applying, g: *Going) void {
    const s = d.scene;
    g.clear(s.a);
    s.lock.lock();
    defer s.lock.unlock();
    d.spare.appendAssumeCapacity(g);
}

/// Whether it goes on in rounds that can run at once.
fn isPooled(d: *const Applying) bool {
    return if (d.span) |x| x.from.phase.pipeline.is_pooled else false;
}

pub fn comesOff(d: *const Applying) bool {
    return if (d.span) |x| x.to != null else true;
}

/// Has `x`, which is ending, put nothing on again, once what it has on is off. If its phase has stopped running, some stay on.
pub fn leave(d: *Applying, x: *Reader) void {
    const s = d.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        x.is_leaving = true;
        s.moved();
        if (!d.comesOff() or !d.isIn(x)) return;
    }
    // One round's work is over once it is
    if (d.span) |y| if (y.to.?.phase.pipeline.is_pooled) return (s.phases orelse return).waitOut(y.to.?.phase.pipeline);
    // From inside its own work, that's done after
    if (d.thread.load(.acquire) == os.thread.currentId()) {
        if (!d.lock.tryLock()) return;
        defer d.lock.unlock();
        return d.takeAll(&d.going);
    }
    const to = if (d.span) |y| y.to.? else Point{ .phase = (s.phases orelse return).phaseOf(W.Update), .when = .before };
    var nothing: u8 = 0;
    x.thing.things.tasks.withinPhase(to.phase, to.when, .init(&nothing, struct {
        fn wait(_: *u8) void {}
    }.wait)) catch |err| s.log.print(.info, x.thing.things.id, "edits to {s} stay in the game, as {t}", .{ x.handle.component.name, err });
}

/// Whether anything of `x`'s is on. Under the scene's lock.
fn isIn(d: *const Applying, x: *const Reader) bool {
    return for (d.entries.keys(), d.entries.values()) |key, e| {
        if (e.on and key.kind == x.handle.kind and x.attached.contains(key.entity)) break true;
    } else d.scene.overriding.isOn(d, x);
}

fn lost(d: *Applying) void {
    d.scene.log.print(.err, "wraith.scene", "out of memory to hold edits", .{});
}

/// Puts what's edited in the game, on this thread.
pub fn putOn(d: *Applying) void {
    const span = usage.timing.begin(d.scene.timed.edits);
    defer _ = span.end();
    d.lock.lock();
    defer d.lock.unlock();
    // The last round never got to where they come off
    if (d.comesOff()) d.takeAll(&d.going);
    d.thread.store(os.thread.currentId(), .release);
    d.is_on.store(true, .release);
    defer d.going.clear(d.scene.a);
    d.put(&d.going);
}

fn put(d: *Applying, g: *Going) void {
    const s = d.scene;
    s.gather(d, g) catch return d.lost();
    {
        s.lock.lock();
        defer s.lock.unlock();
        d.round += 1;
        g.round = d.round;
    }
    if (g.puts.items.len > 0) d.putAll(g) catch d.lost();
    Overriding.putAll(s, d, g) catch d.lost();
    d.prune(g);
}

fn putAll(d: *Applying, g: *Going) error{OutOfMemory}!void {
    const s = d.scene;
    const a = g.arena.allocator();
    // All read before any's changed, as one can move another
    for (g.puts.items) |*p| {
        p.by = s.writerOf(p.kind, p.entity) orelse continue;
        p.to = try d.wanted(a, p);
    }
    for (g.puts.items) |*p| if (p.to) |to| {
        const w = p.by.?;
        w.write(a, p.entity, to, .apply) catch |err| {
            p.to = null;
            if (err == error.NotFound and p.what == .holding) try d.wait(w, p, g.round) else s.cantPut(w, p, err);
        };
    };
    for (g.puts.items) |*p| if (p.to != null) {
        if (p.what == .set) s.wrote(p.kind, p.entity);
        if (p.what != .holding) continue;
        const now = try p.by.?.now(a, p.entity) orelse continue;
        try d.enter(.{ .kind = p.kind, .entity = p.entity }, &p.by.?.handle.component, p.was, now, g.round);
    };
    if (d.comesOff()) for (g.puts.items) |p| if (p.to != null and p.what == .holding) try d.see(g, p.entity);
}

/// Its edit stays held, as it can be there again in the next round.
fn wait(d: *Applying, w: *const Reader, p: *const Put, round: u64) error{OutOfMemory}!void {
    const s = d.scene;
    const key: Key = .{ .kind = p.kind, .entity = p.entity };
    {
        s.lock.lock();
        defer s.lock.unlock();
        // What's the game's is still told by it
        if (d.entries.getPtr(key)) |e| e.round = round;
        if ((try d.waiting.getOrPut(s.a, key)).found_existing) return;
    }
    s.log.print(.info, w.thing.things.id, "{s} of entity {d} isn't in the game right now, so its edit waits", .{ p.kind.name, @backingInt(p.entity) });
}

/// What to write for `p`, or null if there's nothing to.
fn wanted(d: *Applying, a: Allocator, p: *Put) error{OutOfMemory}!?dyn.Value {
    const s = d.scene;
    const w = p.by.?;
    const c = &w.handle.component;
    switch (p.what) {
        .holding => |x| {
            p.was = try d.gamesOf(a, p, w, try w.now(a, p.entity) orelse return null);
            if (x.from != null) try s.keepUnder(p.kind, p.entity, c, p.was);
            if (x.keeps) try s.keepGames(p.kind, p.entity, c, p.was);
            return try x.on(a, c, p.was);
        },
        .set => |*x| {
            const is_held = s.isHeldUnedited(p.kind, p.entity);
            const now = if (x.value == null or is_held) try w.now(a, p.entity) else null;
            const to = try x.on(a, c, now) orelse {
                s.cantPut(w, p, error.NotFound);
                return null;
            };
            if (is_held) if (now) |game| if (try s.holdSet(p.kind, c, p.entity, game, to)) |h| {
                x.deinit(s.a);
                p.what = .{ .holding = h };
                s.wrote(p.kind, p.entity);
                return d.wanted(a, p);
            };
            return to;
        },
        .stays => |x| return try x.on(a, c, try w.now(a, p.entity) orelse return null),
        .gone => return try d.gamesOf(a, p, w, try w.now(a, p.entity) orelse return null),
    }
}

/// The game's own of `now`, which can have the edit on.
fn gamesOf(d: *Applying, a: Allocator, p: *const Put, w: *Reader, now: dyn.Value) error{OutOfMemory}!dyn.Value {
    const s = d.scene;
    const c = &w.handle.component;
    s.lock.lock();
    defer s.lock.unlock();
    const e = d.entries.get(.{ .kind = p.kind, .entity = p.entity }) orelse {
        // Set once, and held since
        const x = if (p.what == .holding) p.what.holding else return now;
        if (x.from) |from| if (x.to.holds(now)) return try from.as(a, c) orelse now;
        return now;
    };
    const with = if (e.on) e.with else e.left orelse return now;
    return Difference.back(a, now, try with.as(a, c) orelse return now, try e.was.as(a, c) orelse return now);
}

fn enter(d: *Applying, key: Key, c: *const @import("Component.zig"), was: dyn.Value, with: dyn.Value, round: u64) error{OutOfMemory}!void {
    const s = d.scene;
    s.lock.lock();
    defer s.lock.unlock();
    const before = (try hold(key, c, was)) orelse return;
    errdefer before.unref();
    const after = (try hold(key, c, with)) orelse return before.unref();
    errdefer after.unref();
    const at = try d.entries.getOrPut(s.a, key);
    if (at.found_existing) at.value_ptr.unref();
    at.value_ptr.* = .{ .was = before, .with = after, .round = round };
    _ = d.waiting.swapRemove(key);
}

fn hold(key: Key, c: *const @import("Component.zig"), x: dyn.Value) error{OutOfMemory}!?*Stored {
    return key.kind.hold(c, x) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => null,
    };
}

/// Remembers all of `entity` that goes on with it, as moving one can change another.
fn see(d: *Applying, g: *Going, entity: W.EntityId) error{OutOfMemory}!void {
    const s = d.scene;
    const a = g.arena.allocator();
    for (try s.kindsBy(a, d, entity)) |k| {
        const key: Key = .{ .kind = k, .entity = entity };
        {
            s.lock.lock();
            defer s.lock.unlock();
            if (d.seen.get(key)) |x| if (x.round == g.round) continue;
        }
        var i: usize = 0;
        const w = s.nextOf(k, entity, false, &i) orelse continue;
        defer Scene.letGo(w);
        const now = try w.now(a, entity) orelse continue;
        s.lock.lock();
        defer s.lock.unlock();
        const made = try hold(key, &w.handle.component, now) orelse continue;
        errdefer made.unref();
        const at = try d.seen.getOrPut(s.a, key);
        if (at.found_existing) at.value_ptr.value.unref();
        at.value_ptr.* = .{ .value = made, .round = g.round };
    }
}

/// Forgets what has no edit now.
fn prune(d: *Applying, g: *const Going) void {
    const s = d.scene;
    s.lock.lock();
    defer s.lock.unlock();
    var i = d.entries.count();
    while (i > 0) {
        i -= 1;
        if (d.entries.values()[i].round == g.round or !g.has(d.entries.keys()[i].entity)) continue;
        d.entries.values()[i].unref();
        d.entries.swapRemoveAt(i);
    }
    i = d.seen.count();
    while (i > 0) {
        i -= 1;
        if (d.seen.values()[i].round == g.round or !g.has(d.seen.keys()[i].entity)) continue;
        d.seen.values()[i].value.unref();
        d.seen.swapRemoveAt(i);
    }
}

/// Puts the game's values back, but for what the game has changed since.
pub fn takeOff(d: *Applying) void {
    if (!d.is_on.load(.acquire) and !d.isPooled()) return;
    const span = usage.timing.begin(d.scene.timed.edits);
    defer _ = span.end();
    d.lock.lock();
    defer d.lock.unlock();
    d.takeAll(&d.going);
    d.is_on.store(false, .release);
}

/// Under its lock, unless it's a round's.
fn takeAll(d: *Applying, g: *Going) void {
    defer _ = g.arena.reset(.retain_capacity);
    Overriding.takeAll(d.scene, d, g) catch d.lost();
    // Few, and an entity can go meanwhile
    while (d.next(g)) |x| {
        defer x.unref();
        d.takeOne(g, x) catch d.lost();
    }
}

const Taken = struct {
    key: Key,
    was: *Stored,
    with: *Stored,

    fn unref(x: Taken) void {
        x.was.unref();
        x.with.unref();
    }
};

/// One that was on, marked as off.
fn next(d: *Applying, g: *const Going) ?Taken {
    const s = d.scene;
    s.lock.lock();
    defer s.lock.unlock();
    var i: usize = 0;
    while (i < d.entries.count()) {
        const key = d.entries.keys()[i];
        const e = &d.entries.values()[i];
        if (!e.on or !g.has(key.entity)) {
            i += 1;
            continue;
        }
        // It's to stay where it is
        if (s.staysOn(key.kind, key.entity)) {
            e.unref();
            d.entries.swapRemoveAt(i);
            continue;
        }
        e.on = false;
        e.was.ref();
        e.with.ref();
        return .{ .key = key, .was = e.was, .with = e.with };
    }
    return null;
}

fn takeOne(d: *Applying, g: *Going, x: Taken) error{OutOfMemory}!void {
    const s = d.scene;
    const a = g.arena.allocator();
    const w = s.readerBy(x.key.kind, x.key.entity, d) orelse return;
    defer Scene.letGo(w);
    const c = &w.handle.component;
    const now = try w.now(a, x.key.entity) orelse return;
    const to = try Difference.back(a, now, try x.with.as(a, c) orelse return, try x.was.as(a, c) orelse return);
    w.write(a, x.key.entity, to, .rollback) catch |err| return s.cantPutBack(w, x.key.kind, x.key.entity, err);
    const left = try w.now(a, x.key.entity) orelse return;
    s.lock.lock();
    defer s.lock.unlock();
    const e = d.entries.getPtr(x.key) orelse return;
    // The game changed it meanwhile
    if (!x.was.holds(to)) if (try hold(x.key, c, to)) |y| {
        e.was.unref();
        e.was = y;
    };
    const made = try hold(x.key, c, left) orelse return;
    if (e.left) |y| y.unref();
    e.left = made;
}

/// What `entity`'s was with its edit on, if it's off now. Under the scene's lock.
pub fn seenOf(d: *const Applying, kind: *Scene.Kind, entity: W.EntityId) ?*Stored {
    if (d.is_on.load(.acquire)) return null;
    return (d.seen.get(.{ .kind = kind, .entity = entity }) orelse return null).value;
}

/// `entity`'s gone. Under the scene's lock.
pub fn forget(d: *Applying, kind: *Scene.Kind, entity: W.EntityId) void {
    const key: Key = .{ .kind = kind, .entity = entity };
    d.scene.overriding.forget(d.scene.a, key);
    _ = d.waiting.swapRemove(key);
    if (d.entries.fetchSwapRemove(key)) |x| x.value.unref();
    if (d.seen.fetchSwapRemove(key)) |x| x.value.value.unref();
}
