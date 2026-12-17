//! `Wraith.Scripts`: runs code in a game's scripts. A session lasts until its script stops or it's dropped.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const copied = @import("lib_memory").copied;
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("game/Answers.zig");
const Plugins = @import("Plugins.zig");
const Script = @import("Script.zig");
const ScriptFile = @import("ScriptFile.zig");
const Tasks = @import("Tasks.zig");
const Things = @import("Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const atomic = os.atomic;
const Error = W.ScriptError.Error;

const gpa = usage.heap.named("sessions");

/// What a plugin's handed.
pub const Api = struct {
    things: *Things,

    /// Null in a test of one plugin.
    plugins: ?*Plugins,

    pub fn languages(x: *Api) skry.Slice(W.ScriptLanguage) {
        const p = x.plugins orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(p.languages(a) catch return .empty);
    }

    pub fn list(x: *Api) skry.Slice(W.ScriptInfo) {
        const p = x.plugins orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(p.listScripts(a) catch return .empty);
    }

    pub fn open(x: *Api, language: skry.String) W.ScriptSession {
        const p = x.plugins orelse return .none;
        return x.make(p, Plugins.openConsole, language.slice());
    }

    pub fn attach(x: *Api, id: skry.String) W.ScriptSession {
        const p = x.plugins orelse return .none;
        return x.make(p, Plugins.attach, id.slice());
    }

    pub fn end(x: *Api, id: skry.String) bool {
        const p = x.plugins orelse return false;
        return p.endScript(id.slice());
    }

    pub fn interrupt(x: *Api, id: skry.String) void {
        const p = x.plugins orelse return;
        p.interruptScript(id.slice());
    }

    pub fn run(x: *Api, path: skry.String) void {
        const p = x.plugins orelse return;
        if (isProjects(path)) p.files.run(path.slice()) catch {};
    }

    pub fn stop(x: *Api, path: skry.String) void {
        const p = x.plugins orelse return;
        if (isProjects(path)) p.files.stop(path.slice());
    }

    /// A plugin's start and stop with it.
    fn isProjects(path: skry.String) bool {
        return ScriptFile.Place.of(path.slice()).isProject();
    }

    pub fn files(x: *Api) skry.ConstSlice(W.ScriptFile) {
        const p = x.plugins orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(p.files.list(a) catch return .empty);
    }

    pub fn runnable(x: *Api) skry.ConstSlice(skry.String) {
        const p = x.plugins orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(p.files.listRunnable(a) catch return .empty);
    }

    pub fn changes(x: *Api) u32 {
        const p = x.plugins orelse return 0;
        return p.files.changed.load(.acquire);
    }

    /// Attaches a new session to the script called `name`.
    fn make(x: *Api, p: *Plugins, comptime join: anytype, name: []const u8) W.ScriptSession {
        const s = gpa.create(Session) catch return .none;
        s.* = .{ .thing = .{ .things = x.things, .end = Session.ended, .destroy = Session.destroy }, .plugins = p, .fibers = x.things.tasks.fibers };
        x.things.add(&s.thing) catch {
            s.thing.unref();
            return .none;
        };
        const joined = join(p, s, name) catch false;
        if (joined) return .from(s);
        s.thing.drop();
        return .none;
    }
};

/// A script's sessions.
pub const Attached = struct {
    lock: os.sync.Mutex = .{},
    all: std.DoublyLinkedList = .{},
    closed: bool = false,

    /// Code they're running now.
    running: atomic.Value(u32) = .init(0),

    /// For closing: each one ends, and so does its code here. On a thread that can block.
    pub fn close(x: *Attached) void {
        while (true) {
            const s: *Session = blk: {
                x.lock.lock();
                defer x.lock.unlock();
                x.closed = true;
                break :blk @fieldParentPtr("node", x.all.popFirst() orelse return);
            };
            s.part();
            s.thing.unref();
        }
    }

    /// False once it's unloading.
    fn add(x: *Attached, s: *Session) bool {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.closed) return false;
        s.thing.ref();
        x.all.append(&s.node);
        return true;
    }

    /// Stops everything they're running.
    pub fn interrupt(x: *Attached) void {
        x.lock.lock();
        defer x.lock.unlock();
        var it = x.all.first;
        while (it) |n| : (it = n.next) @as(*Session, @fieldParentPtr("node", n)).interrupt();
    }

    fn remove(x: *Attached, s: *Session) void {
        {
            x.lock.lock();
            defer x.lock.unlock();
            // Whoever took it out of the list has the rest to do
            if (x.closed) return;
            x.all.remove(&s.node);
        }
        s.thing.unref();
    }
};

pub const Session = struct {
    /// Its holder's, its script's while it's on it, its console's, and each thing it's asked's.
    thing: Things.Thing,
    plugins: *Plugins,
    fibers: *Fibers,

    /// Its script's, once it's joined.
    id_: []const u8 = "",

    /// For the rest. Never held as it calls the script.
    lock: os.sync.Mutex = .{},

    /// A `Stage`, changed with the lock held. A futex for waiting on the start.
    stage: atomic.Value(u32) = .init(@backingInt(Stage.starting)),

    /// While it's on one.
    script: ?*Script = null,
    repl: W.ScriptRepl = .none,

    /// Whoever's in its script. A futex for `part`.
    inside: atomic.Value(u32) = .init(0),

    /// Its holder's done with it.
    dropped: bool = false,

    /// Why it ended, if there's a reason.
    problem: []const u8 = "",
    asked: std.DoublyLinkedList = .{},

    /// Among its script's.
    node: std.DoublyLinkedList.Node = .{},

    const Stage = enum(u32) { starting, on, over };

    fn at(s: *const Session) Stage {
        return @fromBackingInt(s.stage.load(.acquire));
    }

    fn of(t: *Things.Thing) *Session {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn destroy(t: *Things.Thing) void {
        const s = of(t);
        gpa.free(s.id_);
        gpa.free(s.problem);
        gpa.destroy(s);
    }

    /// Its holder's dropped it, or is unloading.
    fn ended(t: *Things.Thing) void {
        const s = of(t);
        s.plugins.consoles.end(s);
        const on = s.enter() != null;
        {
            s.lock.lock();
            defer s.lock.unlock();
            s.dropped = true;
            s.stopAsked();
        }
        if (on) s.leave() else s.over("");
    }

    // Its script, for `Plugins`

    pub fn named(s: *Session, id_: []const u8) error{OutOfMemory}!void {
        s.id_ = try gpa.dupe(u8, id_);
    }

    /// Its script's started.
    pub fn join(s: *Session, x: *Script) bool {
        if (!x.sessions.add(s)) return false;
        {
            s.lock.lock();
            defer s.lock.unlock();
            s.script = x;
            s.inside.store(1, .monotonic);
            s.move(.on);
        }
        // It could have been dropped by now
        s.leave();
        return true;
    }

    /// Ends it, with `why` unless empty.
    pub fn over(s: *Session, why: []const u8) void {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.problem.len == 0 and why.len > 0) s.problem = gpa.dupe(u8, why) catch "";
        s.move(.over);
    }

    /// Under the lock.
    fn move(s: *Session, to: Stage) void {
        if (s.at() == .over) return;
        s.stage.store(@backingInt(to), .release);
        s.fibers.futexWake(&s.stage.raw, std.math.maxInt(u32));
    }

    /// Its script's unloading, so it's out of it once this returns.
    fn part(s: *Session) void {
        {
            s.lock.lock();
            defer s.lock.unlock();
            s.move(.over);
            s.stopAsked();
        }
        while (true) {
            s.lock.lock();
            const n = s.inside.load(.monotonic);
            s.lock.unlock();
            if (n == 0) return;
            s.fibers.futexWait(&s.inside.raw, n, false, null) catch unreachable;
        }
    }

    /// Its script, valid until `leave`. Null if it has none.
    fn enter(s: *Session) ?*Script {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.at() != .on or s.dropped) return null;
        _ = s.inside.fetchAdd(1, .monotonic);
        return s.script.?;
    }

    /// The last to leave a dropped session releases the script.
    fn leave(s: *Session) void {
        const fibers = s.fibers;
        const word = &s.inside.raw;
        {
            s.lock.lock();
            defer s.lock.unlock();
            const is_last = s.inside.load(.monotonic) == 1;
            if (!is_last or !s.dropped or s.at() != .on) {
                _ = s.inside.fetchSub(1, .monotonic);
                // It can go once the lock's free, and the wake only uses its address
                if (is_last) fibers.futexWake(word, std.math.maxInt(u32));
                return;
            }
            s.move(.over);
        }
        // It may wait for the script's code. If the script is unloading, the engine handles it
        if (s.repl.table == null or !s.script.?.lifetime.tasks.serve(s, letGo)) s.out();
    }

    fn letGo(s: *Session) void {
        s.script.?.lifetime.tasks.runHere(s.repl, W.ScriptRepl.drop);
        s.out();
    }

    fn out(s: *Session) void {
        s.thing.ref();
        defer s.thing.unref();
        s.script.?.sessions.remove(s);
        s.lock.lock();
        defer s.lock.unlock();
        s.repl = .none;
        s.inside.store(0, .monotonic);
        s.fibers.futexWake(&s.inside.raw, std.math.maxInt(u32));
    }

    /// The session's runner in the script, made once. Call after `enter`.
    fn replOf(s: *Session, x: *Script) W.ScriptRepl {
        {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.repl.table != null) return s.repl;
        }
        const made = x.repl();
        s.lock.lock();
        if (s.repl.table == null) s.repl = made;
        const repl = s.repl;
        s.lock.unlock();
        // Another was just ahead
        if (made.table != null and made.self != repl.self) made.drop();
        return repl;
    }

    /// Under the lock.
    fn stopAsked(s: *Session) void {
        var it = s.asked.first;
        while (it) |n| : (it = n.next) @as(*Asked, @alignCast(@fieldParentPtr("node", n))).stop.ask(s.fibers);
    }

    // `Wraith.ScriptSession`

    pub fn id(s: *Session) skry.String {
        return .from(s.id_);
    }

    pub fn isOver(s: *Session) bool {
        return s.at() == .over;
    }

    pub fn interrupt(s: *Session) void {
        s.lock.lock();
        defer s.lock.unlock();
        s.stopAsked();
    }

    pub fn isComplete(s: *Session, code: skry.String) bool {
        const x = s.enter() orelse return true;
        defer s.leave();
        const repl = s.replOf(x);
        return repl.table == null or repl.isComplete(code);
    }

    pub fn forget(s: *Session) void {
        const x = s.enter() orelse return;
        // It may wait for what the script runs
        if (!x.lifetime.tasks.serve(s, forgetIn)) s.leave();
    }

    fn forgetIn(s: *Session) void {
        defer s.leave();
        s.lock.lock();
        const repl = s.repl;
        s.lock.unlock();
        if (repl.table != null) repl.forget();
    }

    pub fn run(s: *Session, code: skry.String) Ask(W.ScriptRan).Promise {
        return Ask(W.ScriptRan).start(s, .{ .run = code.slice() });
    }

    pub fn expand(s: *Session, value: u64) Ask(skry.Slice(W.ScriptValue)).Promise {
        return Ask(skry.Slice(W.ScriptValue)).start(s, .{ .expand = value });
    }

    pub fn suggest(s: *Session, word: skry.String) Ask(skry.Slice(skry.String)).Promise {
        return Ask(skry.Slice(skry.String)).start(s, .{ .suggest = word.slice() });
    }

    pub fn drop(s: *Session) void {
        s.thing.drop();
    }
};

const What = union(enum) {
    run: []const u8,
    expand: u64,
    suggest: []const u8,
};

/// Something a session's been asked.
const Asked = struct {
    session: *Session,
    what: What,

    /// The request's text, and any error.
    arena: std.heap.ArenaAllocator,
    stop: Fibers.Stop = .{},
    node: std.DoublyLinkedList.Node = .{},

    /// Held by its task and its promise, which calls it when it's cancelled.
    refs: atomic.Value(u32) = .init(2),
    destroy: *const fn (x: *Asked) void,

    fn unref(x: *Asked) void {
        if (x.refs.fetchSub(1, .acq_rel) > 1) return;
        x.arena.deinit();
        x.session.thing.unref();
        x.destroy(x);
    }

    fn cancelled(x: *Asked) void {
        x.stop.ask(x.session.fibers);
    }
};

fn Ask(comptime T: type) type {
    return struct {
        const ask = switch (T) {
            W.ScriptRan => struct {
                fn run(repl: W.ScriptRepl, what: What) Promise {
                    return repl.run(.from(what.run));
                }
            }.run,
            skry.Slice(W.ScriptValue) => struct {
                fn run(repl: W.ScriptRepl, what: What) Promise {
                    return repl.expand(what.expand);
                }
            }.run,
            else => struct {
                fn run(repl: W.ScriptRepl, what: What) Promise {
                    return repl.suggest(.from(what.suggest));
                }
            }.run,
        };

        asked: Asked,
        resolver: rt.Resolver,

        const X = @This();
        const R = skry.Result(W.ScriptError, T);
        const Promise = Skry.Promise(R);

        fn start(s: *Session, what: What) Promise {
            const tasks = s.thing.things.tasks;
            const pair = rt.make(tasks.runtime, Promise) catch return .none;
            pair.resolver.carry_on(tasks.queue());
            const x = make(s, what, pair.resolver) catch {
                pair.resolver.fail(.internal);
                return pair.promise;
            };
            pair.resolver.on_cancel(.owned(&x.asked, Asked.cancelled, Asked.unref));
            if (!tasks.serve(x, answer)) {
                x.finish();
                pair.resolver.fail(.gone);
                x.asked.unref();
            }
            return pair.promise;
        }

        fn make(s: *Session, what: What, resolver: rt.Resolver) error{OutOfMemory}!*X {
            const x = try gpa.create(X);
            errdefer gpa.destroy(x);
            x.* = .{ .asked = .{ .session = s, .what = what, .arena = .init(gpa), .destroy = destroy }, .resolver = resolver };
            const a = x.asked.arena.allocator();
            switch (x.asked.what) {
                .expand => {},
                // Only valid until it starts, so copy it
                inline else => |*text| text.* = try a.dupe(u8, text.*),
            }
            s.thing.ref();
            s.lock.lock();
            defer s.lock.unlock();
            s.asked.append(&x.asked.node);
            return x;
        }

        fn destroy(x: *Asked) void {
            gpa.destroy(@as(*X, @alignCast(@fieldParentPtr("asked", x))));
        }

        fn finish(x: *X) void {
            const s = x.asked.session;
            s.lock.lock();
            defer s.lock.unlock();
            s.asked.remove(&x.asked.node);
        }

        /// A task of its asker's.
        fn answer(x: *X) void {
            const s = x.asked.session;
            x.asked.stop.enter(s.fibers);
            const result = x.look();
            x.asked.stop.leave();
            x.finish();
            rt.resolve(x.resolver, R.from(result));
            x.asked.unref();
        }

        fn look(x: *X) Error!T {
            const s = x.asked.session;
            const runtime = s.thing.things.tasks.runtime;
            while (s.at() == .starting) s.fibers.futexWait(&s.stage.raw, @backingInt(Session.Stage.starting), true, null) catch break;
            const script = s.enter() orelse return rt.explain(runtime, error.Stopped, "{s}", .{x.whyStopped()});
            defer s.leave();
            const repl = s.replOf(script);
            if (repl.table == null) return rt.explain(runtime, error.Failed, "out of memory", .{});
            // It's the script's time from here
            script.lifetime.tasks.meter();
            const counts = x.asked.what == .run;
            if (counts) _ = script.sessions.running.fetchAdd(1, .monotonic);
            defer if (counts) {
                _ = script.sessions.running.fetchSub(1, .monotonic);
            };
            var c: Calling = .{ .x = x, .repl = repl, .script = script };
            script.lifetime.tasks.runHere(&c, Calling.run);
            const why = c.why;
            return c.result catch |err| switch (err) {
                // It may have been the script's stopping that ended it
                error.Failed => if (s.isOver()) rt.explain(runtime, error.Stopped, "{s}", .{x.whyStopped()}) else rt.explain(runtime, error.Failed, "{s}", .{why}),
                else => |e| rt.explain(runtime, e, "{s}", .{why}),
            };
        }

        fn whyStopped(x: *X) []const u8 {
            const s = x.asked.session;
            if (s.at() == .starting) return "interrupted before it started";
            s.lock.lock();
            defer s.lock.unlock();
            return if (s.problem.len > 0) s.problem else "it's stopped";
        }

        const Calling = struct {
            x: *X,
            repl: W.ScriptRepl,
            script: *Script,
            result: Error!T = error.Failed,
            why: []const u8 = "it ended without a result",

            fn run(c: *Calling) void {
                // Its results are in the script's heap, which can be freed after leaving
                defer Tasks.letGo();
                c.result = c.take() catch |err| switch (err) {
                    error.Stopped, error.Forgotten, error.Failed => |e| e,
                    error.OutOfMemory => blk: {
                        c.why = "out of memory";
                        break :blk error.Failed;
                    },
                    // Its promise has no result, as it didn't wait for its code to end
                    error.Canceled => if (T == W.ScriptRan) .{ .raised = .from("interrupted") } else error.Failed,
                    else => error.Failed,
                };
            }

            fn take(c: *Calling) !T {
                const x = c.x;
                const given = try rt.await(x.asked.session.fibers.io(), ask(c.repl, x.asked.what));
                const got = given.get() catch |err| {
                    c.why = try x.asked.arena.allocator().dupe(u8, rt.explanation(c.script.lifetime.plugin.runtime, err));
                    return err;
                };
                var out = try copied(rt.holding(&x.resolver), got);
                if (T == W.ScriptRan and out.raised.optional() != null and x.asked.stop.isAsked()) out.raised = .from("interrupted");
                return out;
            }
        };
    };
}
