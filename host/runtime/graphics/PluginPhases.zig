//! `Wraith.Phases`: work in the phases of the game's pipelines, each one of a plugin's `Things`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Checked = @import("../PluginSkry.zig").Checked;
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Phases = @import("Phases.zig");
const Stored = @import("../scene/Stored.zig");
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

/// A `Phase` or `Pipeline` its code names.
pub const Named = struct {
    things: *Things,
    is: union(enum) { phase: *Phases.Phase, pipeline: *Phases.Pipeline },

    /// Its type, for a `Pipeline` with fields.
    type: ?Stored.Type = null,

    pub fn make(things: *Things, T: Skry.TypeId, why: *[]const u8) ByType.Error!Named {
        const l = switch (things.display.graphics.phases.find(T.name.slice())) {
            .phase => |x| return .{ .things = things, .is = .{ .phase = x } },
            .pipeline => |x| x,
            .none => return ByType.failed(why, "it isn't a Phase or a Pipeline"),
        };
        if (!l.is_pooled) return .{ .things = things, .is = .{ .pipeline = l } };
        const seen, const t = try ByType.typeIn(things.phases.seen, T, why);
        if (seen.unit.mem(t, seen.variant).alignment > 16) return ByType.failed(why, "its fields need more than 16 bytes of alignment");
        return .{ .things = things, .is = .{ .pipeline = l }, .type = .{ .unit = seen.unit, .variant = seen.variant, .type = t } };
    }
};

/// A `Skry.Queue` or `Wraith.AskedWork`, tracking its posts, so dropping it ends them and waits out a running one.
const Posts = struct {
    thing: Things.Thing,
    phase: *Phases.Phase,
    when: W.When,

    /// Guards the fields below.
    lock: os.sync.Mutex = .{},

    /// Each with a reference, till it's run or ended.
    pending: std.ArrayList(*Phases.Call) = .empty,

    over: bool = false,

    /// An `AskedWork`'s.
    work: ?Things.Callback(Tasks.Work) = null,

    asked: os.atomic.Value(bool) = .init(false),

    /// `work` is still the caller's on an error.
    fn create(things: *Things, phase: *Phases.Phase, when: W.When, work: ?Tasks.Work) error{ OutOfMemory, Closing }!*Posts {
        const a = things.display.graphics.phases.a;
        const x = try a.create(Posts);
        errdefer a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .phase = phase, .when = when, .work = if (work) |w| .init(things, w) else null };
        errdefer if (x.work) |*w| w.forget();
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

    pub fn ask(x: *Posts) void {
        if (x.asked.swap(true, .acq_rel)) return;
        if (!x.post(.init(x, run))) x.asked.store(false, .release);
    }

    fn run(x: *Posts) void {
        // It can be dropped from inside
        x.thing.ref();
        defer x.thing.unref();
        // First, so asking from here on is for the next round
        x.asked.store(false, .release);
        const w = &x.work.?;
        if (!w.enter()) return;
        defer w.leave();
        w.invoke(.{});
    }

    pub fn poll(_: *Posts) u32 {
        return 0;
    }

    pub fn drop(x: *Posts) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Posts);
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
        if (x.work) |*w| w.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Posts);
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
        t.things().say("{s} is a Pipeline, and this takes a Phase", .{T.name.slice()});
        return null;
    }

    fn pipeline(t: *PluginPhases, T: Skry.TypeId) ?*Named {
        const n = t.named(T) orelse return null;
        if (n.is == .pipeline) return n;
        t.things().say("{s} is a Phase, and this takes a Pipeline", .{T.name.slice()});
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
        return .from(t.posts(T, when, null) orelse return .none);
    }

    pub fn whenAsked(t: *PluginPhases, T: Skry.TypeId, when: W.When, work: Tasks.Work) W.AskedWork {
        return .from(t.posts(T, when, work) orelse {
            work.drop();
            return .none;
        });
    }

    fn posts(t: *PluginPhases, T: Skry.TypeId, when: W.When, work: ?Tasks.Work) ?*Posts {
        const x = t.phase(T) orelse return null;
        if (x.pipeline.is_pooled) {
            t.things().say("nothing can be queued to {s}, as its Pipeline has fields, so its next round could be for anything", .{x.name});
            return null;
        }
        switch (when) {
            .before, .on, .after => {},
            _ => return null,
        }
        return Posts.create(t.things(), x, when, work) catch null;
    }

    pub fn provide(t: *PluginPhases, T: Skry.TypeId) W.ProvidedPhase {
        const x = t.phase(T) orelse return .none;
        if (x.is_ours) {
            t.things().say("only Wraith can provide {s}", .{x.name});
            return .none;
        }
        return .from(Phases.Provided.create(t.things(), x) catch return .none);
    }

    pub fn providePipeline(t: *PluginPhases, T: Skry.TypeId) W.ProvidedPipeline(Skry.AnyValue) {
        const n = t.pipeline(T) orelse return .none;
        const of = n.type orelse {
            t.things().say("{s} has no fields, so its phases are provided instead", .{T.name.slice()});
            return .none;
        };
        return Phases.ProvidedPipeline.create(t.things(), n.is.pipeline, of) catch .none;
    }

    pub fn context(t: *PluginPhases, T: Skry.TypeId, out: *Skry.AnyValue) bool {
        const n = t.pipeline(T) orelse return false;
        const of = n.type orelse return false;
        const p = &t.things().display.graphics.phases;
        const x = (p.roundHere(n.is.pipeline) orelse return false).context;
        return Stored.copyAs(p.bridges orelse return false, x, of, @ptrCast(out)) catch false;
    }

    pub fn rounds(t: *PluginPhases, T: Skry.TypeId) u64 {
        return (t.pipeline(T) orelse return 0).is.pipeline.rounds.load(.monotonic);
    }

    pub fn isOn(t: *PluginPhases, T: Skry.TypeId) bool {
        const l = (t.pipeline(T) orelse return false).is.pipeline;
        return if (l.is_pooled) t.things().display.graphics.phases.roundHere(l) != null else l.isHere();
    }

    pub fn pipelines(t: *PluginPhases) skry.ConstSlice(W.PipelineInfo) {
        const a = Answers.fresh() catch return .empty;
        return .from(t.things().display.graphics.phases.infos(a) catch return .empty);
    }
};
