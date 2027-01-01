//! A plugin's `Wraith.History`, with its own kinds of change.

const std = @import("std");
const wraith = @import("wraith");
const os = @import("lib_os");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Component = @import("../scene/Component.zig");
const History = @import("History.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Stored = @import("../scene/Stored.zig");
const Things = @import("../Things.zig");
const ToolThread = @import("../ui/ToolThread.zig");
const Windows = @import("../ui/Windows.zig");
const Type = Stored.Type;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const PluginHistory = @This();

history: *History,
things: *Things,

/// What its code sees, its plugin's.
checked: ?PluginSkry.Checked.Seen = null,

/// Changes not in a step yet, including the scene's.
pending: History.Pending,

/// What was last changed where a component's shown, for its step once the mouse is let go. Under `doing_lock`.
doing: std.ArrayList(u8) = .empty,

doing_lock: os.sync.Mutex = .{},
handles: ByType.ByType(PluginHistory, Handle) = .{},

/// Any types', as all have the same table.
const Changes = W.Changes(Skry.AnyValue, Skry.AnyValue);
const Set = @typeInfo(@TypeOf(Changes.handle)).@"fn".param_types[1].?;

/// The plugin's `Changes` for one kind.
pub const Handle = struct {
    p: *PluginHistory,
    checked: *const PluginSkry.Checked,
    of: Type,
    value: Type,

    /// Under the history's lock.
    handler: ?*Handler = null,

    const table: Changes.Table = .{ .handle = handle, .changed = changed };

    /// The table for ones that failed, with the `PluginHistory` as data.
    const nothing: Changes.Table = .{ .handle = handleNothing, .changed = changedNothing };

    pub fn make(p: *PluginHistory, T: [2]Skry.TypeId, why: *[]const u8) ByType.Error!Handle {
        var types: [2]Type = undefined;
        var seen: PluginSkry.Checked.Seen = undefined;
        for (&types, T) |*to, t| {
            seen, const id = try ByType.typeIn(p.checked, t, why);
            if (!Component.isWhole(seen.unit, id)) return ByType.failed(why, "it contains a pointer, function or object, which can't be copied");
            to.* = .{ .unit = seen.unit, .variant = seen.variant, .type = id };
        }
        return .{ .p = p, .checked = seen.checked, .of = types[0], .value = types[1] };
    }

    fn stored(h: *const Handle, t: Type, x: *const Skry.AnyValue) error{ OutOfMemory, Invalid }!*Stored {
        return Stored.createOf(h.p.history.a, h.checked, false, .at(t.unit, t.variant, t.type, @ptrCast(@constCast(x))));
    }

    fn handle(self: ?*anyopaque, set: Set) callconv(.c) Skry.Owned {
        const h: *Handle = @ptrCast(@alignCast(self));
        return .from(Handler.create(h, set) catch |err| {
            switch (err) {
                error.OutOfMemory => h.p.say("out of memory to undo {s}", .{h.name()}),
                error.Taken => h.p.say("{s} is already handled. Each plugin can handle it once", .{h.name()}),
                error.Closing => {},
            }
            set.drop();
            return .none;
        });
    }

    fn changed(self: ?*anyopaque, one: *const Skry.AnyValue, before: ?*const Skry.AnyValue, after: ?*const Skry.AnyValue) callconv(.c) void {
        const h: *Handle = @ptrCast(@alignCast(self));
        h.note(one, before, after) catch |err| h.p.say("can't undo {s}: {s}", .{ h.name(), if (err == error.OutOfMemory) "out of memory" else "it can't be copied" });
    }

    fn note(h: *Handle, one: *const Skry.AnyValue, before: ?*const Skry.AnyValue, after: ?*const Skry.AnyValue) error{ OutOfMemory, Invalid }!void {
        const which = try h.stored(h.of, one);
        defer which.unref();
        const was = if (before) |x| try h.stored(h.value, x) else null;
        defer if (was) |x| x.unref();
        const now = if (after) |x| try h.stored(h.value, x) else null;
        defer if (now) |x| x.unref();
        const history = h.p.history;
        history.lock.lock();
        defer history.lock.unlock();
        const to = h.handler orelse return;
        return h.p.pending.note(.{ .system = &to.system, .of = .{ .value = which } }, .{ .before = was, .after = now }, false);
    }

    fn name(h: *const Handle) []const u8 {
        return h.of.unit.decl(h.of.unit.resolved(h.of.type).decl).name;
    }

    fn handleNothing(_: ?*anyopaque, set: Set) callconv(.c) Skry.Owned {
        set.drop();
        return .none;
    }

    fn changedNothing(_: ?*anyopaque, _: *const Skry.AnyValue, _: ?*const Skry.AnyValue, _: ?*const Skry.AnyValue) callconv(.c) void {}
};

/// What takes one kind of change back, as its plugin does.
const Handler = struct {
    a: Allocator,
    thing: Things.Thing,
    h: *Handle,
    system: History.System,
    call: Things.Callback(Call),

    const Call = struct {
        set: Set,

        pub fn call(c: Call, args: struct { *const Skry.AnyValue, ?*const Skry.AnyValue, ?*const Skry.AnyValue }) void {
            c.set.table.?.call(c.set.self, args[0], args[1], args[2]);
        }

        pub fn drop(c: Call) void {
            c.set.drop();
        }
    };

    /// Owns `given` once made.
    fn create(h: *Handle, given: Set) error{ OutOfMemory, Closing, Taken }!*Handler {
        const things = h.p.things;
        const history = h.p.history;
        const x = try history.a.create(Handler);
        errdefer history.a.destroy(x);
        x.* = .{
            .a = history.a,
            .thing = .{ .things = things, .end = over, .destroy = destroy },
            .h = h,
            .system = .{ .set = set, .isThere = isThere, .kind = kind, .begin = begin, .end = end },
            .call = .init(things, .{ .set = given }),
        };
        errdefer x.call.forget();
        history.lock.lock();
        defer history.lock.unlock();
        if (h.handler != null) return error.Taken;
        try things.add(&x.thing);
        h.handler = x;
        return x;
    }

    pub fn drop(x: *Handler) void {
        x.thing.drop();
    }

    fn from(s: *History.System) *Handler {
        return @alignCast(@fieldParentPtr("system", s));
    }

    fn over(t: *Things.Thing) void {
        const x = t.as(Handler);
        const p = x.h.p;
        {
            p.history.lock.lock();
            defer p.history.lock.unlock();
            x.h.handler = null;
            p.pending.forget(&x.system, {}, struct {
                fn every(_: void, _: History.Of) bool {
                    return true;
                }
            }.every);
        }
        p.history.leave(&x.system);
        x.call.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Handler);
        x.a.destroy(x);
    }

    fn begin(s: *History.System) void {
        const x = from(s);
        x.thing.ref();
        x.thing.things.begin();
    }

    fn end(s: *History.System) void {
        const x = from(s);
        const things = x.thing.things;
        x.thing.unref();
        things.finish();
    }

    fn set(s: *History.System, which: History.Of, was: ?*Stored, to: ?*Stored) void {
        from(s).call.call(.{ bytes(which.value).?, bytes(was), bytes(to) });
    }

    fn bytes(x: ?*Stored) ?*const Skry.AnyValue {
        return @ptrCast((x orelse return null).value.ptr);
    }

    fn isThere(_: *History.System, _: History.Of) bool {
        return true;
    }

    fn kind(s: *History.System, _: History.Of) []const u8 {
        return from(s).h.name();
    }
};

const Moved = @typeInfo(@TypeOf(W.History.moved)).@"fn".param_types[1].?;

/// Called after each undo and redo.
const Watcher = struct {
    history: *History,
    thing: Things.Thing,
    watch: History.Watch = .{ .tell = tell, .begin = begin, .end = end },
    call: Things.Callback(Call),

    const Call = struct {
        run: Moved,

        pub fn call(c: Call, args: struct { *const W.HistoryStep }) void {
            c.run.call(.{args[0].*});
        }

        pub fn drop(c: Call) void {
            c.run.drop();
        }
    };

    /// Owns `run` once made.
    fn create(p: *PluginHistory, run: Moved) error{ OutOfMemory, Closing }!*Watcher {
        const h = p.history;
        const x = try h.a.create(Watcher);
        errdefer h.a.destroy(x);
        x.* = .{ .history = h, .thing = .{ .things = p.things, .end = over, .destroy = destroy }, .call = .init(p.things, .{ .run = run }) };
        errdefer x.call.forget();
        h.lock.lock();
        defer h.lock.unlock();
        try h.watches.ensureUnusedCapacity(h.a, 1);
        try p.things.add(&x.thing);
        h.watches.appendAssumeCapacity(&x.watch);
        return x;
    }

    pub fn drop(x: *Watcher) void {
        x.thing.drop();
    }

    fn from(w: *History.Watch) *Watcher {
        return @alignCast(@fieldParentPtr("watch", w));
    }

    fn over(t: *Things.Thing) void {
        const x = t.as(Watcher);
        const h = x.history;
        {
            h.lock.lock();
            defer h.lock.unlock();
            _ = h.watches.orderedRemove(std.mem.findScalar(*History.Watch, h.watches.items, &x.watch).?);
        }
        x.call.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Watcher);
        x.history.a.destroy(x);
    }

    fn begin(w: *History.Watch) void {
        const x = from(w);
        x.thing.ref();
        x.thing.things.begin();
    }

    fn end(w: *History.Watch) void {
        const things = from(w).thing.things;
        from(w).thing.unref();
        things.finish();
    }

    fn tell(w: *History.Watch, said: *const W.HistoryStep) void {
        from(w).call.call(.{said});
    }
};

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(p: *PluginHistory) void {
    p.pending.deinit();
    p.doing.deinit(p.history.a);
    p.handles.deinit(p.history.a);
}

/// Something shown was changed, and `settle` makes the step.
pub fn does(p: *PluginHistory, title: []const u8) void {
    p.doing_lock.lock();
    defer p.doing_lock.unlock();
    p.doing.clearRetainingCapacity();
    p.doing.appendSlice(p.history.a, title) catch p.say("out of memory to record {s} for undo", .{title});
}

/// Makes the step for what was changed, once nothing's dragged.
pub fn settle(p: *PluginHistory) void {
    if (!Windows.mouseNow().buttons.left) p.finish();
}

fn finish(p: *PluginHistory) void {
    p.doing_lock.lock();
    defer p.doing_lock.unlock();
    if (p.doing.items.len == 0) return;
    p.step(p.doing.items);
    p.doing.clearRetainingCapacity();
}

pub fn say(p: *PluginHistory, comptime fmt: []const u8, args: anytype) void {
    p.history.log.print(.err, p.things.id, fmt, args);
}

// `Wraith.History`

pub fn of(p: *PluginHistory, Of: Skry.TypeId, V: Skry.TypeId) Changes {
    return if (p.handles.get(p.history.a, p, [2]Skry.TypeId{ Of, V })) |h| .{ .self = h, .table = &Handle.table } else .{ .self = p, .table = &Handle.nothing };
}

pub fn step(p: *PluginHistory, title: []const u8) void {
    p.take(title, false);
}

pub fn join(p: *PluginHistory, title: []const u8) void {
    p.take(title, true);
}

fn take(p: *PluginHistory, title: []const u8, joins: bool) void {
    _ = p.history.step(&p.pending, p.things.id, ToolThread.toolHere(), title, joins) catch p.say("out of memory to record {s} for undo", .{title});
}

pub fn mark(p: *PluginHistory, title: []const u8) void {
    p.history.mark(p.things.id, ToolThread.toolHere(), title) catch p.say("out of memory to mark {s}", .{title});
}

pub fn moved(p: *PluginHistory, run: Moved) Skry.Owned {
    return .from(Watcher.create(p, run) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to listen for undo", .{});
        run.drop();
        return .none;
    });
}

pub fn undoes(p: *PluginHistory) skry.String {
    return p.next(.undo);
}

pub fn redoes(p: *PluginHistory) skry.String {
    return p.next(.redo);
}

fn next(p: *PluginHistory, way: History.Way) skry.String {
    const a = Answers.fresh() catch return .from(null);
    return .from(p.history.next(a, way) catch null);
}

pub fn undo(p: *PluginHistory) void {
    _ = p.history.go(.undo) catch return p.say("out of memory to undo", .{});
}

pub fn redo(p: *PluginHistory) void {
    _ = p.history.go(.redo) catch return p.say("out of memory to redo", .{});
}

pub fn setAside(p: *PluginHistory, but: []const skry.String) void {
    p.finish();
    p.history.setAside(p.things.id, but) catch p.say("out of memory to undo", .{});
}

pub fn restore(p: *PluginHistory) void {
    p.history.restore(p.things.id) catch p.say("out of memory to redo", .{});
}

pub fn forgetAside(p: *PluginHistory) void {
    p.history.forgetAside(p.things.id);
}

pub fn steps(p: *PluginHistory) skry.ConstSlice(W.HistoryStep) {
    const a = Answers.fresh() catch return .empty;
    return .from(p.history.steps(a) catch return .empty);
}

pub fn changes(p: *PluginHistory) u64 {
    p.history.lock.lock();
    defer p.history.lock.unlock();
    return p.history.revision;
}

pub fn goTo(p: *PluginHistory, id: u64) void {
    p.history.goTo(id) catch p.say("out of memory to undo or redo", .{});
}

pub fn differences(p: *PluginHistory, id: u64) skry.ConstSlice(W.HistoryDifference) {
    const a = Answers.fresh() catch return .empty;
    return .from(p.history.differencesOf(a, id) catch return .empty);
}
