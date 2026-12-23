//! Every `Wraith.Loop` and `Wraith.Phase`, and the callbacks in them. `Graphics` and plugins say when some happen, and the rest go around those.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const Pool = @import("lib_memory").Pool;
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const skry_rt = @import("skry_rt");
const wraith = @import("wraith");
const Field = @import("../settings/Field.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Unit = lang.Unit;
const W = wraith.Wraith;
const skry = wraith.skry;

const Phases = @This();

const log = std.log.scoped(.phases);

a: std.mem.Allocator,
fibers: *Fibers,

/// Calls, reused, as work's posted each frame.
calls: Pool(Call),

/// For the lists, and all of `Loop` and `Phase` that isn't atomic. Nothing's called with it held.
lock: os.sync.Mutex = .{},

/// In the order they were declared. Never freed until `deinit`.
loops: std.ArrayList(*Loop) = .empty,

all: std.ArrayList(*Phase) = .empty,

/// Frame and update counts since Wraith started. The next runtime continues from them.
frames: os.atomic.Value(u64) = .init(0),

ticks: os.atomic.Value(u64) = .init(0),

/// Phases Wraith runs itself. Null until its API is declared.
draw_ui: ?*Phase = null,

present: ?*Phase = null,

/// A `Wraith.Loop`.
pub const Loop = struct {
    /// In full.
    name: []const u8,

    help: []const u8 = "",

    /// How many libraries that are there declare it.
    declared: u32 = 0,

    /// Where its phases that don't say go.
    place: ?Place(Loop) = null,

    /// The first that can run, which starts each round.
    first: ?*Phase = null,

    /// This runtime's round, from 1. 0 until the first starts.
    round: u64 = 0,

    /// The next is starting, with what comes before it.
    starting: bool = false,

    /// The last round whose phases have all finished.
    finished: u64 = 0,

    /// When its round started, in `os.time.nanos`.
    since: u64 = 0,

    /// How many phases have started in its round.
    started: u32 = 0,

    /// Its rounds, `here` for all but Wraith's.
    rounds: *os.atomic.Value(u64),

    here: os.atomic.Value(u64) = .init(0),

    /// The last thread it ran on. 0 until its first phase.
    thread: os.atomic.Value(u32) = .init(0),

    pub fn isHere(l: *const Loop) bool {
        return l.thread.load(.acquire) == os.thread.currentId();
    }
};

/// A `Wraith.Phase`.
pub const Phase = struct {
    /// In full.
    name: []const u8,

    help: []const u8 = "",
    loop: *Loop,
    declared: u32 = 0,
    place: ?Place(Phase) = null,

    /// Without a provider, it lasts until right before this one.
    until: ?*Phase = null,

    /// Wraith's to say, so no plugin's.
    is_ours: bool,

    /// `beforePresent` and `afterPresent` run it.
    is_run: bool,

    /// Who provides it, newest last.
    providers: std.ArrayList(*Provided) = .empty,

    /// The last of `providers`.
    provider: os.atomic.Value(?*Provided) = .init(null),

    /// Something runs it.
    lives: bool = false,

    /// The last round it ran in, or should have.
    ran: u64 = std.math.maxInt(u64),

    runs: u64 = 0,

    /// It has started and isn't over.
    open: bool = false,

    /// When it last started, how long after its round began, and how long it took, in nanoseconds.
    since: u64 = 0,

    at: u64 = 0,
    took: u64 = 0,

    /// Which it was in its last round, by when they started.
    order: u32 = 0,

    /// Wraith's own, before anything else is run for it.
    opens: ?Hook = null,

    /// By `Wraith.When`.
    moments: [3]Moment,

    pub fn moment(e: *Phase, when: W.When) ?*Moment {
        const i = @backingInt(when);
        return if (i < 0 or i >= e.moments.len) null else &e.moments[@intCast(i)];
    }

    /// Its place is there to run at.
    fn hasPlace(e: *const Phase) bool {
        if (e.place) |x| return x.of.lives;
        const x = e.loop.place orelse return false;
        return x.of.first != null;
    }

    /// Without a provider, whether it runs where its attribute says.
    fn follows(e: *const Phase) bool {
        return e.lives and !e.is_run and e.providers.items.len == 0;
    }

    /// Whether it lasts until `until` after it starts.
    fn lasts(e: *const Phase) bool {
        return !e.is_run and if (e.until) |x| x.lives else false;
    }
};

/// The calls at one point in a phase.
pub const Moment = struct {
    /// Wraith's own, before everything here and after it.
    starts: ?Hook = null,

    ends: ?Hook = null,

    /// The scene's edits that come off here, then those that go on, before all else.
    off: os.atomic.Value(?*Edits) = .init(null),

    on: os.atomic.Value(?*Edits) = .init(null),

    /// Reads the scene, right after those.
    reads: os.atomic.Value(?*const Hook) = .init(null),

    /// Run once each, before `callbacks`.
    posted: std.ArrayList(*Call) = .empty,

    callbacks: std.ArrayList(*Call) = .empty,

    /// The calls of a run, reused. Owned by whoever is `running`.
    these: std.ArrayList(*Call) = .empty,

    /// If another thread is in it, this one skips it.
    running: os.atomic.Value(bool) = .init(false),

    /// Where tasks wait for it.
    tasks: Fibers.Place,
};

pub fn Place(comptime T: type) type {
    return struct { of: *T, after: bool };
}

/// What's done to the scene's edits at a point. Never freed while phases run.
pub const Edits = struct { hook: Hook, next: ?*Edits = null };

pub const Hook = struct { context: *anyopaque, call: *const fn (context: *anyopaque) void };

pub fn init(a: std.mem.Allocator, fibers: *Fibers) Phases {
    return .{ .a = a, .fibers = fibers, .calls = .init(a) };
}

/// Once nothing draws or ticks, and no plugin's left.
pub fn deinit(p: *Phases) void {
    for (p.all.items) |e| {
        for (&e.moments) |*m| {
            m.posted.deinit(p.a);
            m.callbacks.deinit(p.a);
            m.these.deinit(p.a);
        }
        e.providers.deinit(p.a);
        p.a.free(e.help);
        p.a.free(e.name);
        p.a.destroy(e);
    }
    p.all.deinit(p.a);
    for (p.loops.items) |l| {
        p.a.free(l.help);
        p.a.free(l.name);
        p.a.destroy(l);
    }
    p.loops.deinit(p.a);
    p.calls.deinit();
}

// Declarations

/// Declares the loops and phases in `unit`, until `undeclare`. With `all`, its libraries' too.
pub fn declare(p: *Phases, unit: *const Unit, variant: usize, all: bool) error{OutOfMemory}!void {
    p.lock.lock();
    defer p.lock.unlock();
    var it: Declared = .{ .unit = unit, .variant = variant, .all = all };
    while (it.next("Wraith.Loop")) |x| {
        const l = p.loopNamed(x[0].name) orelse try p.addLoop(x[0].name);
        const help = try p.a.dupe(u8, x[0].doc orelse "");
        p.a.free(l.help);
        l.help = help;
    }
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| {
        const d, const said = x;
        const loop = p.loopNamed(nameIn(unit, said, 0) orelse "") orelse {
            log.warn("{s} never runs, because what it's in isn't a Loop", .{d.name});
            continue;
        };
        const e = p.named(d.name) orelse try p.addPhase(d.name, loop);
        const help = try p.a.dupe(u8, d.doc orelse "");
        p.a.free(e.help);
        e.help = help;
        e.loop = loop;
    }
    // Nothing fails from here, so it's all of them or none
    it.at = 0;
    while (it.next("Wraith.Loop")) |x| {
        const l = p.loopNamed(x[0].name).?;
        l.declared += 1;
        l.place = p.placeOf(Loop, loopNamed, unit, x[0], x[1], 0);
    }
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| {
        const e = p.named(x[0].name) orelse continue;
        e.declared += 1;
        e.place = p.placeOf(Phase, named, unit, x[0], x[1], 1);
        e.until = null;
        const until = nameIn(unit, x[1], 3) orelse continue;
        e.until = p.named(until);
        if (e.until == null) log.warn("{s} can't last until {s}, which isn't a Phase", .{ x[0].name, until });
    }
    p.settle();
}

/// As `declare` was given.
pub fn undeclare(p: *Phases, unit: *const Unit, variant: usize, all: bool) void {
    p.lock.lock();
    defer p.lock.unlock();
    var it: Declared = .{ .unit = unit, .variant = variant, .all = all };
    while (it.next("Wraith.Loop")) |x| p.loopNamed(x[0].name).?.declared -= 1;
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| if (p.named(x[0].name)) |e| {
        e.declared -= 1;
    };
    p.settle();
}

/// The structs in a library with an attribute.
const Declared = struct {
    unit: *const Unit,
    variant: usize,
    all: bool,
    at: usize = 0,

    fn next(it: *Declared, attribute: []const u8) ?struct { *const Unit.Decl, *const Unit.Attribute } {
        const u = it.unit;
        while (it.at < u.decls.len) {
            const d = &u.decls[it.at];
            it.at += 1;
            if (d.kind != .@"struct" or !d.only.contains(it.variant)) continue;
            if (!it.all and u.files[d.source.file].library != null) continue;
            return .{ d, u.attribute(d.attributes, attribute) orelse continue };
        }
        return null;
    }
};

fn nameIn(u: *const Unit, said: *const Unit.Attribute, index: u32) ?[]const u8 {
    return switch (Field.argument(said, index) orelse return null) {
        .name => |n| u.decl(n.decl).name,
        else => null,
    };
}

/// Its `before` is the attribute's field at `index`, and `after` the next.
fn placeOf(p: *Phases, comptime T: type, comptime lookup: fn (*Phases, []const u8) ?*T, u: *const Unit, d: *const Unit.Decl, said: *const Unit.Attribute, index: u32) ?Place(T) {
    const before = nameIn(u, said, index);
    const after = nameIn(u, said, index + 1);
    if (before != null and after != null) log.warn("{s} is both before {s} and after {s}, using before", .{ d.name, before.?, after.? });
    const name = before orelse after orelse return null;
    const of = lookup(p, name) orelse {
        log.warn("{s} can't go where {s} is, as it's not the same kind", .{ d.name, name });
        return null;
    };
    return .{ .of = of, .after = before == null };
}

/// Under the lock, as all of these.
fn addLoop(p: *Phases, name: []const u8) error{OutOfMemory}!*Loop {
    try p.loops.ensureUnusedCapacity(p.a, 1);
    const copy = try p.a.dupe(u8, name);
    errdefer p.a.free(copy);
    const l = try p.a.create(Loop);
    l.* = .{ .name = copy, .rounds = undefined };
    l.rounds = if (isNamed(W.Render, name)) &p.frames else if (isNamed(W.Game, name)) &p.ticks else &l.here;
    p.loops.appendAssumeCapacity(l);
    return l;
}

fn addPhase(p: *Phases, name: []const u8, loop: *Loop) error{OutOfMemory}!*Phase {
    try p.all.ensureUnusedCapacity(p.a, 1);
    const copy = try p.a.dupe(u8, name);
    errdefer p.a.free(copy);
    const e = try p.a.create(Phase);
    const is_ui = isNamed(W.DrawUi, name);
    const is_present = isNamed(W.Present, name);
    e.* = .{
        .name = copy,
        .loop = loop,
        .is_ours = isNamed(W.Render, loop.name) and std.mem.startsWith(u8, name, "Wraith."),
        .is_run = is_ui or is_present,
        .moments = @splat(.{ .tasks = .init(p.fibers) }),
    };
    if (is_ui) p.draw_ui = e;
    if (is_present) p.present = e;
    p.all.appendAssumeCapacity(e);
    return e;
}

fn loopNamed(p: *Phases, name: []const u8) ?*Loop {
    return for (p.loops.items) |l| {
        if (std.mem.eql(u8, l.name, name)) break l;
    } else null;
}

/// Has `x` done there, from now on.
pub fn addEdits(p: *Phases, list: *os.atomic.Value(?*Edits), x: *Edits) void {
    p.lock.lock();
    defer p.lock.unlock();
    x.next = list.load(.monotonic);
    list.store(x, .release);
}

/// Wraith's own `T`, once its API's declared.
pub fn phaseOf(p: *Phases, comptime T: type) *Phase {
    return p.named(T.skry_type.name.slice()).?;
}

fn isNamed(comptime T: type, name: []const u8) bool {
    return std.mem.eql(u8, name, T.skry_type.name.slice());
}

pub fn named(p: *Phases, name: []const u8) ?*Phase {
    return for (p.all.items) |e| {
        if (std.mem.eql(u8, e.name, name)) break e;
    } else null;
}

/// Either of the two called `name`, if one's declared. Any thread.
pub fn find(p: *Phases, name: []const u8) union(enum) { none, loop: *Loop, phase: *Phase } {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.named(name)) |e| if (e.declared > 0) return .{ .phase = e };
    if (p.loopNamed(name)) |l| if (l.declared > 0) return .{ .loop = l };
    return .none;
}

/// Works out which of them can run after a change. Ones that only lead to each other don't.
fn settle(p: *Phases) void {
    for (p.loops.items) |l| l.first = null;
    for (p.all.items) |e| e.lives = false;
    var more = true;
    while (more) {
        more = false;
        for (p.all.items) |e| {
            if (e.lives or e.declared == 0) continue;
            if (!e.is_run and e.providers.items.len == 0 and !e.hasPlace()) continue;
            e.lives = true;
            more = true;
            if (e.loop.first == null) e.loop.first = e;
        }
    }
    // In the order they're declared, not found
    for (p.loops.items) |l| l.first = for (p.all.items) |e| {
        if (e.lives and e.loop == l) break e;
    } else null;
}

// Running them

/// The game's frame is drawn and about to be shown. Render thread.
pub fn beforePresent(p: *Phases) void {
    if (p.draw_ui) |e| p.pass(e);
    if (p.present) |e| p.begin(e);
}

/// It's shown. Render thread.
pub fn afterPresent(p: *Phases) void {
    if (p.present) |e| p.end(e);
}

/// It starts, and is over too unless it lasts.
fn pass(p: *Phases, e: *Phase) void {
    p.begin(e);
    if (!e.lasts()) p.end(e);
}

/// `e` starts now, on this thread.
pub fn begin(p: *Phases, e: *Phase) void {
    // Whoever started it may be gone before it ended
    p.end(e);
    if (!p.enterRound(e)) return;
    const l = e.loop;
    l.thread.store(os.thread.currentId(), .release);
    p.endThoseTill(e);
    if (e.opens) |x| x.call(x.context);
    p.runAround(e, false);
    p.callThose(e.moment(.before).?);
    {
        p.lock.lock();
        defer p.lock.unlock();
        e.open = true;
        e.runs += 1;
        e.since = os.time.nanos();
        e.at = e.since -| l.since;
        e.order = l.started;
        l.started += 1;
    }
    p.callThose(e.moment(.on).?);
}

/// `e` is over, if it had started.
pub fn end(p: *Phases, e: *Phase) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        if (!e.open) return;
        e.open = false;
        e.took = os.time.nanos() -| e.since;
    }
    p.callThose(e.moment(.after).?);
    p.runAround(e, true);
    if (p.finishes(e.loop, false)) p.runPlaced(e.loop, true);
}

/// Joins its loop's round, or starts the next one. False if there's no round and it can't start one.
fn enterRound(p: *Phases, e: *Phase) bool {
    const l = e.loop;
    p.lock.lock();
    // A loop can come round to itself if they're placed around each other
    if (l.starting or (l.first != e and e.ran != l.round)) {
        defer p.lock.unlock();
        e.ran = l.round;
        return l.round != 0;
    }
    l.starting = true;
    p.lock.unlock();
    p.leadIn(l);
    p.lock.lock();
    l.starting = false;
    l.round += 1;
    l.since = os.time.nanos();
    l.started = 0;
    e.ran = l.round;
    p.lock.unlock();
    _ = l.rounds.fetchAdd(1, .monotonic);
    return true;
}

/// Runs everything before `l`'s next round: the rest of its last one, then the loops before it.
fn leadIn(p: *Phases, l: *Loop) void {
    var i: usize = 0;
    while (p.nextWhere(&i, l, isLate)) |e| {
        if (!e.open) p.begin(e);
        p.end(e);
    }
    if (l.round != 0 and p.finishes(l, true)) p.runPlaced(l, true);
    p.runPlaced(l, false);
}

/// Not over, or provided and begun once but not run since.
fn isLate(e: *const Phase, l: *Loop) bool {
    if (e.loop != l or l.round == 0) return false;
    if (e.open) return true;
    const by = e.provider.load(.acquire) orelse return false;
    return e.ran != l.round and e.lives and !e.is_run and by.begun.load(.acquire) and e.hasPlace();
}

/// Runs the phases of loops placed right before or after `l`.
fn runPlaced(p: *Phases, l: *Loop, after: bool) void {
    var i: usize = 0;
    while (p.nextWhere(&i, Place(Loop){ .of = l, .after = after }, struct {
        fn is(e: *const Phase, at: Place(Loop)) bool {
            const x = e.loop.place orelse return false;
            return e.place == null and x.of == at.of and x.after == at.after and e.follows();
        }
    }.is)) |e| p.pass(e);
}

/// Runs the phases right before or after `to`.
fn runAround(p: *Phases, to: *Phase, after: bool) void {
    var i: usize = 0;
    while (p.nextWhere(&i, Place(Phase){ .of = to, .after = after }, struct {
        fn is(e: *const Phase, at: Place(Phase)) bool {
            const x = e.place orelse return false;
            return x.of == at.of and x.after == at.after and e.follows();
        }
    }.is)) |e| p.pass(e);
}

/// Ends the phases that last until `to`.
fn endThoseTill(p: *Phases, to: *Phase) void {
    var i: usize = 0;
    while (p.nextWhere(&i, to, struct {
        fn is(e: *const Phase, at: *Phase) bool {
            return e.open and e.until == at and e.follows();
        }
    }.is)) |e| p.end(e);
}

/// The next phase from `i` that matches `is`. More may be declared meanwhile, at the end.
fn nextWhere(p: *Phases, i: *usize, of: anytype, comptime is: fn (*const Phase, @TypeOf(of)) bool) ?*Phase {
    p.lock.lock();
    defer p.lock.unlock();
    while (i.* < p.all.items.len) {
        const e = p.all.items[i.*];
        i.* += 1;
        if (is(e, of)) return e;
    }
    return null;
}

fn callThose(p: *Phases, m: *Moment) void {
    if (m.running.swap(true, .acquire)) return;
    defer m.running.store(false, .release);
    for ([_]*os.atomic.Value(?*Edits){ &m.off, &m.on }) |list| {
        var next = list.load(.acquire);
        while (next) |x| : (next = x.next) x.hook.call(x.hook.context);
    }
    if (m.reads.load(.acquire)) |x| x.call(x.context);
    if (m.starts) |x| x.call(x.context);
    defer if (m.ends) |x| x.call(x.context);
    _ = m.tasks.poll();
    {
        p.lock.lock();
        defer p.lock.unlock();
        m.these.ensureTotalCapacity(p.a, m.posted.items.len + m.callbacks.items.len) catch return;
        // The list's reference moves to the posted work
        m.these.appendSliceAssumeCapacity(m.posted.items);
        m.posted.clearRetainingCapacity();
        for (m.callbacks.items) |c| {
            c.thing.ref();
            m.these.appendAssumeCapacity(c);
        }
    }
    for (m.these.items) |c| {
        c.run();
        c.thing.unref();
    }
    m.these.clearRetainingCapacity();
}

/// Whether its round has just finished: its last is over, or the next is starting.
fn finishes(p: *Phases, l: *Loop, next_starts: bool) bool {
    p.lock.lock();
    defer p.lock.unlock();
    if (l.finished == l.round) return false;
    if (!next_starts) for (p.all.items) |e| if (e.loop == l and e.lives and (e.open or e.ran != l.round)) return false;
    l.finished = l.round;
    return true;
}

/// Parks this task until `m`, in `e`, next runs.
pub fn enter(p: *Phases, fibers: *Fibers, e: *Phase, m: *Moment) W.PhaseError.Error!void {
    if (!p.runs(e)) return error.NoFrames;
    return hop(fibers, &m.tasks);
}

/// Whether something runs `e`, and its loop has started.
pub fn runs(p: *Phases, e: *Phase) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return e.lives and e.loop.thread.load(.acquire) != 0;
}

/// Carries this task on in `place`, or on a worker for null.
pub fn hop(fibers: *Fibers, place: ?*Fibers.Place) W.PhaseError.Error!void {
    fibers.hop(place) catch |err| return switch (err) {
        error.NotInTask => cant: {
            skry_rt.explain.explain("CantMove", "its thread is waiting for this to return. Spawn a task to move instead");
            break :cant error.CantMove;
        },
        error.Canceled => error.Cancelled,
    };
}

/// Every loop with its phases, in `a`.
pub fn infos(p: *Phases, a: std.mem.Allocator) error{OutOfMemory}![]W.LoopInfo {
    p.lock.lock();
    defer p.lock.unlock();
    var out: std.ArrayList(W.LoopInfo) = .empty;
    var had: std.ArrayList(*const Loop) = .empty;
    for (p.loops.items) |l| {
        if (l.declared == 0) continue;
        var sorted: std.ArrayList(*const Phase) = .empty;
        for (p.all.items) |e| if (e.loop == l and e.declared > 0) try sorted.append(a, e);
        std.mem.sort(*const Phase, sorted.items, {}, struct {
            fn sooner(_: void, x: *const Phase, y: *const Phase) bool {
                if (x.runs == 0 or y.runs == 0) return x.runs > y.runs;
                return x.order < y.order;
            }
        }.sooner);
        const phases = try a.alloc(W.PhaseInfo, sorted.items.len);
        for (phases, sorted.items) |*to, e| to.* = .{
            .name = .from(try a.dupe(u8, e.name)),
            .help = .from(try a.dupe(u8, e.help)),
            .before = try placed(a, e.place, false),
            .after = try placed(a, e.place, true),
            .until = .from(if (e.until) |x| try a.dupe(u8, x.name) else ""),
            .provider = .from(if (e.providers.getLastOrNull()) |x| try a.dupe(u8, x.thing.things.id) else ""),
            .runs = e.runs,
            .at = millis(e.at),
            .took = millis(e.took),
            .work = .from(try workIn(a, e)),
        };
        // Next to the one it names, or that names it, if that exists
        const at = for (had.items, 0..) |x, i| {
            if (l.place) |to| if (to.of == x) break i + @intFromBool(to.after);
            if (x.place) |to| if (to.of == l) break i + @intFromBool(!to.after);
        } else had.items.len;
        try had.insert(a, at, l);
        try out.insert(a, at, .{
            .name = .from(try a.dupe(u8, l.name)),
            .help = .from(try a.dupe(u8, l.help)),
            .before = try placed(a, l.place, false),
            .after = try placed(a, l.place, true),
            .rounds = l.rounds.load(.monotonic),
            .thread = l.thread.load(.monotonic),
            .phases = .from(phases),
        });
    }
    return out.items;
}

fn placed(a: std.mem.Allocator, place: anytype, after: bool) error{OutOfMemory}!skry.String {
    const x = place orelse return .from("");
    return .from(if (x.after == after) try a.dupe(u8, x.of.name) else "");
}

/// Each plugin's callbacks in `e`, as one for each place they're at.
fn workIn(a: std.mem.Allocator, e: *const Phase) error{OutOfMemory}![]W.PhaseWork {
    var out: std.ArrayList(W.PhaseWork) = .empty;
    for (&e.moments, 0..) |*m, when| {
        const from = out.items.len;
        for (m.callbacks.items) |c| {
            const id = c.thing.things.id;
            const to = for (out.items[from..]) |*x| {
                if (std.mem.eql(u8, x.plugin.slice(), id)) break x;
            } else new: {
                try out.append(a, .{ .plugin = .from(try a.dupe(u8, id)), .when = @fromBackingInt(@intCast(when)), .count = 0, .took = 0 });
                break :new &out.items[out.items.len - 1];
            };
            to.count += 1;
            to.took += millis(c.took.load(.monotonic));
        }
    }
    return out.items;
}

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Work of a plugin's in a phase: a callback, or posted to run once.
pub const Call = struct {
    thing: Things.Thing,
    phases: *Phases,
    at: *Moment,
    work: Things.Callback(Tasks.Work),

    /// A callback's, which are timed by phase.
    time: ?*usage.timing.Record,

    /// Its last run, in nanoseconds.
    took: os.atomic.Value(u64) = .init(0),

    /// `work` is still the caller's on an error.
    pub fn create(things: *Things, phase: *Phase, when: W.When, work: Tasks.Work, once: bool) error{ OutOfMemory, Closing }!*Call {
        const p = &things.display.graphics.phases;
        const time = if (once) null else try timeOf(things, phase, when);
        const at = phase.moment(when).?;
        const c = try p.calls.take();
        errdefer p.calls.give(c);
        // Its holder's reference, and the list's
        c.* = .{ .thing = .{ .things = things, .end = leave, .destroy = destroy, .refs = .init(2) }, .phases = p, .at = at, .work = .init(things, work), .time = time };
        errdefer c.work.forget();
        p.lock.lock();
        defer p.lock.unlock();
        const list = if (once) &at.posted else &at.callbacks;
        try list.ensureUnusedCapacity(p.a, 1);
        try things.add(&c.thing);
        list.appendAssumeCapacity(c);
        return c;
    }

    pub fn drop(c: *Call) void {
        c.thing.drop();
    }

    /// A callback's timing, by phase.
    fn timeOf(things: *Things, phase: *Phase, when: W.When) !?*usage.timing.Record {
        const a = things.display.graphics.phases.a;
        // Other plugins' show who they're from
        const name = if (std.mem.cutPrefix(u8, phase.name, "Wraith.")) |x| x else phase.name;
        const full = if (when == .on) name else try std.fmt.allocPrint(a, "{t} {s}", .{ when, name });
        defer if (when != .on) a.free(full);
        return try usage.timing.find(things.id, .phase, full);
    }

    fn of(t: *Things.Thing) *Call {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn run(c: *Call) void {
        if (c.work.enter()) c.thing.things.tasks.runTimed(c, inside);
    }

    fn inside(c: *Call) void {
        const span = usage.timing.begin(c.time);
        c.work.invoke(.{});
        c.took.store(span.end(), .monotonic);
        c.work.leave();
        // Posted work is done with, and `run`'s caller still has it
        if (c.time == null) c.thing.drop();
    }

    fn leave(t: *Things.Thing) void {
        const c = of(t);
        const p = c.phases;
        p.lock.lock();
        const listed = for ([_]*std.ArrayList(*Call){ &c.at.posted, &c.at.callbacks }) |list| {
            const i = std.mem.indexOfScalar(*Call, list.items, c) orelse continue;
            _ = list.orderedRemove(i);
            break true;
        } else false;
        p.lock.unlock();
        c.work.end();
        if (listed) t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const c = of(t);
        c.phases.calls.give(c);
    }
};

/// A `Wraith.ProvidedPhase`.
pub const Provided = struct {
    thing: Things.Thing,
    phases: *Phases,
    phase: *Phase,

    /// Till its first `begin`, the phase runs nowhere.
    begun: os.atomic.Value(bool) = .init(false),

    /// Between its `begin` and `end`, which counts even once a newer one's taken over.
    is_in: os.atomic.Value(bool) = .init(false),

    pub fn create(things: *Things, phase: *Phase) error{ OutOfMemory, Closing }!*Provided {
        const p = &things.display.graphics.phases;
        const x = try p.a.create(Provided);
        errdefer p.a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = leave, .destroy = destroy }, .phases = p, .phase = phase };
        p.lock.lock();
        defer p.lock.unlock();
        try phase.providers.ensureUnusedCapacity(p.a, 1);
        try things.addProviding(&x.thing, .{ .kind = .phase, .name = phase.name });
        phase.providers.appendAssumeCapacity(x);
        phase.provider.store(x, .release);
        p.settle();
        return x;
    }

    pub fn held(x: *Provided) bool {
        return x.phase.provider.load(.acquire) == x;
    }

    pub fn begin(x: *Provided) void {
        if (!x.held()) return;
        x.begun.store(true, .release);
        x.is_in.store(true, .release);
        x.phases.begin(x.phase);
    }

    pub fn end(x: *Provided) void {
        if (x.is_in.swap(false, .acq_rel)) x.phases.end(x.phase);
    }

    pub fn drop(x: *Provided) void {
        x.thing.drop();
    }

    fn of(t: *Things.Thing) *Provided {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    /// Gives it back to the previous provider, or to where its attribute says.
    fn leave(t: *Things.Thing) void {
        const x = of(t);
        const p = x.phases;
        p.lock.lock();
        defer p.lock.unlock();
        const list = &x.phase.providers;
        _ = list.orderedRemove(std.mem.indexOfScalar(*Provided, list.items, x) orelse return);
        x.phase.provider.store(list.getLastOrNull(), .release);
        p.settle();
    }

    fn destroy(t: *Things.Thing) void {
        const x = of(t);
        x.phases.a.destroy(x);
    }
};
