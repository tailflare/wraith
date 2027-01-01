//! Entities made with `Scene.create`, which exist while they have `Created`, and what makes their game objects.

const std = @import("std");
const rt = @import("skry_rt_zig");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const History = @import("../history/History.zig");
const Phases = @import("../graphics/Phases.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const Tree = @import("Tree.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Error = Scene.Error;

/// There or not, as undo can bring it back with the same id.
pub const Created = struct {
    by: *const Tree.By,
    at: W.Transform,

    /// The component it's made from.
    kind: *Scene.Kind,

    /// Null if it has no object of ours to free.
    made: ?struct {
        from: *Stored,
        by: *Maker,

        /// Its maker couldn't change it, so make it again.
        must_go: bool = false,
    } = null,

    /// The value that failed, so it isn't tried again.
    tried: ?*Stored = null,

    /// The last round its maker tried in.
    asked: u64 = 0,

    pub fn forgetMade(x: *Created) void {
        if (x.made) |m| m.from.unref();
        x.made = null;
    }

    fn setTried(x: *Created, to: ?*Stored) void {
        if (to) |y| y.ref();
        if (x.tried) |y| y.unref();
        x.tried = to;
    }

    pub fn deinit(x: *Created) void {
        x.forgetMade();
        x.setTried(null);
    }
};

/// An object to free. `key` is its handle's, and ours.
pub const Gone = struct { entity: W.EntityId, key: []const u8 };

/// A plugin's functions that make one kind, called in its phase.
pub const Maker = struct {
    thing: Things.Thing,
    scene: *Scene,
    kind: *Scene.Kind,
    handle: *const PluginScene.Handle,
    phase: *Phases.Phase,
    when: W.When,
    given: Things.Callback(Given),

    call: ?*Phases.Call = null,

    /// Counts its turns. Only used there.
    round: u64 = 0,

    // Under the scene's lock

    /// Always has room for everything it made.
    gone: std.ArrayList(Gone) = .empty,

    leaving: bool = false,

    pub const Make = PluginScene.Taken("maker", 2);
    pub const Free = PluginScene.Taken("maker", 3);
    pub const Describe = PluginScene.Taken("maker", 4);
    pub const Change = PluginScene.Taken("maker", 5);

    const Given = struct {
        make: Make,
        free: Free,
        describe: Describe,
        change: Change,

        pub fn makeOne(g: Given, entity: W.EntityId, from: *const anyopaque, at: W.Transform) W.SceneError.Error!?W.GameHandle {
            return skry.idiom(g.make.table.?.call(g.make.self, entity, @ptrCast(from), at));
        }

        pub fn freeOne(g: Given, handle: W.GameHandle) void {
            g.free.table.?.call(g.free.self, handle);
        }

        pub fn changeOne(g: Given, entity: W.EntityId, from: *const anyopaque) bool {
            return g.change.table.?.call(g.change.self, entity, @ptrCast(from));
        }

        pub fn call(g: Given, args: struct { *Describing }) void {
            args[0].run(g.describe);
        }

        pub fn drop(g: Given) void {
            g.make.drop();
            g.free.drop();
            g.describe.drop();
            g.change.drop();
        }
    };

    /// Takes ownership of the functions on success.
    pub fn create(handle: *const PluginScene.Handle, phase: *Phases.Phase, when: W.When, make_: Make, free_: Free, describe: Describe, change_: Change) error{ OutOfMemory, Closing }!Skry.Owned {
        const things = handle.of.things;
        const s = handle.of.scene;
        const m = try s.a.create(Maker);
        errdefer s.a.destroy(m);
        m.* = .{
            .thing = .{ .things = things, .end = end, .destroy = destroy },
            .scene = s,
            .kind = handle.kind,
            .handle = handle,
            .phase = phase,
            .when = when,
            .given = .init(things, .{ .make = make_, .free = free_, .describe = describe, .change = change_ }),
        };
        errdefer m.given.forget();
        // Nothing is asked of it until it's in the list
        const call = try Phases.Call.create(things, phase, when, .init(m, turn), false);
        errdefer call.drop();
        m.call = call;
        s.lock.lock();
        defer s.lock.unlock();
        try m.kind.makers.ensureUnusedCapacity(s.a, 1);
        try things.add(&m.thing);
        m.kind.makers.insertAssumeCapacity(things.placeIn(m.kind.makers.items), m);
        m.tryAgain();
        s.moved();
        return .from(m);
    }

    pub fn drop(m: *Maker) void {
        m.thing.drop();
    }

    /// Retries what failed, as another maker may manage. Call with the scene's lock held.
    fn tryAgain(m: *Maker) void {
        for (m.scene.created.values()) |*x| if (x.kind == m.kind) x.setTried(null);
    }

    fn turn(m: *Maker) void {
        m.round += 1;
        m.work();
    }

    /// Frees objects to remove, and makes missing ones. Runs in its phase.
    fn work(m: *Maker) void {
        if (!m.given.enter()) return;
        defer m.given.leave();
        while (m.next()) |job| switch (job) {
            .free => |x| m.free(x),
            .change => |x| m.change(x) catch m.scene.log.print(.err, m.thing.things.id, "out of memory to change {s}", .{m.kind.name}),
            .make => |x| m.make(x) catch m.scene.log.print(.err, m.thing.things.id, "out of memory to make {s}", .{m.kind.name}),
        };
    }

    const Job = union(enum) {
        free: Gone,
        make: Making,

        /// Updates what was made in place.
        change: Making,
    };

    /// Holds a reference to `from`.
    const Making = struct { entity: W.EntityId, from: *Stored, at: W.Transform };

    fn next(m: *Maker) ?Job {
        const s = m.scene;
        s.lock.lock();
        defer s.lock.unlock();
        if (m.gone.pop()) |x| return .{ .free = x };
        for (s.created.keys(), s.created.values()) |e, *x| {
            if (x.kind != m.kind or !s.tree.has(e)) continue;
            const from = m.kind.values.get(e);
            if (x.made) |*made| {
                if (made.by != m or (!m.leaving and (from == null or Stored.same(made.from, from)))) continue;
                if (!m.leaving and !made.must_go and m.given.func.change.table != null) {
                    from.?.ref();
                    return .{ .change = .{ .entity = e, .from = from.?, .at = x.at } };
                }
                const key = s.takeKey(e);
                s.loseObject(e);
                return .{ .free = .{ .entity = e, .key = key orelse continue } };
            }
            if (m.leaving or m.kind.maker() != m or x.asked == m.round or s.known.getPtr(e).?.key != null) continue;
            const value = from orelse continue;
            if (Stored.same(x.tried, value)) continue;
            x.asked = m.round;
            m.gone.ensureUnusedCapacity(s.a, s.created.count()) catch {
                s.log.print(.err, m.thing.things.id, "out of memory to make {s}", .{m.kind.name});
                continue;
            };
            value.ref();
            return .{ .make = .{ .entity = e, .from = value, .at = x.at } };
        }
        return null;
    }

    fn free(m: *Maker, x: Gone) void {
        const s = m.scene;
        defer s.a.free(x.key);
        s.detached.waitOut(x.entity);
        m.given.invokeMethod("freeOne", .{Scene.handleIn(x.key)});
    }

    fn make(m: *Maker, x: Making) error{OutOfMemory}!void {
        defer x.from.unref();
        const s = m.scene;
        const room = try s.scratch.take();
        defer s.scratch.give(room);
        const c = &m.handle.component;
        const value = try x.from.as(room.arena.allocator(), c) orelse return m.fail(x, "it's from another version of the plugin");
        const made = m.given.invokeMethod("makeOne", .{ x.entity, value.ptr, x.at }) catch |err| {
            // It may be there later
            if (err == error.NotFound) return;
            const why = rt.explanation(m.thing.things.tasks.runtime, err);
            return m.fail(x, if (why.len > 0) why else @errorName(err));
        };
        return m.attach(x, made orelse return);
    }

    fn change(m: *Maker, x: Making) error{OutOfMemory}!void {
        const s = m.scene;
        const is_changed = blk: {
            errdefer m.changed(x, false);
            const room = try s.scratch.take();
            defer s.scratch.give(room);
            const value = try x.from.as(room.arena.allocator(), &m.handle.component) orelse break :blk false;
            break :blk m.given.invokeMethod("changeOne", .{ x.entity, value.ptr });
        };
        m.changed(x, is_changed);
    }

    /// Takes the reference in `x`.
    fn changed(m: *Maker, x: Making, is_changed: bool) void {
        m.scene.lock.lock();
        defer m.scene.lock.unlock();
        if (m.scene.created.getPtr(x.entity)) |one| if (one.made) |*made| if (made.by == m) {
            if (!is_changed) {
                made.must_go = true;
            } else {
                made.from.unref();
                made.from = x.from;
                return;
            }
        }
        x.from.unref();
    }

    fn attach(m: *Maker, x: Making, handle: W.GameHandle) error{OutOfMemory}!void {
        const s = m.scene;
        const is_there = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            if (!s.tree.has(x.entity)) break :blk false;
            try s.addBy(x.entity, m.thing.things);
            const one = s.created.getPtr(x.entity).?;
            x.from.ref();
            one.made = .{ .from = x.from, .by = m };
            one.setTried(null);
            s.take(s.not_made_ones, x.entity);
            break :blk true;
        };
        const err = if (!is_there) error.NotFound else if (s.attachHandle(x.entity, handle)) return else |err| err;
        {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.created.getPtr(x.entity)) |one| one.forgetMade();
            s.removeBy(x.entity, m.thing.things);
        }
        m.given.invokeMethod("freeOne", .{handle});
        switch (err) {
            // Deleted meanwhile
            error.NotFound => {},
            error.OutOfMemory => return error.OutOfMemory,
            error.Taken => try m.fail(x, "its object has an entity already. Add those your hooks see in the next update, as they can see one before make returns it"),
        }
    }

    /// Says why on the entity. It's tried again once what it's made from changes.
    fn fail(m: *Maker, x: Making, why: []const u8) error{OutOfMemory}!void {
        const s = m.scene;
        s.log.print(.err, m.thing.things.id, "can't make {s} of entity {d}: {s}", .{ m.kind.name, @backingInt(x.entity), why });
        var value: W.NotMade = .{ .why = .from(why) };
        const c = s.not_made_type;
        const said = Stored.create(s.a, c, .at(c.unit, c.variant, c.type, &value)) catch return error.OutOfMemory;
        defer said.unref();
        s.lock.lock();
        defer s.lock.unlock();
        if (!s.tree.has(x.entity)) return;
        s.created.getPtr(x.entity).?.setTried(x.from);
        try s.give(s.not_made_ones, x.entity, said);
    }

    /// Whether the game has any of its objects. Call with the scene's lock held.
    fn hasAny(m: *const Maker) bool {
        if (m.gone.items.len > 0) return true;
        return for (m.scene.created.values()) |x| {
            if (x.made) |made| if (made.by == m) break true;
        } else false;
    }

    /// Frees everything it made, in its phase.
    fn end(t: *Things.Thing) void {
        const m = t.as(Maker);
        const s = m.scene;
        const has_any = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            m.leaving = true;
            _ = m.kind.makers.orderedRemove(std.mem.findScalar(*Maker, m.kind.makers.items, m).?);
            m.tryAgain();
            s.moved();
            break :blk m.hasAny();
        };
        if (has_any) t.things.tasks.withinPhase(m.phase, m.when, .init(m, work)) catch |err| if (err == error.Deadlock)
            m.work()
        else
            s.log.print(.warn, t.things.id, "each {s} it made stays in the game, as {t}", .{ m.kind.name, err });
        m.call.?.drop();
        m.given.end();
        s.lock.lock();
        defer s.lock.unlock();
        for (s.created.values()) |*x| if (x.made) |made| if (made.by == m) x.forgetMade();
        for (m.gone.items) |x| s.a.free(x.key);
        m.gone.clearRetainingCapacity();
    }

    fn destroy(t: *Things.Thing) void {
        const m = t.as(Maker);
        const a = m.scene.a;
        m.gone.deinit(a);
        a.destroy(m);
    }
};

/// `from` is a value of `k`.
fn create(s: *Scene, things: *const Things, k: *Scene.Kind, from: *Stored, at: W.Transform, by: *History.Pending) Error!W.EntityId {
    s.lock.lock();
    defer s.lock.unlock();
    return add(s, things, k, from, at, by);
}

/// Call with the lock held.
fn add(s: *Scene, things: *const Things, k: *Scene.Kind, from: *Stored, at: W.Transform, by: *History.Pending) Error!W.EntityId {
    const who = try s.byOf(things.id);
    var value: W.Created = .{ .at = at };
    const c = s.created_type;
    const created = try Stored.create(s.a, c, .at(c.unit, c.variant, c.type, &value));
    defer created.unref();
    try s.created.ensureUnusedCapacity(s.a, 1);
    const e = try s.knowNew();
    s.created.putAssumeCapacity(e, .{ .by = who, .at = at, .kind = k });
    errdefer {
        if (s.tree.has(e)) s.drop(e);
        s.forgetCreated(e);
    }
    try s.change(s.created_ones, e, created, by);
    try s.change(k, e, from, by);
    return e;
}

/// `value` is one of `c`.
pub fn createFrom(s: *Scene, handle: *const PluginScene.Handle, value: *const anyopaque, at: W.Transform, by: *History.Pending) Error!W.EntityId {
    const c = &handle.component;
    if (!c.is_made_from) return error.Invalid;
    const from = try Stored.create(s.a, c, handle.at(value));
    defer from.unref();
    return create(s, handle.of.things, handle.kind, from, at, by);
}

pub fn createNamed(s: *Scene, things: *const Things, component: []const u8, at: W.Transform, by: *History.Pending) Error!W.EntityId {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    s.lock.lock();
    defer s.lock.unlock();
    const k = s.kinds.get(component) orelse return error.NotFound;
    const c = k.newest() orelse return error.NotFound;
    if (!c.is_made_from) return error.Invalid;
    const from = try Stored.create(s.a, c, try c.start(room.arena.allocator()));
    defer from.unref();
    return add(s, things, k, from, at, by);
}

/// Call with no lock held.
pub fn delete(s: *Scene, e: W.EntityId, by: *History.Pending) Error!void {
    {
        s.lock.lock();
        defer s.lock.unlock();
        if (!s.tree.has(e)) return error.NotFound;
        const kind = (s.created.getPtr(e) orelse return error.Invalid).kind;
        // Undo goes backwards, so the entity is back before its components
        for (s.kinds.values()) |k| if (k != s.created_ones and k != kind) {
            if (k.edits.get(e)) |x| try by.note(.{ .system = &s.games, .of = .{ .component = .{ .kind = k, .entity = e } } }, .{ .before = x.to, .after = x.from }, false);
            if ((k.newest() orelse continue).kind == .state and k.wasSet(e) != null) try s.change(k, e, null, by);
        }
        try s.change(kind, e, null, by);
        try by.note(.{ .system = &s.state, .of = .{ .component = .{ .kind = s.created_ones, .entity = e } } }, .{ .before = s.created_ones.values.get(e), .after = null }, false);
        s.drop(e);
    }
    s.isGone(e);
}

/// What an entity's made from, with a reference.
const From = struct { kind: *Scene.Kind, value: *Stored };

/// Without its transform, and what names its parts.
pub fn duplicate(s: *Scene, things: *Things, e: W.EntityId, at: W.Transform, by: *History.Pending) Error!W.EntityId {
    const from = try fromOf(s, things, e) orelse return error.NotFound;
    defer from.value.unref();
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(e)) return error.NotFound;
    const to = try add(s, things, from.kind, from.value, at, by);
    errdefer {
        s.drop(to);
        s.forgetCreated(to);
    }
    for (s.kinds.values()) |k| {
        const c = k.newest() orelse continue;
        if (k == s.created_ones or c.is_made_from or c.names_parts) continue;
        if (c.kind == .state) {
            if (k.wasSet(e)) |x| try s.change(k, to, x, by);
            continue;
        }
        const x = k.edits.get(e) orelse continue;
        if (std.mem.eql(u8, k.name, "Wraith.Transform")) continue;
        try k.edits.ensureUnusedCapacity(s.a, 1);
        if (k.held.get(e)) |held| try k.held.put(s.a, to, held);
        try by.note(.{ .system = &s.games, .of = .{ .component = .{ .kind = k, .entity = to } } }, .{ .before = x.from, .after = x.to }, false);
        x.ref();
        k.edits.putAssumeCapacity(to, x);
    }
    return to;
}

/// What `e` is made from, if anything says.
fn fromOf(s: *Scene, things: *Things, e: W.EntityId) error{OutOfMemory}!?From {
    var makers: std.ArrayList(*Maker) = .empty;
    defer makers.deinit(s.a);
    defer for (makers.items) |m| m.thing.unref();
    {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.created.getPtr(e)) |x| {
            const value = x.kind.wasSet(e) orelse return null;
            value.ref();
            return .{ .kind = x.kind, .value = value };
        }
        for (s.kinds.values()) |k| if (k.maker()) |m| if (m.given.func.describe.table != null) {
            try makers.append(s.a, m);
            m.thing.ref();
        }
    }
    for (makers.items) |m| {
        var x: Describing = .{ .maker = m, .entity = e };
        things.tasks.withinPhase(m.phase, m.when, .init(&x, Describing.ask)) catch |err| if (err == error.Deadlock) x.ask();
        if (x.is_lost) return error.OutOfMemory;
        if (x.value) |value| return .{ .kind = m.kind, .value = value };
    }
    return null;
}

const Describing = struct {
    maker: *Maker,
    entity: W.EntityId,
    value: ?*Stored = null,
    is_lost: bool = false,

    fn ask(x: *Describing) void {
        x.maker.given.call(.{x});
    }

    fn run(x: *Describing, f: Maker.Describe) void {
        x.read(f) catch {
            x.is_lost = true;
        };
    }

    fn read(x: *Describing, f: Maker.Describe) error{OutOfMemory}!void {
        const s = x.maker.scene;
        const room = try s.scratch.take();
        defer s.scratch.give(room);
        const c = &x.maker.handle.component;
        const into = try dyn.fill.make(room.arena.allocator(), c.unit, c.variant, c.type);
        if (!f.table.?.call(f.self, x.entity, @ptrCast(into.ptr))) return;
        x.value = Stored.create(s.a, c, into) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return,
        };
    }
};

/// Calls `clear` if any change was to something `things` added or applies. True if it did.
pub fn clearOf(s: *Scene, history: *History, things: *const Things) error{OutOfMemory}!bool {
    const Of = struct {
        scene: *Scene,
        things: *const Things,

        fn has(x: @This(), of: History.What) bool {
            if (of.of != .component or (of.system != &x.scene.state and of.system != &x.scene.games)) return false;
            const kind: *Scene.Kind = @ptrCast(@alignCast(of.of.component.kind));
            x.scene.lock.lock();
            defer x.scene.lock.unlock();
            for (kind.appliers.items) |h| if (h.thing.things == x.things) return true;
            return x.scene.isBy(of.of.component.entity, x.things);
        }
    };
    if (!history.anyChanged(Of{ .scene = s, .things = things }, Of.has) and !s.controls.haveAnyOf(s, things)) return false;
    try clear(s, history);
    return true;
}

/// Undoes everything for good, removes what was created, and gives the game its cameras back.
pub fn clear(s: *Scene, history: *History) error{OutOfMemory}!void {
    s.controls.letGoOfAll();
    try history.undoAll(&.{ &s.state, &s.games });
    while (true) {
        const e = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            // Newest first, so children go before parents
            var i = s.created.count();
            while (i > 0) {
                i -= 1;
                const e = s.created.keys()[i];
                const is_there = s.tree.has(e);
                if (is_there) s.drop(e);
                s.forgetCreated(e);
                if (is_there) break :blk e;
            }
            return;
        };
        s.isGone(e);
    }
}
