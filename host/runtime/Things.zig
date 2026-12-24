//! A plugin's hold on frames, sound, input, our windows and the bar. Unloading ends it.

const std = @import("std");
const os = @import("lib_os");
const debug = @import("host_debug");
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;
const About = @import("About.zig");
const Display = @import("Display.zig");
const Tasks = @import("Tasks.zig");
const Gate = @import("Gate.zig");
const Providers = @import("Providers.zig");
const PluginSettings = @import("settings/PluginSettings.zig");
const PluginPhases = @import("graphics/PluginPhases.zig");

const Things = @This();

display: *Display,

/// Its plugin, by its id.
id: []const u8,

/// The plugin its code belongs to, and its title. `id` if empty.
plugin: []const u8 = "",

title: []const u8 = "",

tasks: *Tasks,

/// Those of every plugin its own depends on, direct or not.
depends: []const *const Things = &.{},

/// Null in tests.
about: ?*About = null,

/// Its API, for things we make with it.
api: W.Api = .none,

/// Its settings, as its bindings can use keys from them.
settings: *PluginSettings,

/// The phases and loops its code names.
phases: PluginPhases.State = .{},

/// For the lists and `closing`.
lock: os.sync.Mutex = .{},

all: std.DoublyLinkedList = .{},

/// Ended ones, kept until none of the plugin's code runs, as it can still drop them.
ended: std.DoublyLinkedList = .{},

closing: bool = false,

/// Callbacks not finished with, and drops under way. A futex for `close`.
working: os.atomic.Value(u32) = .init(0),

/// Something it's handed, ended as it drops it or unloads.
pub const Thing = struct {
    things: *Things,

    /// Called once, with no lock held.
    end: *const fn (t: *Thing) void,

    destroy: *const fn (t: *Thing) void,

    /// Its holder's, and whatever lists it.
    refs: os.atomic.Value(u32) = .init(1),

    node: std.DoublyLinkedList.Node = .{},
    over: bool = false,

    /// What its plugin provides with it, till it ends.
    provides: ?*Providers.Item = null,

    /// The one it's the `thing` of.
    pub fn as(t: *Thing, comptime T: type) *T {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    pub fn ref(t: *Thing) void {
        _ = t.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(t: *Thing) void {
        if (t.refs.fetchSub(1, .acq_rel) == 1) t.destroy(t);
    }

    /// Its holder's done with it.
    pub fn drop(t: *Thing) void {
        const s = t.things;
        s.lock.lock();
        const over = t.over;
        (if (over) &s.ended else &s.all).remove(&t.node);
        t.over = true;
        // `close` waits for it
        if (!over) s.begin();
        const provided = s.withdraw(t);
        s.lock.unlock();
        if (provided) s.display.providers.moved();
        if (!over) t.end(t);
        t.unref();
        if (!over) s.finish();
    }

    /// Ends it while its holder still has it. The caller needs a reference.
    pub fn expire(t: *Thing) void {
        const s = t.things;
        const provided = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            if (t.over) return;
            t.over = true;
            s.all.remove(&t.node);
            s.ended.append(&t.node);
            break :blk s.withdraw(t);
        };
        if (provided) s.display.providers.moved();
        t.end(t);
    }
};

/// Where its next goes in `list`, which has the newest last. One that depends on its plugin stays newer.
pub fn placeIn(s: *const Things, list: anytype) usize {
    return for (list, 0..) |x, i| {
        if (std.mem.findScalar(*const Things, x.thing.things.depends, s) != null) break i;
    } else list.len;
}

/// Tracks `t` until it's dropped. The newest ends first.
pub fn add(s: *Things, t: *Thing) error{Closing}!void {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.closing) return error.Closing;
    s.all.append(&t.node);
}

/// As `add`, and lists `what` as provided till `t` ends.
pub fn addProviding(s: *Things, t: *Thing, what: Providers.What) error{ OutOfMemory, Closing }!void {
    const p = &s.display.providers;
    const x = try p.make(s, what) orelse return s.add(t);
    {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.closing) {
            p.free(x);
            return error.Closing;
        }
        s.all.append(&t.node);
        t.provides = x;
        x.thing = t;
        p.put(x);
    }
    p.moved();
}

/// Whether it provided anything, which it doesn't now. Under the lock.
fn withdraw(s: *Things, t: *Thing) bool {
    s.display.providers.remove(t.provides orelse return false);
    t.provides = null;
    return true;
}

/// Tracks `t`, which is ended by its owner, before this if the plugin unloads.
pub fn addUnder(s: *Things, t: *Thing) error{Closing}!void {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.closing) return error.Closing;
    s.all.prepend(&t.node);
}

/// Keeps `t`, only lent to its holder: dropping it doesn't end it, as its owner does.
pub fn lend(s: *Things, t: *Thing) void {
    s.lock.lock();
    defer s.lock.unlock();
    t.over = true;
    s.ended.append(&t.node);
}

/// Whether the plugin is unloading, so nothing can be added.
pub fn isClosing(s: *Things) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return s.closing;
}

/// Starts something that `close` waits for, until `finish`.
pub fn begin(s: *Things) void {
    _ = s.working.fetchAdd(1, .monotonic);
}

pub fn finish(s: *Things) void {
    // It can go once this is 0, and the wake only uses its address
    const fibers = s.tasks.fibers;
    const word = &s.working.raw;
    if (s.working.fetchSub(1, .acq_rel) == 1) fibers.futexWake(word, std.math.maxInt(u32));
}

/// Ends everything, waits for running calls and refuses new ones. Only on a thread that can block.
pub fn close(s: *Things) void {
    while (s.take()) |t| {
        t.end(t);
        t.unref();
    }
    debug.debugger.leave(s);
    s.display.graphics.detachAll(s);
    s.display.overlay.leave(s);
    s.display.drawers.leave(s);
    s.display.audio.leave(s);
    while (true) {
        const n = s.working.load(.acquire);
        if (n == 0) break;
        s.tasks.fibers.futexWait(&s.working.raw, n, false, null) catch unreachable;
    }
}

/// One that hasn't ended, with a reference, as its holder can drop it any time.
fn take(s: *Things) ?*Thing {
    var provided = false;
    defer if (provided) s.display.providers.moved();
    s.lock.lock();
    defer s.lock.unlock();
    s.closing = true;
    const n = s.all.pop() orelse return null;
    const t: *Thing = @fieldParentPtr("node", n);
    t.over = true;
    s.ended.append(n);
    t.ref();
    provided = s.withdraw(t);
    return t;
}

/// Frees the rest, once nothing of the plugin's runs.
pub fn deinit(s: *Things) void {
    while (s.ended.popFirst()) |n| @as(*Thing, @fieldParentPtr("node", n)).unref();
    s.phases.deinit(s);
}

pub fn say(s: *const Things, comptime fmt: []const u8, args: anytype) void {
    s.settings.say(fmt, args);
}

/// A plugin's function or object we call. Ending it waits out running calls.
pub fn Callback(comptime F: type) type {
    return struct {
        const Self = @This();

        things: *Things,
        func: F,
        gate: Gate = .{},

        /// `end` finishes it, or `forget` if it never started.
        pub fn init(things: *Things, func: F) Self {
            things.begin();
            return .{ .things = things, .func = func };
        }

        /// It's the caller's again.
        pub fn forget(c: *Self) void {
            c.things.finish();
        }

        pub fn isOver(c: *const Self) bool {
            return c.gate.isClosed();
        }

        /// Whether this task or thread is in a call to it.
        pub fn isInside(c: *const Self) bool {
            return c.gate.isInside(c.things.tasks.fibers);
        }

        /// Whether it may be called. `leave` after each true, the last to touch it.
        pub fn enter(c: *Self) bool {
            return c.gate.enter();
        }

        pub fn leave(c: *Self) void {
            c.gate.leave(c.things.tasks.fibers, c, done);
        }

        /// Stops new calls and waits out running ones, but those this task or thread is inside.
        pub fn end(c: *Self) void {
            c.gate.close(c.things.tasks.fibers, c, done);
        }

        fn Result(comptime method: []const u8) type {
            return @typeInfo(@TypeOf(@field(F, method))).@"fn".return_type.?;
        }

        /// Calls it, once entered.
        pub fn invoke(c: *Self, args: anytype) Result("call") {
            return c.invokeMethod("call", .{args});
        }

        /// Calls its `method`, once entered, so ending it from inside doesn't wait for itself.
        pub fn invokeMethod(c: *Self, comptime method: []const u8, args: anytype) Result(method) {
            const fibers = c.things.tasks.fibers;
            var in: Gate.Inside = undefined;
            in.begin(fibers, &c.gate);
            defer in.end(fibers);
            return @call(.auto, @field(F, method), .{c.func} ++ args);
        }

        /// Nothing of the plugin's is touched after. One with no `drop` stays its plugin's.
        fn done(c: *Self) void {
            const things = c.things;
            if (@hasDecl(F, "drop")) c.func.drop();
            things.finish();
        }

        /// Calls it as the plugin's own code, unless it's over. The caller keeps `c`.
        pub fn call(c: *Self, args: anytype) void {
            if (!c.enter()) return;
            const C = struct { callback: *Self, args: @TypeOf(args) };
            c.things.tasks.runInGame(C{ .callback = c, .args = args }, struct {
                fn run(x: C) void {
                    x.callback.invoke(x.args);
                    x.callback.leave();
                }
            }.run);
        }
    };
}

/// What plugins hear changes with, each in its plugin's task, one at a time. Quick changes are merged. Drops `F`, called with `.{}`, once over.
pub fn Watches(comptime F: type) type {
    return struct {
        const Self = @This();

        /// What has these, if it can be freed. It lasts as long as they do.
        of: ?*Thing = null,

        lock: os.sync.Mutex = .{},
        all: std.ArrayList(*Watch) = .empty,

        const Watch = struct {
            thing: Thing,
            of: *Self,
            a: std.mem.Allocator,
            heard: Callback(F),

            // Under the lock
            again: bool = false,
            telling: bool = false,

            pub fn drop(w: *Watch) void {
                w.thing.drop();
            }

            fn run(w: *Watch) void {
                defer w.thing.unref();
                while (w.next()) w.heard.call(.{});
            }

            fn next(w: *Watch) bool {
                w.of.lock.lock();
                defer w.of.lock.unlock();
                w.telling = w.again;
                w.again = false;
                return w.telling;
            }

            fn end(t: *Thing) void {
                const w = t.as(Watch);
                {
                    w.of.lock.lock();
                    defer w.of.lock.unlock();
                    _ = w.of.all.orderedRemove(std.mem.findScalar(*Watch, w.of.all.items, w).?);
                }
                w.heard.end();
                t.unref();
            }

            fn destroy(t: *Thing) void {
                const w = t.as(Watch);
                const of = w.of.of;
                w.a.destroy(w);
                if (of) |x| x.unref();
            }
        };

        /// Once none's left.
        pub fn deinit(x: *Self, a: std.mem.Allocator) void {
            std.debug.assert(x.all.items.len == 0);
            x.all.deinit(a);
        }

        /// Owns `heard` once made. Always with the same `a`.
        pub fn add(x: *Self, a: std.mem.Allocator, things: *Things, heard: F) error{ OutOfMemory, Closing }!Skry.Owned {
            const w = try a.create(Watch);
            errdefer a.destroy(w);
            // Its holder's reference, and the list's
            w.* = .{ .thing = .{ .things = things, .end = Watch.end, .destroy = Watch.destroy, .refs = .init(2) }, .of = x, .a = a, .heard = .init(things, heard) };
            errdefer w.heard.forget();
            x.lock.lock();
            defer x.lock.unlock();
            try x.all.ensureUnusedCapacity(a, 1);
            try things.add(&w.thing);
            x.all.appendAssumeCapacity(w);
            if (x.of) |t| t.ref();
            return .from(w);
        }

        /// Tells those that `hears` says do, with `context`. Never waits for them.
        pub fn tell(x: *Self, context: anytype, comptime hears: fn (@TypeOf(context), *const F) bool) void {
            x.lock.lock();
            defer x.lock.unlock();
            for (x.all.items) |w| if (hears(context, &w.heard.func)) {
                w.again = true;
                if (w.telling) continue;
                w.thing.ref();
                w.telling = w.thing.things.tasks.serve(w, Watch.run);
                if (!w.telling) w.thing.unref();
            };
        }
    };
}

/// For `Watches.tell`, all of them.
pub fn anyWatch(_: void, _: *const Tasks.Work) bool {
    return true;
}

/// A value several plugins can set, where the newest wins until dropped. `apply` gets changes, or null for none.
pub fn Newest(comptime T: type, comptime apply: fn (?T) void) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,
        lock: os.sync.Mutex = .{},
        all: std.ArrayList(*Said) = .empty,

        pub const Said = struct {
            thing: Thing,
            list: *Self,
            value: T,

            pub fn drop(s: *Said) void {
                s.thing.drop();
            }

            pub fn isNewest(s: *Said) bool {
                s.list.lock.lock();
                defer s.list.lock.unlock();
                return s.list.all.getLastOrNull() == s;
            }

            fn end(t: *Thing) void {
                const s = t.as(Said);
                const n = s.list;
                n.lock.lock();
                defer n.lock.unlock();
                _ = n.all.orderedRemove(std.mem.indexOfScalar(*Said, n.all.items, s).?);
                apply(n.last());
            }

            fn destroy(t: *Thing) void {
                const s = t.as(Said);
                s.list.a.destroy(s);
            }
        };

        pub fn deinit(n: *Self) void {
            n.all.deinit(n.a);
        }

        pub fn get(n: *Self) ?T {
            n.lock.lock();
            defer n.lock.unlock();
            return n.last();
        }

        /// The one that's `better` than the rest.
        pub fn best(n: *Self, comptime better: fn (T, T) bool) ?T {
            n.lock.lock();
            defer n.lock.unlock();
            var found = n.last() orelse return null;
            for (n.all.items) |s| if (better(s.value, found)) {
                found = s.value;
            };
            return found;
        }

        /// The newest that `fits` says does, with `context`.
        pub fn find(n: *Self, context: anytype, comptime fits: fn (@TypeOf(context), T) bool) ?T {
            n.lock.lock();
            defer n.lock.unlock();
            var i = n.all.items.len;
            while (i > 0) {
                i -= 1;
                if (fits(context, n.all.items[i].value)) return n.all.items[i].value;
            }
            return null;
        }

        fn last(n: *const Self) ?T {
            return if (n.all.getLastOrNull()) |x| x.value else null;
        }

        pub fn say(n: *Self, things: *Things, value: T) error{ OutOfMemory, Closing }!*Said {
            const s = try n.a.create(Said);
            errdefer n.a.destroy(s);
            s.* = .{ .thing = .{ .things = things, .end = Said.end, .destroy = Said.destroy }, .list = n, .value = value };
            n.lock.lock();
            defer n.lock.unlock();
            try n.all.ensureUnusedCapacity(n.a, 1);
            try things.add(&s.thing);
            n.all.appendAssumeCapacity(s);
            apply(value);
            return s;
        }
    };
}
