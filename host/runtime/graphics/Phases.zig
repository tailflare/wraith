//! Every `Wraith.Pipeline` and `Wraith.Phase`, and their callbacks. `Graphics` and plugins start some phases, and others run around those.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const Pool = @import("lib_memory").Pool;
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const dyn = @import("skry_dyn");
const skry_rt = @import("skry_rt");
const wraith = @import("wraith");
const Field = @import("../settings/Field.zig");
const Stored = @import("../scene/Stored.zig");
const Bridges = @import("../Bridges.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Unit = lang.Unit;
const W = wraith.Wraith;
const skry = wraith.skry;

const Phases = @This();

const log = std.log.scoped(.phases);

a: std.mem.Allocator,
fibers: *Fibers,

/// Reused, as work is posted each frame.
calls: Pool(Call),

/// Converts rounds' contexts for other plugins. Null until the API is declared.
bridges: ?*Bridges = null,

/// For the lists, and what isn't atomic in `Pipeline` and `Phase`. Never held in a call.
lock: os.sync.Mutex = .{},

/// In declared order, until `deinit`.
pipelines: std.ArrayList(*Pipeline) = .empty,

all: std.ArrayList(*Phase) = .empty,

/// Frame and update counts since Wraith started. The next runtime continues from them.
frames: os.atomic.Value(u64) = .init(0),

ticks: os.atomic.Value(u64) = .init(0),

/// Phases Wraith runs itself. Null until its API is declared.
draw_ui: ?*Phase = null,

present: ?*Phase = null,

/// A `Wraith.Pipeline`.
pub const Pipeline = struct {
    /// The full name.
    name: []const u8,

    help: []const u8 = "",

    /// Loaded libraries declaring it.
    declared: u32 = 0,

    /// For phases that don't say.
    place: ?Place(Pipeline) = null,

    /// First phase that can run. Starts each round.
    first: ?*Phase = null,

    /// In this runtime, from 1. 0 before the first.
    round: u64 = 0,

    /// The next round is starting, with what comes before it.
    starting: bool = false,

    /// The last round that finished.
    finished: u64 = 0,

    /// Its start, in `os.time.nanos`.
    since: u64 = 0,

    started: u32 = 0,

    /// Points to `here`, except for Wraith's own.
    rounds: *os.atomic.Value(u64),

    here: os.atomic.Value(u64) = .init(0),

    /// Last thread it ran on, or 0.
    thread: os.atomic.Value(u32) = .init(0),

    /// It has fields, so several rounds can run at once, in `pool`.
    is_pooled: bool = false,

    /// A round for each that ran at once. Freed in `deinit`.
    pool: std.ArrayList(*Round) = .empty,

    /// Goes up as rounds in `pool` end.
    over: os.atomic.Value(u32) = .init(0),

    /// On this thread. For a pooled one, use `roundHere`.
    pub fn isHere(l: *const Pipeline) bool {
        return l.thread.load(.acquire) == os.thread.currentId();
    }
};

/// Of a pipeline with fields. Reused.
pub const Round = struct {
    of: *Pipeline,

    // Under the lock

    /// The thread it's on, or 0 while unused.
    thread: u32 = 0,

    number: u64 = 0,

    /// Who started it. Null once that's gone.
    by: ?*ProvidedPipeline = null,

    /// It's starting or ending, so its thread is still in it.
    is_busy: bool = false,

    open: std.ArrayList(Open) = .empty,

    // Its thread only

    since: u64 = 0,
    started: u32 = 0,

    /// In `bytes`. What it points to belongs to the round's starter.
    context: dyn.Value = undefined,

    bytes: std.array_list.Aligned(u8, .@"16") = .empty,

    entities: std.ArrayList(W.EntityId) = .empty,

    /// Calls being run. Reused.
    these: std.ArrayList(*Call) = .empty,

    const Open = struct { phase: *Phase, since: u64 };
};

/// A `Wraith.Phase`.
pub const Phase = struct {
    /// The full name.
    name: []const u8,

    help: []const u8 = "",
    pipeline: *Pipeline,
    declared: u32 = 0,
    place: ?Place(Phase) = null,

    /// Without a provider, ends right before this phase.
    until: ?*Phase = null,

    /// Run by Wraith, so plugins can't provide it.
    is_ours: bool,

    /// Run by `beforePresent` and `afterPresent`.
    is_run: bool,

    /// Newest last.
    providers: std.ArrayList(*Provided) = .empty,

    /// Last of `providers`.
    provider: os.atomic.Value(?*Provided) = .init(null),

    /// Something can run it.
    lives: bool = false,

    /// Last round it ran in, or was skipped.
    ran: u64 = std.math.maxInt(u64),

    runs: u64 = 0,

    open: bool = false,

    /// When it last started, how long into its round, and how long it took, in nanoseconds.
    since: u64 = 0,

    at: u64 = 0,
    took: u64 = 0,

    /// By start, in its last round.
    order: u32 = 0,

    /// Wraith's own, before all else in the phase.
    opens: ?Hook = null,

    /// By `Wraith.When`.
    moments: [3]Moment,

    pub fn moment(e: *Phase, when: W.When) ?*Moment {
        const i = @backingInt(when);
        return if (i < 0 or i >= e.moments.len) null else &e.moments[@intCast(i)];
    }

    /// Whether what it's placed by can run.
    fn hasPlace(e: *const Phase) bool {
        if (e.place) |x| return x.of.lives;
        // It's the first in a round that just started
        if (e.pipeline.is_pooled) return true;
        const x = e.pipeline.place orelse return false;
        return x.of.first != null;
    }

    /// Without a provider, it runs where its attribute says.
    fn follows(e: *const Phase) bool {
        return e.lives and !e.is_run and e.providers.items.len == 0;
    }

    /// Open until `until` starts.
    fn lasts(e: *const Phase) bool {
        return !e.is_run and if (e.until) |x| x.lives else false;
    }
};

/// The calls at one point in a phase.
pub const Moment = struct {
    /// Wraith's own, before and after everything else.
    starts: ?Hook = null,

    ends: ?Hook = null,

    /// Scene edits to undo, then to apply, before all other calls.
    off: os.atomic.Value(?*Edits) = .init(null),

    on: os.atomic.Value(?*Edits) = .init(null),

    /// Reads the scene, after the edits.
    reads: os.atomic.Value(?*const Hook) = .init(null),

    /// Run once, before `callbacks`.
    posted: std.ArrayList(*Call) = .empty,

    callbacks: std.ArrayList(*Call) = .empty,

    /// Calls being run, for the thread that set `running`. Reused.
    these: std.ArrayList(*Call) = .empty,

    /// Other threads here meanwhile skip it.
    running: os.atomic.Value(bool) = .init(false),

    tasks: Fibers.Place,
};

pub fn Place(comptime T: type) type {
    return struct { of: *T, after: bool };
}

/// Applies or undoes scene edits. Never freed while phases run.
pub const Edits = struct {
    context: *anyopaque,

    /// `round` is for pipelines with fields.
    call: *const fn (context: *anyopaque, round: ?*const Round) void,

    next: ?*Edits = null,
};

pub const Hook = struct { context: *anyopaque, call: *const fn (context: *anyopaque) void };

pub fn init(a: std.mem.Allocator, fibers: *Fibers) Phases {
    return .{ .a = a, .fibers = fibers, .calls = .init(a) };
}

/// Call once nothing draws or ticks, with no plugins left.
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
    for (p.pipelines.items) |l| {
        for (l.pool.items) |x| {
            x.open.deinit(p.a);
            x.bytes.deinit(p.a);
            x.entities.deinit(p.a);
            x.these.deinit(p.a);
            p.a.destroy(x);
        }
        l.pool.deinit(p.a);
        p.a.free(l.help);
        p.a.free(l.name);
        p.a.destroy(l);
    }
    p.pipelines.deinit(p.a);
    p.calls.deinit();
}

// Declarations

/// Declares the pipelines and phases in `unit`, until `undeclare`. With `all`, its libraries' too.
pub fn declare(p: *Phases, unit: *const Unit, variant: usize, all: bool) error{OutOfMemory}!void {
    p.lock.lock();
    defer p.lock.unlock();
    var it: Declared = .{ .unit = unit, .variant = variant, .all = all };
    while (it.next("Wraith.Pipeline")) |x| {
        const l = p.pipelineNamed(x[0].name) orelse try p.addPipeline(x[0].name);
        const help = try p.a.dupe(u8, x[0].doc orelse "");
        p.a.free(l.help);
        l.help = help;
    }
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| {
        const d, const said = x;
        const pipeline = p.pipelineNamed(nameIn(unit, said, 0) orelse "") orelse {
            log.warn("{s} never runs, because what it's in isn't a Pipeline", .{d.name});
            continue;
        };
        const e = p.named(d.name) orelse try p.addPhase(d.name, pipeline);
        const help = try p.a.dupe(u8, d.doc orelse "");
        p.a.free(e.help);
        e.help = help;
        e.pipeline = pipeline;
    }
    // Nothing fails from here, so it's all or none
    it.at = 0;
    while (it.next("Wraith.Pipeline")) |x| {
        const l = p.pipelineNamed(x[0].name).?;
        l.declared += 1;
        l.is_pooled = for (x[0].kind.@"struct".fields) |*f| {
            if (f.only.contains(variant)) break true;
        } else false;
    }
    it.at = 0;
    while (it.next("Wraith.Pipeline")) |x| {
        const l = p.pipelineNamed(x[0].name).?;
        l.place = p.placeOf(Pipeline, pipelineNamed, unit, x[0], x[1], 0);
        const to = l.place orelse continue;
        if (!l.is_pooled and !to.of.is_pooled) continue;
        log.warn("{s} can't go where {s} is, as the rounds of one with fields start by themselves", .{ l.name, to.of.name });
        l.place = null;
    }
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| {
        const e = p.named(x[0].name) orelse continue;
        e.declared += 1;
        e.place = p.placeOf(Phase, named, unit, x[0], x[1], 1);
        if (e.place) |to| if (to.of.pipeline != e.pipeline and (to.of.pipeline.is_pooled or e.pipeline.is_pooled)) {
            log.warn("{s} can't go where {s} is, as only phases of the same Pipeline can if one of them has fields", .{ e.name, to.of.name });
            e.place = null;
        }
        e.until = null;
        const until = nameIn(unit, x[1], 3) orelse continue;
        e.until = p.named(until);
        if (e.until == null) log.warn("{s} can't last until {s}, which isn't a Phase", .{ x[0].name, until });
        if (e.until) |to| if (to.pipeline != e.pipeline and (to.pipeline.is_pooled or e.pipeline.is_pooled)) {
            log.warn("{s} can't last until {s}, which is in another Pipeline, and one of them has fields", .{ e.name, to.name });
            e.until = null;
        }
    }
    p.settle();
}

/// With `declare`'s arguments.
pub fn undeclare(p: *Phases, unit: *const Unit, variant: usize, all: bool) void {
    p.lock.lock();
    defer p.lock.unlock();
    var it: Declared = .{ .unit = unit, .variant = variant, .all = all };
    while (it.next("Wraith.Pipeline")) |x| p.pipelineNamed(x[0].name).?.declared -= 1;
    it.at = 0;
    while (it.next("Wraith.Phase")) |x| if (p.named(x[0].name)) |e| {
        e.declared -= 1;
    }
    p.settle();
}

/// A library's structs with an attribute.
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

/// `before` is the attribute's field at `index`, and `after` the next.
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

/// From here on, under the lock.
fn addPipeline(p: *Phases, name: []const u8) error{OutOfMemory}!*Pipeline {
    try p.pipelines.ensureUnusedCapacity(p.a, 1);
    const copy = try p.a.dupe(u8, name);
    errdefer p.a.free(copy);
    const l = try p.a.create(Pipeline);
    l.* = .{ .name = copy, .rounds = undefined };
    l.rounds = if (isNamed(W.Render, name)) &p.frames else if (isNamed(W.Game, name)) &p.ticks else &l.here;
    p.pipelines.appendAssumeCapacity(l);
    return l;
}

fn addPhase(p: *Phases, name: []const u8, pipeline: *Pipeline) error{OutOfMemory}!*Phase {
    try p.all.ensureUnusedCapacity(p.a, 1);
    const copy = try p.a.dupe(u8, name);
    errdefer p.a.free(copy);
    const e = try p.a.create(Phase);
    const is_ui = isNamed(W.DrawUi, name);
    const is_present = isNamed(W.Present, name);
    e.* = .{
        .name = copy,
        .pipeline = pipeline,
        .is_ours = isNamed(W.Render, pipeline.name) and std.mem.startsWith(u8, name, "Wraith."),
        .is_run = is_ui or is_present,
        .moments = @splat(.{ .tasks = .init(p.fibers) }),
    };
    if (is_ui) p.draw_ui = e;
    if (is_present) p.present = e;
    p.all.appendAssumeCapacity(e);
    return e;
}

fn pipelineNamed(p: *Phases, name: []const u8) ?*Pipeline {
    return for (p.pipelines.items) |l| {
        if (std.mem.eql(u8, l.name, name)) break l;
    } else null;
}

pub fn addEdits(p: *Phases, list: *os.atomic.Value(?*Edits), x: *Edits) void {
    p.lock.lock();
    defer p.lock.unlock();
    x.next = list.load(.monotonic);
    list.store(x, .release);
}

/// Wraith's own. The API must be declared.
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

/// Any thread.
pub fn find(p: *Phases, name: []const u8) union(enum) { none, pipeline: *Pipeline, phase: *Phase } {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.named(name)) |e| if (e.declared > 0) return .{ .phase = e };
    if (p.pipelineNamed(name)) |l| if (l.declared > 0) return .{ .pipeline = l };
    return .none;
}

/// Works out which phases can run. Not if they only depend on each other.
fn settle(p: *Phases) void {
    for (p.pipelines.items) |l| l.first = null;
    for (p.all.items) |e| e.lives = false;
    var more = true;
    while (more) {
        more = false;
        for (p.all.items) |e| {
            if (e.lives or e.declared == 0) continue;
            if (!e.is_run and e.providers.items.len == 0 and !e.hasPlace()) continue;
            e.lives = true;
            more = true;
            if (e.pipeline.first == null) e.pipeline.first = e;
        }
    }
    // In declared order
    for (p.pipelines.items) |l| l.first = for (p.all.items) |e| {
        if (e.lives and e.pipeline == l) break e;
    } else null;
}

// Running them

/// Once the game's frame is drawn, before it's shown. Render thread.
pub fn beforePresent(p: *Phases) void {
    if (p.draw_ui) |e| p.pass(e);
    if (p.present) |e| p.begin(e);
}

/// Once the frame is shown. Render thread.
pub fn afterPresent(p: *Phases) void {
    if (p.present) |e| p.end(e);
}

/// Starts `e`, and ends it unless it lasts.
fn pass(p: *Phases, e: *Phase) void {
    p.begin(e);
    if (!e.lasts()) p.end(e);
}

/// On this thread.
pub fn begin(p: *Phases, e: *Phase) void {
    // May be open still, if its starter is gone
    p.end(e);
    if (!p.enterRound(e)) return;
    const l = e.pipeline;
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

/// If it's open.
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
    if (p.finishes(e.pipeline, false)) p.runPlaced(e.pipeline, true);
}

/// Joins its pipeline's round, or starts the next one. False if there's no round and it can't start one.
fn enterRound(p: *Phases, e: *Phase) bool {
    const l = e.pipeline;
    p.lock.lock();
    // Pipelines placed around each other can lead back here
    if (l.starting or (l.first != e and (e.ran != l.round or p.isInside(l)))) {
        defer p.lock.unlock();
        e.ran = l.round;
        return l.round != 0;
    }
    l.starting = true;
    p.lock.unlock();
    p.leadIn(l, e);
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

/// Whether an open phase of `l` waits to be ended, so the round still runs. Under the lock.
fn isInside(p: *const Phases, l: *const Pipeline) bool {
    return for (p.all.items) |e| {
        if (e.pipeline == l and e.open and e.lives and !e.follows()) break true;
    } else false;
}

/// Runs what's due before the round `by` starts: the rest of the last, then pipelines placed before `l`.
fn leadIn(p: *Phases, l: *Pipeline, by: *const Phase) void {
    var i: usize = 0;
    while (p.nextWhere(&i, l, isLate)) |e| {
        // It's about to run
        if (e == by) continue;
        if (!e.open) p.begin(e);
        p.end(e);
    }
    if (l.round != 0 and p.finishes(l, true)) p.runPlaced(l, true);
    p.runPlaced(l, false);
}

/// Still open, or its provider skipped it this round.
fn isLate(e: *const Phase, l: *Pipeline) bool {
    if (e.pipeline != l or l.round == 0) return false;
    if (e.open) return true;
    const by = e.provider.load(.acquire) orelse return false;
    return e.ran != l.round and e.lives and !e.is_run and by.begun.load(.acquire) and e.hasPlace();
}

/// Pipelines placed right before or after `l`.
fn runPlaced(p: *Phases, l: *Pipeline, after: bool) void {
    var i: usize = 0;
    while (p.nextWhere(&i, Place(Pipeline){ .of = l, .after = after }, struct {
        fn is(e: *const Phase, at: Place(Pipeline)) bool {
            const x = e.pipeline.place orelse return false;
            return e.place == null and x.of == at.of and x.after == at.after and e.follows();
        }
    }.is)) |e| p.pass(e);
}

/// Phases right before or after `to`.
fn runAround(p: *Phases, to: *Phase, after: bool) void {
    var i: usize = 0;
    while (p.nextWhere(&i, Place(Phase){ .of = to, .after = after }, isAround)) |e| p.pass(e);
}

fn isAround(e: *const Phase, at: Place(Phase)) bool {
    const x = e.place orelse return false;
    return x.of == at.of and x.after == at.after and e.follows();
}

fn endThoseTill(p: *Phases, to: *Phase) void {
    var i: usize = 0;
    while (p.nextWhere(&i, to, struct {
        fn is(e: *const Phase, at: *Phase) bool {
            return e.open and e.until == at and e.follows();
        }
    }.is)) |e| p.end(e);
}

/// The next from `i` that `is`. More can be declared meanwhile, at the end.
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
        while (next) |x| : (next = x.next) x.call(x.context, null);
    }
    if (m.reads.load(.acquire)) |x| x.call(x.context);
    if (m.starts) |x| x.call(x.context);
    defer if (m.ends) |x| x.call(x.context);
    _ = m.tasks.poll();
    {
        p.lock.lock();
        defer p.lock.unlock();
        m.these.ensureTotalCapacity(p.a, m.posted.items.len + m.callbacks.items.len) catch return;
        // With the list's references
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

// Rounds of pipelines with fields

/// On this thread. `context` must outlast it.
fn startRound(p: *Phases, by: *ProvidedPipeline, context: dyn.Value) error{OutOfMemory}!void {
    const l = by.pipeline;
    const r = try p.takeRound(by);
    errdefer p.giveRound(r);
    const n: usize = @intCast(context.size());
    try r.bytes.resize(p.a, n);
    @memcpy(r.bytes.items, context.ptr[0..n]);
    r.context = .at(context.unit, context.variant, context.type, r.bytes.items.ptr);
    r.entities.clearRetainingCapacity();
    Stored.gather(W.EntityId, p.a, r.context, &r.entities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.warn("can't tell which entities a round of {s} is for: {t}", .{ l.name, err }),
    };
    r.since = os.time.nanos();
    r.started = 0;
    l.thread.store(os.thread.currentId(), .release);
    _ = l.rounds.fetchAdd(1, .monotonic);
    var i: usize = 0;
    while (p.nextWhere(&i, l, isFirst)) |e| p.passIn(r, e);
    p.leaveRound(r);
}

fn isFirst(e: *const Phase, l: *Pipeline) bool {
    return e.pipeline == l and e.place == null and e.follows();
}

fn takeRound(p: *Phases, by: *ProvidedPipeline) error{OutOfMemory}!*Round {
    const l = by.pipeline;
    p.lock.lock();
    defer p.lock.unlock();
    const r = for (l.pool.items) |x| {
        if (x.thread == 0) break x;
    } else new: {
        try l.pool.ensureUnusedCapacity(p.a, 1);
        const x = try p.a.create(Round);
        x.* = .{ .of = l };
        l.pool.appendAssumeCapacity(x);
        break :new x;
    };
    try r.open.ensureTotalCapacity(p.a, p.all.items.len);
    l.round += 1;
    r.number = l.round;
    r.thread = os.thread.currentId();
    r.by = by;
    r.is_busy = true;
    return r;
}

fn giveRound(p: *Phases, r: *Round) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.giveLocked(r);
}

fn giveLocked(p: *Phases, r: *Round) void {
    r.open.clearRetainingCapacity();
    r.thread = 0;
    r.by = null;
    r.is_busy = false;
    _ = r.of.over.fetchAdd(1, .release);
    p.fibers.futexWake(&r.of.over.raw, std.math.maxInt(u32));
}

/// No longer busy. Ends it if its starter is gone.
fn leaveRound(p: *Phases, r: *Round) void {
    p.lock.lock();
    defer p.lock.unlock();
    r.is_busy = false;
    if (r.by == null) p.giveLocked(r);
}

/// The newest on this thread.
pub fn roundHere(p: *Phases, l: *Pipeline) ?*Round {
    p.lock.lock();
    defer p.lock.unlock();
    return p.hereLocked(l, null);
}

/// Only `by`'s, if set.
fn hereLocked(_: *Phases, l: *Pipeline, by: ?*ProvidedPipeline) ?*Round {
    const here = os.thread.currentId();
    var newest: ?*Round = null;
    for (l.pool.items) |x| {
        if (x.thread != here or (by != null and x.by != by)) continue;
        if (newest == null or x.number > newest.?.number) newest = x;
    }
    return newest;
}

/// The newest `by` started here, with its open phases.
fn endRound(p: *Phases, by: *ProvidedPipeline) void {
    const r = here: {
        p.lock.lock();
        defer p.lock.unlock();
        const r = p.hereLocked(by.pipeline, by) orelse return;
        // From inside its own start or end
        if (r.is_busy) return;
        r.is_busy = true;
        break :here r;
    };
    while (p.lastOpen(r)) |e| p.endIn(r, e);
    p.giveRound(r);
}

fn lastOpen(p: *Phases, r: *Round) ?*Phase {
    p.lock.lock();
    defer p.lock.unlock();
    return (r.open.getLastOrNull() orelse return null).phase;
}

/// Waits for `l`'s current rounds, except this thread's.
pub fn waitOut(p: *Phases, l: *Pipeline) void {
    const here = os.thread.currentId();
    var last: ?u64 = null;
    while (true) {
        const was = l.over.load(.acquire);
        {
            p.lock.lock();
            defer p.lock.unlock();
            if (last == null) last = l.round;
            for (l.pool.items) |x| {
                if (x.thread != 0 and x.thread != here and x.number <= last.?) break;
            } else return;
        }
        p.fibers.futexWait(&l.over.raw, was, false, null) catch unreachable;
    }
}

fn passIn(p: *Phases, r: *Round, e: *Phase) void {
    p.beginIn(r, e);
    if (!e.lasts()) p.endIn(r, e);
}

fn beginIn(p: *Phases, r: *Round, e: *Phase) void {
    p.endIn(r, e);
    while (p.openTill(r, e)) |x| p.endIn(r, x);
    p.runAroundIn(r, e, false);
    p.callIn(r, e.moment(.before).?);
    {
        p.lock.lock();
        defer p.lock.unlock();
        const now = os.time.nanos();
        r.open.append(p.a, .{ .phase = e, .since = now }) catch log.err("out of memory to run {s}", .{e.name});
        e.runs += 1;
        e.at = now -| r.since;
        e.order = r.started;
        r.started += 1;
    }
    p.callIn(r, e.moment(.on).?);
}

fn endIn(p: *Phases, r: *Round, e: *Phase) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        const i = for (r.open.items, 0..) |x, i| {
            if (x.phase == e) break i;
        } else return;
        e.took = os.time.nanos() -| r.open.orderedRemove(i).since;
    }
    p.callIn(r, e.moment(.after).?);
    p.runAroundIn(r, e, true);
}

/// Open in `r` until `to`.
fn openTill(p: *Phases, r: *Round, to: *Phase) ?*Phase {
    p.lock.lock();
    defer p.lock.unlock();
    return for (r.open.items) |x| {
        if (x.phase.until == to and x.phase.follows()) break x.phase;
    } else null;
}

fn runAroundIn(p: *Phases, r: *Round, to: *Phase, after: bool) void {
    var i: usize = 0;
    while (p.nextWhere(&i, Place(Phase){ .of = to, .after = after }, isAround)) |e| p.passIn(r, e);
}

/// `callThose`, for several rounds at once.
fn callIn(p: *Phases, r: *Round, m: *Moment) void {
    for ([_]*os.atomic.Value(?*Edits){ &m.off, &m.on }) |list| {
        var next = list.load(.acquire);
        while (next) |x| : (next = x.next) x.call(x.context, r);
    }
    // Calls can run more of the round's phases
    var these = r.these;
    r.these = .empty;
    defer {
        these.clearRetainingCapacity();
        if (these.capacity > r.these.capacity) std.mem.swap(std.ArrayList(*Call), &these, &r.these);
        these.deinit(p.a);
    }
    {
        p.lock.lock();
        defer p.lock.unlock();
        these.ensureTotalCapacity(p.a, m.callbacks.items.len) catch return log.err("out of memory to run a phase's calls", .{});
        for (m.callbacks.items) |c| {
            c.thing.ref();
            these.appendAssumeCapacity(c);
        }
    }
    for (these.items) |c| {
        c.run();
        c.thing.unref();
    }
}

/// Whether the round just finished, by its last phase or the next round.
fn finishes(p: *Phases, l: *Pipeline, next_starts: bool) bool {
    p.lock.lock();
    defer p.lock.unlock();
    if (l.finished == l.round) return false;
    if (!next_starts) for (p.all.items) |e| if (e.pipeline == l and e.lives and (e.open or e.ran != l.round)) return false;
    l.finished = l.round;
    return true;
}

/// Parks until `m` next runs. Not for pipelines with fields, where that's any round.
pub fn enter(p: *Phases, fibers: *Fibers, e: *Phase, m: *Moment) W.PhaseError.Error!void {
    if (!p.runs(e)) return error.NoFrames;
    return hop(fibers, &m.tasks);
}

/// Something runs `e`, and its pipeline has started. False for pipelines with fields.
pub fn runs(p: *Phases, e: *Phase) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return e.lives and !e.pipeline.is_pooled and e.pipeline.thread.load(.acquire) != 0;
}

/// Moves this task to `place`, or a worker for null.
pub fn hop(fibers: *Fibers, place: ?*Fibers.Place) W.PhaseError.Error!void {
    fibers.hop(place) catch |err| return switch (err) {
        error.NotInTask => cant: {
            skry_rt.explain.explain("Deadlock", "its thread is waiting for this to return. Spawn a task instead");
            break :cant error.Deadlock;
        },
        error.Canceled => error.Cancelled,
    };
}

/// With phases, in `a`.
pub fn infos(p: *Phases, a: std.mem.Allocator) error{OutOfMemory}![]W.PipelineInfo {
    p.lock.lock();
    defer p.lock.unlock();
    var out: std.ArrayList(W.PipelineInfo) = .empty;
    var had: std.ArrayList(*const Pipeline) = .empty;
    for (p.pipelines.items) |l| {
        if (l.declared == 0) continue;
        var sorted: std.ArrayList(*const Phase) = .empty;
        for (p.all.items) |e| if (e.pipeline == l and e.declared > 0) try sorted.append(a, e);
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
        // Beside the pipeline it's placed by, or that's placed by it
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
            .atOnce = if (l.is_pooled) @intCast(l.pool.items.len) else 1,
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

/// `e`'s callbacks, by plugin and when they run.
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

/// A plugin's callback in a phase, or work posted once.
pub const Call = struct {
    thing: Things.Thing,
    phases: *Phases,
    at: *Moment,
    work: Things.Callback(Tasks.Work),

    /// For callbacks, by phase.
    time: ?*usage.timing.Record,

    /// Of the last run, in nanoseconds.
    took: os.atomic.Value(u64) = .init(0),

    /// On an error the caller still owns `work`.
    pub fn create(things: *Things, phase: *Phase, when: W.When, work: Tasks.Work, once: bool) error{ OutOfMemory, Closing }!*Call {
        const p = &things.display.graphics.phases;
        const time = if (once) null else try timeOf(things, phase, when);
        const at = phase.moment(when).?;
        const c = try p.calls.take();
        errdefer p.calls.give(c);
        // References for the holder and the list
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

    fn timeOf(things: *Things, phase: *Phase, when: W.When) !?*usage.timing.Record {
        const a = things.display.graphics.phases.a;
        // Full for other plugins' phases
        const name = if (std.mem.cutPrefix(u8, phase.name, "Wraith.")) |x| x else phase.name;
        const full = if (when == .on) name else try std.fmt.allocPrint(a, "{t} {s}", .{ when, name });
        defer if (when != .on) a.free(full);
        return try usage.timing.find(things.id, .phase, full);
    }

    fn run(c: *Call) void {
        if (c.work.enter()) c.thing.things.tasks.runTimed(c, inside);
    }

    fn inside(c: *Call) void {
        const span = usage.timing.begin(c.time);
        c.work.invoke(.{});
        c.took.store(span.end(), .monotonic);
        c.work.leave();
        // Posted work is done. The caller has a reference
        if (c.time == null) c.thing.drop();
    }

    fn leave(t: *Things.Thing) void {
        const c = t.as(Call);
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
        const c = t.as(Call);
        c.phases.calls.give(c);
    }
};

/// A `Wraith.ProvidedPhase`.
pub const Provided = struct {
    thing: Things.Thing,
    phases: *Phases,
    phase: *Phase,

    /// The phase never runs before its first `begin`.
    begun: os.atomic.Value(bool) = .init(false),

    /// Between `begin` and `end`, even if a newer provider counts.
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
        if (x.phase.pipeline.is_pooled) {
            // Outside a round there's no context
            if (x.phases.roundHere(x.phase.pipeline)) |in| x.phases.beginIn(in, x.phase);
            return;
        }
        x.begun.store(true, .release);
        x.is_in.store(true, .release);
        x.phases.begin(x.phase);
    }

    pub fn end(x: *Provided) void {
        if (x.phase.pipeline.is_pooled) {
            if (x.phases.roundHere(x.phase.pipeline)) |in| x.phases.endIn(in, x.phase);
        } else if (x.is_in.swap(false, .acq_rel)) x.phases.end(x.phase);
    }

    pub fn drop(x: *Provided) void {
        x.thing.drop();
    }

    /// Goes back to the provider before, or its attribute.
    fn leave(t: *Things.Thing) void {
        const x = t.as(Provided);
        const p = x.phases;
        p.lock.lock();
        defer p.lock.unlock();
        const list = &x.phase.providers;
        _ = list.orderedRemove(std.mem.indexOfScalar(*Provided, list.items, x) orelse return);
        x.phase.provider.store(list.getLastOrNull(), .release);
        p.settle();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Provided);
        x.phases.a.destroy(x);
    }
};

/// A `Wraith.ProvidedPipeline`.
pub const ProvidedPipeline = struct {
    thing: Things.Thing,
    phases: *Phases,
    pipeline: *Pipeline,

    /// Of its context's type, in the plugin.
    unit: *const Unit,
    variant: usize,
    type: Unit.TypeId,

    const Table = W.ProvidedPipeline(wraith.Skry.AnyValue).Table;
    const table: Table = .{ .Owned = .{ .drop = drop }, .begin = start, .end = finish };

    pub fn create(things: *Things, l: *Pipeline, of: Stored.Type) error{ OutOfMemory, Closing }!W.ProvidedPipeline(wraith.Skry.AnyValue) {
        const p = &things.display.graphics.phases;
        const x = try p.a.create(ProvidedPipeline);
        errdefer p.a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = leave, .destroy = destroy }, .phases = p, .pipeline = l, .unit = of.unit, .variant = of.variant, .type = of.type };
        try things.addProviding(&x.thing, .{ .kind = .phase, .name = l.name });
        return .{ .self = x, .table = &table };
    }

    fn given(self: ?*anyopaque) *ProvidedPipeline {
        return @ptrCast(@alignCast(self));
    }

    fn start(self: ?*anyopaque, context: *const wraith.Skry.AnyValue) callconv(.c) void {
        const x = given(self);
        x.phases.startRound(x, .at(x.unit, x.variant, x.type, @ptrCast(@constCast(context)))) catch log.err("out of memory to run {s}", .{x.pipeline.name});
    }

    fn finish(self: ?*anyopaque) callconv(.c) void {
        const x = given(self);
        x.phases.endRound(x);
    }

    fn drop(self: ?*anyopaque) callconv(.c) void {
        given(self).thing.drop();
    }

    /// Ends the rounds it left open.
    fn leave(t: *Things.Thing) void {
        const x = t.as(ProvidedPipeline);
        const p = x.phases;
        p.lock.lock();
        defer p.lock.unlock();
        for (x.pipeline.pool.items) |r| if (r.by == x) {
            if (r.is_busy) r.by = null else p.giveLocked(r);
        }
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(ProvidedPipeline);
        x.phases.a.destroy(x);
    }
};
