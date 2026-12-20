//! `Wraith.Phases`: work in the phases of the game's loops, each one of a plugin's `Things`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Checked = @import("../PluginSkry.zig").Checked;
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Phases = @import("Phases.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

/// A plugin's hold on phases, in its `Things`.
pub const State = struct {
    /// Its declarations, until it's freed.
    seen: ?Checked.Seen = null,

    named: ByType.ByType(Things, Named) = .{},

    /// Has what its Skry, `checked`, declares there for everyone.
    pub fn see(s: *State, things: *Things, checked: ?Checked.Seen) error{OutOfMemory}!void {
        const x = checked orelse return;
        try things.display.graphics.phases.declare(x.unit, x.variant, false);
        s.seen = x;
    }

    /// Once nothing of its plugin's runs.
    pub fn deinit(s: *State, things: *Things) void {
        const p = &things.display.graphics.phases;
        if (s.seen) |x| p.undeclare(x.unit, x.variant, false);
        s.named.deinit(p.a);
    }
};

/// A `Phase` or `Loop` its code names.
pub const Named = struct {
    things: *Things,
    is: union(enum) { phase: *Phases.Phase, loop: *Phases.Loop },

    pub fn make(things: *Things, T: Skry.TypeId, why: *[]const u8) ByType.Error!Named {
        return .{ .things = things, .is = switch (things.display.graphics.phases.find(T.name.slice())) {
            .phase => |x| .{ .phase = x },
            .loop => |x| .{ .loop = x },
            .none => return ByType.failed(why, "it isn't a Phase or a Loop"),
        } };
    }
};

/// A `Skry.Queue`, tracking its posts, so dropping it ends them and waits out a running one.
const Posts = struct {
    thing: Things.Thing,
    phase: *Phases.Phase,
    when: W.When,

    /// Guards the fields below.
    lock: os.sync.Mutex = .{},

    /// Each with a reference, till it's run or ended.
    pending: std.ArrayList(*Phases.Call) = .empty,

    over: bool = false,

    fn create(things: *Things, phase: *Phases.Phase, when: W.When) error{ OutOfMemory, Closing }!*Posts {
        const a = things.display.graphics.phases.a;
        const x = try a.create(Posts);
        errdefer a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .phase = phase, .when = when };
        try things.add(&x.thing);
        return x;
    }

    /// False leaves `work` the caller's.
    pub fn post(x: *Posts, work: Tasks.Work) bool {
        const things = x.thing.things;
        const a = things.display.graphics.phases.a;
        x.lock.lock();
        defer x.lock.unlock();
        if (x.over) return false;
        var i: usize = 0;
        while (i < x.pending.items.len) {
            const c = x.pending.items[i];
            if (!c.work.isOver()) {
                i += 1;
                continue;
            }
            _ = x.pending.swapRemove(i);
            c.thing.unref();
        }
        x.pending.ensureUnusedCapacity(a, 1) catch return false;
        const c = Phases.Call.create(things, x.phase, x.when, work, true) catch return false;
        c.thing.ref();
        x.pending.appendAssumeCapacity(c);
        return true;
    }

    pub fn poll(_: *Posts) u32 {
        return 0;
    }

    pub fn drop(x: *Posts) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x: *Posts = @alignCast(@fieldParentPtr("thing", t));
        var pending = took: {
            x.lock.lock();
            defer x.lock.unlock();
            x.over = true;
            const list = x.pending;
            x.pending = .empty;
            break :took list;
        };
        defer pending.deinit(t.things.display.graphics.phases.a);
        for (pending.items) |c| {
            c.thing.expire();
            c.thing.unref();
        }
    }

    fn destroy(t: *Things.Thing) void {
        const x: *Posts = @alignCast(@fieldParentPtr("thing", t));
        t.things.display.graphics.phases.a.destroy(x);
    }
};

/// A plugin's `Things`, as its `Wraith.Phases`.
pub const PluginPhases = opaque {
    fn things(t: *PluginPhases) *Things {
        return @ptrCast(@alignCast(t));
    }

    fn named(t: *PluginPhases, T: Skry.TypeId) ?*Named {
        const s = t.things();
        return s.phases.named.get(s.display.graphics.phases.a, s, T);
    }

    /// Null, and logged, if it isn't a phase.
    pub fn phase(t: *PluginPhases, T: Skry.TypeId) ?*Phases.Phase {
        const n = t.named(T) orelse return null;
        if (n.is == .phase) return n.is.phase;
        t.things().say("{s} is a Loop, and this takes a Phase", .{T.name.slice()});
        return null;
    }

    fn loop(t: *PluginPhases, T: Skry.TypeId) ?*Phases.Loop {
        const n = t.named(T) orelse return null;
        if (n.is == .loop) return n.is.loop;
        t.things().say("{s} is a Phase, and this takes a Loop", .{T.name.slice()});
        return null;
    }

    pub fn before(t: *PluginPhases, T: Skry.TypeId, work: Tasks.Work) Skry.Owned {
        return t.call(T, .before, work);
    }

    pub fn on(t: *PluginPhases, T: Skry.TypeId, work: Tasks.Work) Skry.Owned {
        return t.call(T, .on, work);
    }

    pub fn after(t: *PluginPhases, T: Skry.TypeId, work: Tasks.Work) Skry.Owned {
        return t.call(T, .after, work);
    }

    fn call(t: *PluginPhases, T: Skry.TypeId, when: W.When, work: Tasks.Work) Skry.Owned {
        const given = if (t.phase(T)) |x| Phases.Call.create(t.things(), x, when, work, false) catch null else null;
        return .from(given orelse {
            work.drop();
            return .none;
        });
    }

    pub fn queue(t: *PluginPhases, T: Skry.TypeId, when: W.When) Skry.Queue {
        const x = t.phase(T) orelse return .none;
        switch (when) {
            .before, .on, .after => {},
            _ => return .none,
        }
        return .from(Posts.create(t.things(), x, when) catch return .none);
    }

    pub fn provide(t: *PluginPhases, T: Skry.TypeId) W.ProvidedPhase {
        const x = t.phase(T) orelse return .none;
        if (x.is_ours) {
            t.things().say("only Wraith can provide {s}", .{x.name});
            return .none;
        }
        return .from(Phases.Provided.create(t.things(), x) catch return .none);
    }

    pub fn rounds(t: *PluginPhases, T: Skry.TypeId) u64 {
        return (t.loop(T) orelse return 0).rounds.load(.monotonic);
    }

    pub fn isOn(t: *PluginPhases, T: Skry.TypeId) bool {
        return (t.loop(T) orelse return false).isHere();
    }

    pub fn loops(t: *PluginPhases) skry.ConstSlice(W.LoopInfo) {
        const a = Answers.fresh() catch return .empty;
        return .from(t.things().display.graphics.phases.infos(a) catch return .empty);
    }
};
