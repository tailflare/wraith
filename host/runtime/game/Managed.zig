//! The game's C# runtimes, offered by plugins, and C# names. Calls run on the thread's own stack so the runtime sees their objects. Any thread.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const offered = @import("../offered.zig");
const Names = @import("Names.zig");
const Things = @import("../Things.zig");
const Gate = @import("../Gate.zig");
const atomic = os.atomic;
const W = wraith.Wraith;
const Problem = Names.Problem;

const Managed = @This();

pub const Error = W.ManagedError.Error;

gpa: std.mem.Allocator,

/// For the rest.
lock: os.sync.Mutex = .{},

/// Never freed, as plugins keep them. A slot is reused when its runtime is gone.
slots: std.ArrayList(*Slot) = .empty,

/// Which members have been found where, for as long as their runtimes are there.
found: std.hash_map.Auto(usize, []const u8) = .empty,

/// What functions that are `Managed` call, by the address their plugins have for them.
stand_ins: std.hash_map.Auto(usize, StandIn) = .empty,

changes: atomic.Value(u32) = .init(1),

const StandIn = struct {
    method: []const u8,

    /// Its method has it as an object, like text.
    has_objects: bool,
};

pub const Slot = struct {
    managed: *Managed,
    info: W.ManagedInfo,

    /// Null if there's none. Call with the lock held.
    offer: ?*Offer,

    /// Its offer, valid until `Offer.leave`.
    pub fn enter(s: *Slot) ?*Offer {
        s.managed.lock.lock();
        defer s.managed.lock.unlock();
        const o = s.offer orelse return null;
        // Still in its slot, so open
        _ = o.gate.enter();
        return o;
    }
};

pub fn deinit(m: *Managed) void {
    for (m.slots.items) |s| {
        m.gpa.free(s.info.label.slice());
        m.gpa.destroy(s);
    }
    m.slots.deinit(m.gpa);
    m.forgetFound();
    m.found.deinit(m.gpa);
    m.stand_ins.deinit(m.gpa);
}

/// Under the lock, or once nothing uses it.
fn forgetFound(m: *Managed) void {
    var names = m.found.valueIterator();
    while (names.next()) |n| m.gpa.free(n.*);
    m.found.clearRetainingCapacity();
}

/// Lookups through them are done again. After one is removed, all of them.
fn moved(m: *Managed, gone: bool) void {
    _ = m.changes.fetchAdd(1, .release);
    const names: *Names = @alignCast(@fieldParentPtr("managed", m));
    names.managedMoved(gone);
}

/// A runtime a plugin offers, its `Things`' to end.
pub const Offer = struct {
    thing: Things.Thing,
    slot: *Slot,
    runtime: W.ManagedRuntime,

    gate: Gate = .{},

    pub fn leave(o: *Offer) void {
        o.gate.leave(o.thing.things.tasks.fibers, {}, Gate.nothing);
    }

    /// Calls the runtime's `method`. Results last until this thread's next call into it. Call after `enter`.
    pub fn ask(o: *Offer, comptime method: []const u8, args: anytype, why: *Problem) Error!offered.Answer(W.ManagedRuntime, W.ManagedError, method) {
        return offered.ask(W.ManagedError, o.thing.things.tasks.fibers, o.runtime, method, args, why);
    }

    /// `call` on this thread's own stack.
    pub fn offFiber(o: *Offer, ctx: anytype, comptime call: fn (@TypeOf(ctx)) void) void {
        o.thing.things.tasks.runOffFiber(ctx, call);
    }

    pub fn changed(o: *Offer) void {
        o.slot.managed.moved(false);
    }

    pub fn drop(o: *Offer) void {
        o.thing.drop();
    }

    fn of(t: *Things.Thing) *Offer {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const o = of(t);
        const m = o.slot.managed;
        {
            m.lock.lock();
            defer m.lock.unlock();
            o.slot.offer = null;
            m.forgetFound();
        }
        o.gate.close(t.things.tasks.fibers, {}, Gate.nothing);
        m.moved(true);
    }

    fn destroy(t: *Things.Thing) void {
        const o = of(t);
        o.slot.managed.gpa.destroy(o);
    }
};

/// Offers `runtime` to everyone, for `things`' plugin.
pub fn offer(m: *Managed, things: *Things, runtime: W.ManagedRuntime) error{ OutOfMemory, Closing }!*Offer {
    const info = runtime.info();
    const o = try m.gpa.create(Offer);
    errdefer m.gpa.destroy(o);
    {
        m.lock.lock();
        defer m.lock.unlock();
        const s = for (m.slots.items) |s| {
            if (s.offer == null and s.info.kind == info.kind and s.info.game == info.game and std.mem.eql(u8, s.info.label.slice(), info.label.slice())) break s;
        } else made: {
            try m.slots.ensureUnusedCapacity(m.gpa, 1);
            const label = try m.gpa.dupe(u8, info.label.slice());
            errdefer m.gpa.free(label);
            const s = try m.gpa.create(Slot);
            s.* = .{ .managed = m, .info = .{ .kind = info.kind, .label = .from(label), .game = info.game }, .offer = null };
            // The game's own first
            m.slots.insertAssumeCapacity(if (info.game) 0 else m.slots.items.len, s);
            break :made s;
        };
        o.* = .{ .thing = .{ .things = things, .end = Offer.end, .destroy = Offer.destroy }, .slot = s, .runtime = runtime };
        try things.add(&o.thing);
        s.offer = o;
    }
    m.moved(false);
    return o;
}

/// Each there is, the game's own first, with `a`.
pub fn all(m: *Managed, a: std.mem.Allocator) error{OutOfMemory}![]*Slot {
    m.lock.lock();
    defer m.lock.unlock();
    var out: std.ArrayList(*Slot) = .empty;
    for (m.slots.items) |s| if (s.offer != null) try out.append(a, s);
    return out.items;
}

/// The offer of the first from `at` on with one, entered, moving `at` past it.
pub fn next(m: *Managed, at: *usize) ?*Offer {
    m.lock.lock();
    defer m.lock.unlock();
    while (at.* < m.slots.items.len) {
        const o = m.slots.items[at.*].offer;
        at.* += 1;
        if (o) |x| {
            _ = x.gate.enter();
            return x;
        }
    }
    return null;
}

/// Whether `name` is a C# one, like `Game.Player:Heal`.
pub fn isMember(name: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return false;
    return colon > 0 and colon + 1 < name.len;
}

/// Where `member` is, in the first runtime with it.
pub fn find(m: *Managed, member: []const u8, why: *Problem) ?usize {
    return m.ask("address", member, why);
}

fn ask(m: *Managed, comptime what: []const u8, member: []const u8, why: *Problem) ?usize {
    var at: usize = 0;
    why.set("the game's C# isn't running");
    while (m.next(&at)) |o| {
        defer o.leave();
        const there = o.ask(what, .{wraith.skry.String.from(member)}, why) catch |err| {
            if (why.message().len == 0) why.print("{t}", .{err});
            if (err == error.NotFound) continue;
            return null;
        };
        m.foundAt(there, member);
        return there;
    }
    return null;
}

/// `member` is at `at`.
pub fn foundAt(m: *Managed, at: usize, member: []const u8) void {
    m.lock.lock();
    defer m.lock.unlock();
    if (m.found.contains(at)) return;
    // If out of memory, hooks it like any code
    const copy = m.gpa.dupe(u8, member) catch return;
    m.found.put(m.gpa, at, copy) catch m.gpa.free(copy);
}

/// Whether a member's at `at`.
pub fn isManaged(m: *Managed, at: usize) bool {
    m.lock.lock();
    defer m.lock.unlock();
    return m.found.contains(at);
}

pub fn addStandIn(m: *Managed, at: usize, s: StandIn) error{OutOfMemory}!void {
    m.lock.lock();
    defer m.lock.unlock();
    try m.stand_ins.put(m.gpa, at, s);
}

pub fn removeStandIn(m: *Managed, at: usize) void {
    m.lock.lock();
    defer m.lock.unlock();
    _ = m.stand_ins.remove(at);
}

/// Where a hook on `at` should go. The runtime can move it if `at` is a C# method.
pub fn behind(m: *Managed, at: usize, why: *Problem) ?usize {
    const method = blk: {
        m.lock.lock();
        defer m.lock.unlock();
        const s = m.stand_ins.get(at) orelse break :blk m.gpa.dupe(u8, m.found.get(at) orelse return at) catch return null;
        if (s.has_objects) {
            why.print("{s} uses text or lists, which are objects in C#. Declare them as pointers to hook it", .{s.method});
            return null;
        }
        break :blk m.gpa.dupe(u8, s.method) catch return null;
    };
    defer m.gpa.free(method);
    return m.ask("entry", method, why);
}

test isMember {
    try std.testing.expect(isMember("Game.Player:Heal"));
    try std.testing.expect(isMember("UnityEngine.Time::get_deltaTime"));
    for ([_][]const u8{ "kernel32.dll!Sleep", ":Heal", "Player:" }) |n| try std.testing.expect(!isMember(n));
}
