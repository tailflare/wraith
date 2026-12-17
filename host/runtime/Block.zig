//! The running code of one namespace, in every language. Starts and stops as one. A file that isn't Skry is a single block.

const std = @import("std");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Fibers = @import("host_fibers").Fibers;
const rt = @import("skry_rt_zig");
const atomic = @import("lib_atomic");
const Lifetime = @import("Lifetime.zig");
const Patches = @import("Patches.zig");
const Running = @import("ScriptFile.zig").Running;
const Script = @import("Script.zig");
const Tasks = @import("Tasks.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Block = @This();

const gpa = usage.heap.named("scripts");

/// How long `stop` has before it's ended, in nanoseconds.
pub const patience = 2 * std.time.ns_per_s;

running: *Running,

/// Which of the unit's namespaces. 0 for a file that isn't Skry.
part: u32,
lifetime: *Lifetime,

/// The script that owns the lifetime, for a file that isn't Skry.
whole: ?*Script,

/// In the order they start. Added to under the running's lock.
codes: std.ArrayList(Code),

/// Its code in one language.
pub const Code = struct {
    script: *Script,
    raw: W.ScriptBlock,

    /// The same, refusing calls once its lifetime's closed.
    guarded: W.ScriptBlock,
    is_started: bool = false,
};

/// Starts nothing yet. `scripts` are the ones it has code for.
pub fn create(r: *Running, part: u32, scripts: []const *Script) error{OutOfMemory}!*Block {
    const f = r.file;
    const plugins = f.files.plugins;
    const b = try gpa.create(Block);
    errdefer gpa.destroy(b);
    b.* = .{ .running = r, .part = part, .lifetime = undefined, .whole = if (f.isPlain()) scripts[0] else null, .codes = try .initCapacity(gpa, scripts.len) };
    errdefer b.codes.deinit(gpa);
    if (b.whole) |s| {
        b.lifetime = &s.lifetime;
        return b;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const see = try plugins.seenBy(arena.allocator(), f.place.plugin);
    var on_fibers = true;
    for (scripts) |s| on_fibers = on_fibers and s.lifetime.tasks.on_fibers;
    const l = try gpa.create(Lifetime);
    errdefer gpa.destroy(l);
    try l.init(see.plugin, .{ .id = f.scope(), .on_fibers = on_fibers, .checked = r.skry, .of = f.place.plugin, .folder = see.plugin.lifetime.files.folder });
    errdefer _ = l.end();
    try l.settings.see(null, see.settings);
    b.lifetime = l;
    return b;
}

/// Runs its code in `languages`, in order. On failure, returns why, and what started stays until it's ended.
pub fn start(b: *Block, a: Allocator, languages: []const []const u8) error{OutOfMemory}!?[]const u8 {
    for (languages) |language| if (if (Patches.runs(language)) try b.patch(a, language) else try b.startCode(a, language)) |why| return why;
    return null;
}

fn startCode(b: *Block, a: Allocator, language: []const u8) error{OutOfMemory}!?[]const u8 {
    const script = b.running.scriptIn(language).?;
    var making: Making = .{ .b = b, .script = script };
    b.lifetime.tasks.runHere(&making, Making.run);
    if (making.raw.table == null) return error.OutOfMemory;
    const guarded = b.lifetime.guards.wrap(W.ScriptBlock, "Wraith.ScriptBlock", making.raw) catch {
        b.lifetime.tasks.runHere(making.raw, W.ScriptBlock.drop);
        return error.OutOfMemory;
    };
    const code = blk: {
        b.running.lock.lock();
        defer b.running.lock.unlock();
        b.codes.appendAssumeCapacity(.{ .script = script, .raw = making.raw, .guarded = guarded });
        break :blk &b.codes.items[b.codes.items.len - 1];
    };
    if (try b.take(a, code, .start)) |why| return why;
    code.is_started = true;
    return null;
}

const Making = struct {
    b: *Block,
    script: *Script,
    raw: W.ScriptBlock = .none,

    fn run(x: *Making) void {
        defer Tasks.letGo();
        x.raw = x.script.raw.block(x.b.part, .from(&x.b.lifetime.handed));
    }
};

fn patch(b: *Block, a: Allocator, language: []const u8) error{OutOfMemory}!?[]const u8 {
    const r = b.running;
    var p: Patching = .{
        .patches = .{ .lifetime = b.lifetime, .checked = r.skry.?, .unit = r.checked.unit, .variant = r.checked.variant, .part = b.part, .statics = &r.statics },
        .language = language,
        .a = a,
    };
    b.lifetime.tasks.runHere(&p, Patching.run);
    p.result catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else p.why;
    return null;
}

const Patching = struct {
    patches: Patches,
    language: []const u8,
    a: Allocator,
    why: []const u8 = "",
    result: (error{ OutOfMemory, Failed })!void = {},

    fn run(p: *Patching) void {
        defer Tasks.letGo();
        p.result = p.patches.putIn(p.a, p.language, &p.why);
    }
};

/// Where its function called `name` in `language` is, or 0. Under the running's lock, on any thread.
pub fn made(b: *const Block, language: []const u8, name: []const u8) usize {
    for (b.codes.items) |c| if (std.mem.eql(u8, c.script.about.language, language)) return c.guarded.made(.from(name));
    return 0;
}

/// Runs its function `name`. Null if that language has stopped. The caller waits for it and destroys it.
pub fn act(b: *Block, language: []const u8, name: []const u8) error{OutOfMemory}!?*Job {
    for (b.codes.items) |*c| {
        if (!c.is_started or !std.mem.eql(u8, c.script.about.language, language)) continue;
        const job: *Job = try .create(b, c, .act, name);
        if (b.lifetime.tasks.serve(job, Job.run)) return job;
        job.destroy();
        return null;
    }
    return null;
}

/// Starts or stops `c`, as one of the lifetime's tasks. Why it couldn't, in `a`, or null.
fn take(b: *Block, a: Allocator, c: *Code, what: Job.What) error{OutOfMemory}!?[]const u8 {
    const job: *Job = try .create(b, c, what, "");
    defer job.destroy();
    if (!b.lifetime.tasks.serve(job, Job.run)) return "its script has stopped";
    b.running.finish(&job.done, &job.stop, if (what == .start) null else patience);
    return if (job.why) |why| try a.dupe(u8, why) else null;
}

/// Stops its code, last started first, and undoes what it made. False if something never ended, so its memory has to stay.
pub fn end(b: *Block) bool {
    const r = b.running;
    const log = r.file.files.plugins.host.log;
    r.release(&b.lifetime.things) catch log.write(.err, r.file.scope(), "out of memory to undo its tweak changes");
    r.file.files.plugins.host.scene.release(&b.lifetime.things);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var i = b.codes.items.len;
    while (i > 0) {
        i -= 1;
        const c = &b.codes.items[i];
        if (!c.is_started) continue;
        c.is_started = false;
        if (b.take(arena.allocator(), c, .stop) catch "out of memory") |why| log.write(.err, r.file.scope(), why);
    }
    const has_ended = if (b.whole) |s| s.close() else blk: {
        r.file.files.plugins.host.fibers.runBlocking(b.lifetime, Lifetime.close);
        break :blk b.lifetime.wait();
    };
    r.removeBlock(b);
    if (!has_ended) {
        b.lifetime.plugin.is_stuck = true;
        if (b.whole) |s| r.forgetScript(s);
        return false;
    }
    b.lifetime.tasks.runHere(b, dropCodes);
    if (b.whole) |s| {
        r.forgetScript(s);
        s.free();
    } else {
        b.lifetime.deinit();
        gpa.destroy(b.lifetime);
    }
    b.codes.deinit(gpa);
    gpa.destroy(b);
    return true;
}

fn dropCodes(b: *Block) void {
    defer Tasks.letGo();
    while (b.codes.pop()) |c| c.raw.drop();
}

/// One language's code starting or stopping, or one of its actions.
pub const Job = struct {
    block: *Block,
    code: *Code,
    what: What,

    /// The action's function.
    name: []const u8,
    arena: std.heap.ArenaAllocator,
    stop: Fibers.Stop = .{},

    /// Why it couldn't.
    why: ?[]const u8 = null,
    done: atomic.Value(bool) = .init(false),

    const What = enum { start, stop, act };

    fn create(b: *Block, c: *Code, what: What, name: []const u8) error{OutOfMemory}!*Job {
        const j = try gpa.create(Job);
        j.* = .{ .block = b, .code = c, .what = what, .name = name, .arena = .init(gpa) };
        return j;
    }

    /// Once it's done, or if it never began.
    pub fn destroy(j: *Job) void {
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn run(j: *Job) void {
        const f = j.block.running.file;
        j.stop.enter(f.bell.fibers);
        j.block.lifetime.tasks.runHere(j, call);
        j.stop.leave();
        // Whoever waits can free it once it's done
        j.done.store(true, .release);
        f.bell.ring();
    }

    fn call(j: *Job) void {
        // Why it failed is in its script's heap
        defer Tasks.letGo();
        const code = j.code.guarded;
        const given = rt.await(j.block.lifetime.tasks.fibers.io(), switch (j.what) {
            .start => code.start(),
            .stop => code.stop(),
            .act => code.act(.from(j.name)),
        }) catch |err| {
            j.why = @errorName(err);
            return;
        };
        given.check() catch |err| {
            const why = rt.explanation(j.block.lifetime.plugin.runtime, err);
            j.why = j.arena.allocator().dupe(u8, if (why.len > 0) why else @errorName(err)) catch "out of memory";
        };
    }
};
