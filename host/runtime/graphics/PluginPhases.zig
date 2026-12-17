//! `Wraith.Phases`: work in the phases of the game's loops, each one of a plugin's `Things`.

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

/// A `Named` phase as the `Skry.Queue` for `when`.
fn Queue(comptime when: W.When) type {
    return opaque {
        pub fn post(q: *@This(), work: Tasks.Work) bool {
            const n: *Named = @ptrCast(@alignCast(q));
            _ = Phases.Call.create(n.things, n.is.phase, when, work, true) catch return false;
            return true;
        }

        pub fn poll(_: *@This()) u32 {
            return 0;
        }

        /// It's there as long as its plugin is.
        pub fn drop(_: *@This()) void {}
    };
}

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
        _ = t.phase(T) orelse return .none;
        const n = t.named(T).?;
        return switch (when) {
            inline .before, .on, .after => |w| .from(@as(*Queue(w), @ptrCast(n))),
            _ => .none,
        };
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
