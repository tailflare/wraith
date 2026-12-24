const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const gfx = @import("host_gfx");
const gpu = @import("lib_gpu");
const rt = @import("skry_rt_zig");
const devices = @import("lib_devices");
const wraith = @import("wraith");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const Log = @import("shared_log");
const Tasks = @import("../Tasks.zig");
const Graphics = @import("Graphics.zig");
const Harness = @import("../Harness.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const testing = std.testing;

/// Draws on fake D3D11 and Vulkan devices, pressing F8 on each. With `drawTillHopped` after, each logs `drawn_lines`.
pub fn drawFrames(g: *Graphics) void {
    const router = g.input.?.router();
    const frames = [_]gfx.Frame{
        .{ .device = .of(.{ .d3d11 = .{} }), .size = .{ .width = 640, .height = 360 } },
        .{ .device = .of(.{ .vulkan = .{ .swapchain = 7 << 32, .copyable = true } }), .size = .{ .width = 640, .height = 360 } },
    };
    for (&frames) |*f| {
        for ([_]bool{ true, false }) |down| {
            _ = router.press(.{}, .key(.f8), down, false);
            g.onFrame(f);
            g.onShown(f);
        }
        g.onDetach(f);
    }
}

/// Presents frames without a device, each hopping to the next, until it's logged.
pub fn drawTillHopped(g: *Graphics, log: *Log, scope: []const u8) !void {
    for (0..5000) |_| {
        g.phases.beforePresent();
        g.phases.afterPresent();
        if (newestOf(log, scope)) |said| if (std.mem.startsWith(u8, said, "hopped")) return;
        os.thread.sleepMs(1);
    }
    return error.NeverHopped;
}

fn newestOf(log: *Log, scope: []const u8) ?[]const u8 {
    log.lock.lock();
    defer log.lock.unlock();
    var i = log.entries.len;
    while (i > 0) {
        i -= 1;
        const e = log.entries.at(i);
        if (std.mem.eql(u8, e.scope, scope)) return e.message;
    }
    return null;
}

pub const drawn_lines = [_][]const u8{ "attached", "pressed", "drew", "detached", "attached", "pressed", "drew", "detached", "hopped" };

/// What ran, as letters.
const Trace = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn add(t: *Trace, c: u8) void {
        t.buf[t.len] = c;
        t.len += 1;
    }

    /// Since it was last asked.
    fn got(t: *Trace) []const u8 {
        defer t.len = 0;
        return t.buf[0..t.len];
    }

    /// Adds `c` each time it's called, and `.` as it's dropped.
    fn work(t: *Trace, comptime c: u8) Tasks.Work {
        return .owned(t, struct {
            fn run(x: *Trace) void {
                x.add(c);
            }
        }.run, dropped);
    }

    fn dropped(t: *Trace) void {
        t.add('.');
    }
};

/// Each of Wraith's phases in order, with its letters, at all three points.
fn listen(t: W.Phases, x: *Trace, comptime phases: []const type, comptime letters: []const u8) void {
    inline for (phases, 0..) |T, i| {
        _ = t.before(T, x.work(letters[3 * i]));
        _ = t.on(T, x.work(letters[3 * i + 1]));
        _ = t.after(T, x.work(letters[3 * i + 2]));
    }
}

test "the game's update is between two frames if no plugin provides it, and what's posted runs once, first" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        const t = h.phases();
        var x: Trace = .{};
        const checked = try declare(&h.plugins[0], engine);
        defer gone(&h.plugins[0], checked);
        listen(t, &x, &.{ W.Update, Bones, Read }, "uvwbcdstr");
        listen(t, &x, &.{ W.DrawUi, W.Present }, "DEFPQR");
        try testing.expect(!t.isOn(W.Render) and !t.isOn(W.Game));
        // There's been no update yet
        h.frame();
        try testing.expectEqualStrings("DEFPQ", x.got());
        h.shown();
        try testing.expectEqualStrings("Ruv", x.got());
        try testing.expect(t.isOn(W.Render) and t.isOn(W.Game) and !h.plugins[0].tasks.isOnWorker());
        try testing.expect(t.queue(W.DrawUi, .before).post(x.work('1')));
        try testing.expect(t.queue(W.Update, .on).post(x.work('2')));
        h.present();
        try testing.expectEqualStrings("wbcdstr1.DEFPQRu2.v", x.got());
        h.present();
        try testing.expectEqualStrings("wbcdstrDEFPQRuv", x.got());
        const timed = try usage.timing.find("example.first", .phase, "after DrawUi");
        try testing.expect(timed.get().calls >= 3);
        // On the game's thread, so in its frames
        try testing.expectEqual(&usage.timing.game, timed.nodes.load(.acquire).?.within.?);
        h.plugins[0].unload();
        try testing.expectEqualStrings(&@as([15]u8, @splat('.')), x.got());
        h.present();
        try testing.expectEqualStrings("", x.got());
    }
}

test "rounds are counted, on from what the last runtime left" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = &h.display.graphics;
    const t = h.phases();
    for (0..3) |_| h.present();
    const update = t.provide(W.Update);
    h.present();
    update.begin();
    update.end();
    try testing.expectEqual(Graphics.Counts{ .frames = 4, .ticks = 4, .messages = 0 }, g.counts());
    try testing.expectEqual(4, h.plugins[0].frames().count());
    try testing.expectEqual(4, t.rounds(W.Render));
    try testing.expectEqual(4, t.rounds(W.Game));

    var w: Writer = .init(testing.allocator);
    defer w.deinit();
    try w.put(Graphics.Counts, "threads.counts", &.{.{ .frames = 4, .ticks = 5, .messages = 6 }});
    const block = try testing.allocator.alignedAlloc(u8, .fromByteUnits(@import("lib_handover").alignment), w.size());
    defer testing.allocator.free(block);
    w.write(block);
    g.takeCounts(Reader.at(@intFromPtr(block.ptr)).?);
    h.present();
    try testing.expectEqual(Graphics.Counts{ .frames = 5, .ticks = 5, .messages = 6 }, g.counts());
}

test "the newest to provide a phase says when it is, with what's placed by it, and it's back as that goes" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    var x: Trace = .{};
    const checked = try declare(&h.plugins[0], engine);
    defer gone(&h.plugins[0], checked);
    listen(t, &x, &.{ W.Update, Bones, Read }, "uvwbcdstr");
    const update = t.provide(W.Update);
    try testing.expect(update.held());
    h.present();
    update.end();
    try testing.expectEqualStrings("", x.got());
    update.begin();
    x.add('-');
    update.end();
    h.present();
    try testing.expectEqualStrings("uv-wbcdstr", x.got());

    // Its bones are ready later, and are late the one time it doesn't say
    const bones = h.plugins[1].phases().provide(Bones);
    update.begin();
    update.end();
    x.add('-');
    bones.begin();
    bones.end();
    try testing.expectEqualStrings("uvw-bcdstr", x.got());
    update.begin();
    update.end();
    x.add('-');
    update.begin();
    try testing.expectEqualStrings("uvw-bcdstruv", x.got());

    // What it began it ends, though a newer one counts now
    const second = h.plugins[1].phases().provide(W.Update);
    try testing.expect(second.held() and !update.held());
    update.end();
    try testing.expectEqualStrings("w", x.got());
    update.begin();
    try testing.expectEqualStrings("", x.got());
    second.begin();
    try testing.expectEqualStrings("bcdstruv", x.got());

    // If nobody says it ended, the next one starting ends it
    h.plugins[1].unload();
    try testing.expect(update.held());
    update.begin();
    try testing.expectEqualStrings("wbcdstruv", x.got());
    update.end();
    try testing.expectEqualStrings("wbcdstr", x.got());
    update.drop();
    h.present();
    try testing.expectEqualStrings("uv", x.got());
    h.present();
    try testing.expectEqualStrings("wbcdstruv", x.got());

    const pipelines = t.pipelines();
    try testing.expectEqual(2, pipelines.len);
    const game, const render = .{ pipelines[0], pipelines[1] };
    try testing.expectEqualStrings("Wraith.Game", game.name.slice());
    try testing.expectEqualStrings("Wraith.Render", game.before.slice());
    try testing.expect(game.thread != 0 and game.rounds == t.rounds(W.Game) and render.before.len == 0);
    const order = game.phases.slice();
    try testing.expectEqual(3, order.len);
    for (order, [_][]const u8{ "Wraith.Update", "Example.Bones", "Example.Read" }) |one, name| {
        try testing.expectEqualStrings(name, one.name.slice());
        try testing.expect(one.runs > 0 and one.provider.len == 0);
        try testing.expectEqual(3, one.work.len);
        for (one.work.slice(), [_]W.When{ .before, .on, .after }) |work, when| {
            try testing.expectEqualStrings("example.first", work.plugin.slice());
            try testing.expect(work.when == when and work.count == 1);
        }
    }
    try testing.expectEqualStrings("Wraith.Present", order[0].after.slice());
    try testing.expectEqualStrings("Wraith.DrawUi", order[0].until.slice());
}

test "a provided phase runs nowhere till its provider first begins it" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    var x: Trace = .{};
    const checked = try declare(&h.plugins[0], engine);
    defer gone(&h.plugins[0], checked);
    listen(t, &x, &.{ W.Update, Bones }, "uvwbcd");
    const update = t.provide(W.Update);
    const bones = h.plugins[1].phases().provide(Bones);
    for (0..3) |_| {
        update.begin();
        update.end();
    }
    try testing.expectEqualStrings("uvwuvwuvw", x.got());
    bones.begin();
    bones.end();
    update.begin();
    update.end();
    update.begin();
    try testing.expectEqualStrings("bcduvwbcduv", x.got());
}

test "a phase inside another can run again, and the other's still over when it says" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    var x: Trace = .{};
    const checked = try declare(&h.plugins[0],
        \\namespace Example;
        \\use Wraith;
        \\[Phase(Game, after: Update)] struct Read {}
        \\[Phase(Game)] struct Camera {}
    );
    defer gone(&h.plugins[0], checked);
    listen(t, &x, &.{ W.Update, Read, named("Camera") }, "uvwrstbcd");
    const update = t.provide(W.Update);
    const camera = t.provide(named("Camera"));
    for (0..3) |i| {
        update.begin();
        for (0..2) |_| {
            camera.begin();
            camera.end();
        }
        update.end();
        try testing.expectEqualStrings("uvbcdbcdwrst", x.got());
        try testing.expectEqual(i + 1, t.rounds(W.Game));
    }
}

/// Phases of an engine's own, in the game's pipeline.
const engine =
    \\namespace Example;
    \\use Wraith;
    \\[Phase(Game, after: Update)] struct Bones {}
    \\[Phase(Game, after: Bones)] struct Read {}
;

const Bones = named("Bones");
const Read = named("Read");

/// Unloads the plugin, then releases what `declare` gave.
fn gone(one: *Harness.Plugin, checked: anytype) void {
    one.unload();
    checked.unref();
}

/// Gives the plugin `text`'s pipelines and phases. End it with `gone`.
fn declare(one: *Harness.Plugin, text: []const u8) !@typeInfo(@typeInfo(@TypeOf(Harness.Plugin.check)).@"fn".return_type.?).error_union.payload {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "example.skry", .data = text });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "skry.json", .data = "{ \"name\": \"Example\", \"libraries\": { \"Wraith\": {} } }" });
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const checked = try one.check(testing.io, folder);
    errdefer checked.unref();
    try one.things.phases.see(&one.things, checked.seen());
    return checked;
}

/// What a plugin's own library says of when its work is.
const physics =
    \\namespace Example;
    \\use Wraith;
    \\[Pipeline(after: Game)] struct Physics {}
    \\[Phase(Physics)] struct Step {}
    \\[Phase(Physics, after: Step)] struct Contacts {}
    \\[Phase(Physics, before: Contacts)] struct Settle {}
    \\[Phase(Render, before: DrawUi)] struct Marks {}
    \\[Phase(Physics)] struct Solve {}
    \\[Pipeline] struct Sound {}
    \\[Phase(Sound)] struct Mix {}
    \\[Phase(Sound, after: Mix)] struct Play {}
;

fn named(comptime name: []const u8) type {
    return extern struct {
        pub const skry_type: Skry.TypeId = .{ .name = .from("Example." ++ name), .hash = std.hash.Wyhash.hash(0, name) };
    };
}

test "a plugin has pipelines and phases of its own, placed by anyone's, till it's gone" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const one = &h.plugins[0];
    const t = one.phases();
    const checked = try declare(one, physics);
    defer gone(one, checked);

    var x: Trace = .{};
    _ = t.after(W.Update, x.work('s'));
    _ = t.before(W.DrawUi, x.work('d'));
    inline for (.{ "Step", "Contacts", "Settle", "Marks", "Solve", "Mix", "Play" }, "1325490") |name, c| {
        try testing.expect(t.on(named(name), x.work(c)).table != null);
    }
    h.present();
    _ = x.got();
    h.present();
    try testing.expectEqualStrings("s12345d", x.got());
    try testing.expectEqual(1, t.rounds(named("Physics")));
    try testing.expectEqual(4, t.pipelines().len);

    // A pipeline that isn't placed doesn't run until a plugin starts it
    try testing.expectEqual(0, t.rounds(named("Sound")));
    const mix = t.provide(named("Mix"));
    mix.begin();
    mix.end();
    try testing.expectEqualStrings("90", x.got());
    h.present();
    try testing.expectEqualStrings("s12345d", x.got());
    try testing.expectEqual(1, t.rounds(named("Sound")));

    one.unload();
    _ = x.got();
    h.present();
    try testing.expectEqual(2, h.plugins[1].phases().pipelines().len);
}

/// One whose rounds are each for something.
const skinning =
    \\namespace Example;
    \\use Wraith;
    \\[Pipeline] struct Skinning { entity: EntityId, bones: u32 }
    \\[Phase(Skinning)] struct Pose {}
    \\[Phase(Skinning, after: Pose)] struct Settle {}
    \\[Phase(Skinning)] struct Draw {}
;

/// As the plugin's code has it.
const Skinning = extern struct {
    entity: W.EntityId,
    bones: u32,

    pub const skry_type: Skry.TypeId = .{ .name = .from("Example.Skinning"), .hash = 0 };
};

/// `Skinning` with the hash its library gives it.
fn typed(checked: anytype) Skry.TypeId {
    const u = checked.seen().?.unit;
    return .{ .name = .from("Example.Skinning"), .hash = u.decl(u.find("Example.Skinning").?).hash };
}

test "a pipeline with fields runs several rounds at once, each with its own context, and reuses them" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const one = &h.plugins[0];
    const t = one.phases();
    const checked = try declare(one, skinning);
    defer gone(one, checked);
    const T = typed(checked);

    const Seen = struct {
        t: W.Phases,
        T: Skry.TypeId,
        lock: os.sync.Mutex = .{},
        sum: u32 = 0,
        calls: u32 = 0,
        wrong: u32 = 0,

        fn context(s: *@This()) ?Skinning {
            var x: Skinning = undefined;
            return if (s.t.table.?.context(s.t.self, s.T, @ptrCast(&x))) x else null;
        }

        fn see(s: *@This()) void {
            const x = s.context();
            s.lock.lock();
            defer s.lock.unlock();
            const got = x orelse {
                s.wrong += 1;
                return;
            };
            if (@backingInt(got.entity) != got.bones) s.wrong += 1;
            s.sum += got.bones;
            s.calls += 1;
        }
    };
    var seen: Seen = .{ .t = t, .T = T };
    const heard = t.on(named("Pose"), .init(&seen, Seen.see));
    defer heard.drop();

    const provided = t.table.?.providePipeline(t.self, T);
    defer provided.drop();
    const of = struct {
        fn of(n: u32) Skinning {
            return .{ .entity = @fromBackingInt(n), .bones = n };
        }
    }.of;

    // Two threads are in one of their own until both are
    const Both = struct {
        provided: @TypeOf(provided),
        seen: *Seen,
        in: os.atomic.Value(u32) = .init(0),
        bad: os.atomic.Value(u32) = .init(0),

        fn run(b: *@This(), n: u32) void {
            for (0..50) |i| {
                const x = of(n);
                b.provided.table.?.begin(b.provided.self, @ptrCast(&x));
                if (i == 0) {
                    _ = b.in.fetchAdd(1, .acq_rel);
                    while (b.in.load(.acquire) < 2) std.Thread.yield() catch {};
                }
                const got = b.seen.context();
                if (got == null or got.?.bones != n) _ = b.bad.fetchAdd(1, .monotonic);
                b.provided.table.?.end(b.provided.self);
            }
        }
    };
    var both: Both = .{ .provided = provided, .seen = &seen };
    const other = try std.Thread.spawn(.{}, Both.run, .{ &both, 3 });
    both.run(5);
    other.join();
    try testing.expectEqual(0, both.bad.load(.monotonic));
    try testing.expectEqual(0, seen.wrong);
    try testing.expectEqual(100, seen.calls);
    try testing.expectEqual(50 * 3 + 50 * 5, seen.sum);
    try testing.expect(seen.context() == null and !t.table.?.isOn(t.self, T));
    const info = for (t.pipelines()) |x| {
        if (std.mem.eql(u8, x.name.slice(), "Example.Skinning")) break x;
    } else return error.Missing;
    try testing.expectEqual(2, info.atOnce);
    try testing.expectEqual(100, info.rounds);
    // Nothing goes to "the next" of them
    try testing.expect(t.queue(named("Pose"), .on).table == null);
}

test "a round runs its phases in order, one that's provided when it says, and what's inside another is its own" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const one = &h.plugins[0];
    const t = one.phases();
    const checked = try declare(one, skinning);
    defer gone(one, checked);
    var x: Trace = .{};
    inline for (.{ "Pose", "Settle", "Draw" }, .{ "abc", "def", "uvw" }) |name, c| {
        _ = t.before(named(name), x.work(c[0]));
        _ = t.on(named(name), x.work(c[1]));
        _ = t.after(named(name), x.work(c[2]));
    }
    const provided = t.table.?.providePipeline(t.self, typed(checked));
    const draw = t.provide(named("Draw"));
    // Outside of a round it's for nothing
    draw.begin();
    draw.end();
    try testing.expectEqualStrings("", x.got());
    const of: Skinning = .{ .entity = @fromBackingInt(1), .bones = 1 };
    for (0..2) |_| {
        provided.table.?.begin(provided.self, @ptrCast(&of));
        try testing.expectEqualStrings("abcdef", x.got());
        draw.begin();
        try testing.expectEqualStrings("uv", x.got());
        draw.end();
        try testing.expectEqualStrings("w", x.got());
        provided.table.?.end(provided.self);
        try testing.expectEqualStrings("", x.got());
    }
    // One in another, which ends what's open in it
    provided.table.?.begin(provided.self, @ptrCast(&of));
    provided.table.?.begin(provided.self, @ptrCast(&of));
    draw.begin();
    _ = x.got();
    provided.table.?.end(provided.self);
    try testing.expectEqualStrings("w", x.got());
    provided.table.?.end(provided.self);
    try testing.expectEqualStrings("", x.got());
    // One that's never ended is over as its provider goes
    provided.table.?.begin(provided.self, @ptrCast(&of));
    provided.drop();
    try testing.expect(!t.table.?.isOn(t.self, typed(checked)));
}

/// A callback that drops itself the first time it runs.
const Once = struct {
    trace: *Trace,
    self: Skry.Owned = .none,

    fn run(o: *Once) void {
        o.trace.add('o');
        o.self.drop();
        o.trace.add('-');
    }

    fn dropped(o: *Once) void {
        o.trace.dropped();
    }
};

test "a callback dropped from inside itself goes as it returns" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    var x: Trace = .{};
    var once: Once = .{ .trace = &x };
    once.self = t.before(W.DrawUi, .owned(&once, Once.run, Once.dropped));
    const other = t.before(W.DrawUi, x.work('a'));
    h.present();
    h.present();
    try testing.expectEqualStrings("o-.aa", x.got());
    other.drop();
    try testing.expectEqualStrings(".", x.got());
    h.present();
    try testing.expectEqualStrings("", x.got());
}

/// A plugin's task, carried on in the phases it enters.
const Hopper = struct {
    tasks: W.Tasks,
    on: [4]u32 = @splat(0),
    worker: bool = false,
    result: anyerror!void = {},
    done: os.atomic.Value(bool) = .init(false),

    fn run(h: *Hopper) void {
        h.result = h.go();
        h.done.store(true, .release);
    }

    fn go(h: *Hopper) !void {
        h.on[0] = os.thread.currentId();
        try h.tasks.toPhase(W.DrawUi, .before);
        h.on[1] = os.thread.currentId();
        try h.tasks.toPhase(W.Present, .after);
        h.on[2] = os.thread.currentId();
        try h.tasks.toWorker();
        h.worker = h.tasks.isOnWorker();
        @atomicStore(u32, &h.on[3], os.thread.currentId(), .release);
        // Nothing presents from here, so this waits until it's cancelled
        try h.tasks.toPhase(W.DrawUi, .before);
    }

    fn wait(h: *Hopper) void {
        while (!h.done.load(.acquire)) os.thread.sleepMs(1);
    }
};

/// A callback that tries to leave its thread.
const Stayer = struct {
    tasks: W.Tasks,
    result: W.PhaseError.Error!void = error.Cancelled,

    fn run(s: *Stayer) void {
        s.result = s.tasks.toWorker();
    }
};

test "a task carries on in the phases it enters, and is cancelled waiting for one as it unloads" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    const tasks: W.Tasks = .from(&h.plugins[0].tasks);
    var x: Hopper = .{ .tasks = tasks };
    try testing.expect(tasks.spawn(.init(&x, Hopper.run)));
    x.wait();
    try testing.expectError(error.NoFrames, x.result);
    // This thread's told why
    defer Tasks.letGo();
    try testing.expectError(error.CantMove, tasks.toWorker());

    var s: Stayer = .{ .tasks = tasks };
    const callback = t.before(W.DrawUi, .init(&s, Stayer.run));
    h.present();
    try testing.expectError(error.CantMove, s.result);
    callback.drop();

    x = .{ .tasks = tasks };
    try testing.expect(tasks.spawn(.init(&x, Hopper.run)));
    while (@atomicLoad(u32, &x.on[3], .acquire) == 0) {
        h.present();
        os.thread.sleepMs(1);
    }
    const me = os.thread.currentId();
    try testing.expect(x.on[0] != me and x.on[3] != me and x.worker);
    try testing.expectEqual([2]u32{ me, me }, x.on[1..3].*);
    h.plugins[0].unload();
    x.wait();
    try testing.expectError(error.Cancelled, x.result);
}

test "a task waiting for a phase that doesn't come gives up in time" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const tasks: W.Tasks = .from(&h.plugins[0].tasks);
    h.present();
    var x: Entering = .{ .tasks = tasks };
    try testing.expectError(error.TimedOut, tasks.timeout(.init(&x, Entering.run), 10));
    try testing.expectError(error.Cancelled, x.result);
    try testing.expectEqual(0, x.times);
    // The current one isn't the next
    x = .{ .tasks = tasks };
    const g = tasks.group();
    defer g.drop();
    try testing.expect(g.start(.init(&x, Entering.run)));
    var presents: u32 = 0;
    while (@atomicLoad(u32, &x.times, .acquire) < 2) : (presents += 1) {
        h.present();
        os.thread.sleepMs(1);
    }
    try testing.expect(g.wait());
    try x.result;
    try testing.expect(presents >= 2);
}

/// Enters one phase twice.
const Entering = struct {
    tasks: W.Tasks,
    times: u32 = 0,
    result: anyerror!void = {},

    fn run(e: *Entering) void {
        for (0..2) |_| {
            e.result = e.tasks.toPhase(W.DrawUi, .after);
            e.result catch return;
            _ = @atomicRmw(u32, &e.times, .Add, 1, .acq_rel);
        }
    }
};

/// A task that runs work within a phase.
const Within = struct {
    tasks: W.Tasks,
    thread: u32 = 0,
    result: anyerror!void = {},
    done: os.atomic.Value(bool) = .init(false),

    fn run(w: *Within) void {
        w.result = w.tasks.within(W.DrawUi, .before, .init(w, inside));
        w.done.store(true, .release);
    }

    fn inside(w: *Within) void {
        w.thread = os.thread.currentId();
    }
};

test "work runs within a phase and is waited for, and is let go as its plugin unloads, on fibers or threads" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        const tasks: W.Tasks = .from(&h.plugins[0].tasks);
        defer Tasks.letGo();
        h.present();
        var x: Within = .{ .tasks = tasks };
        try testing.expect(tasks.spawn(.init(&x, Within.run)));
        while (!x.done.load(.acquire)) {
            h.present();
            os.thread.sleepMs(1);
        }
        try x.result;
        try testing.expectEqual(os.thread.currentId(), x.thread);
        // This is the phase's own thread
        try testing.expectError(error.CantMove, tasks.within(W.DrawUi, .before, .init(&x, Within.inside)));
        if (!on_fibers) try testing.expectError(error.CantMove, tasks.toPhase(W.DrawUi, .before));

        x = .{ .tasks = tasks };
        try testing.expect(tasks.spawn(.init(&x, Within.run)));
        os.thread.sleepMs(10);
        h.plugins[0].unload();
        while (!x.done.load(.acquire)) os.thread.sleepMs(1);
        try testing.expectError(error.Cancelled, x.result);
        try testing.expectEqual(0, x.thread);
    }
}

test "a call into a plugin, which can't move, posts work within a phase and waits for it" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const tasks: W.Tasks = .from(&h.plugins[0].tasks);
    defer Tasks.letGo();
    h.present();
    var x: Within = .{ .tasks = tasks };
    const Call = struct {
        h: *Harness,
        w: *Within,

        fn run(c: *@This()) void {
            c.h.plugins[0].tasks.runInGame(c.w, Within.run);
        }
    };
    var call: Call = .{ .h = &h, .w = &x };
    const thread = try os.thread.spawn("test", &call, Call.run);
    defer thread.join();
    while (!x.done.load(.acquire)) {
        h.present();
        os.thread.sleepMs(1);
    }
    try x.result;
    try testing.expectEqual(os.thread.currentId(), x.thread);
}

/// A callback that waits until its plugin unloads.
const Waiting = struct {
    tasks: W.Tasks,
    began: os.atomic.Value(bool) = .init(false),
    ended: os.atomic.Value(bool) = .init(false),

    fn run(w: *Waiting) void {
        w.began.store(true, .release);
        _ = w.tasks.sleep(-1);
        os.thread.sleepMs(20);
        w.ended.store(true, .release);
    }
};

test "unloading cancels a callback under way and waits it out" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var w: Waiting = .{ .tasks = .from(&h.plugins[0].tasks) };
    _ = h.phases().before(W.DrawUi, .init(&w, Waiting.run));
    const game = try os.thread.spawn("test", &h, Harness.present);
    while (!w.began.load(.acquire)) os.thread.sleepMs(1);
    h.plugins[0].tasks.cancel();
    h.plugins[0].things.close();
    try testing.expect(w.ended.load(.acquire));
    game.join();
}

/// A callback that runs till it's let go.
const Holding = struct {
    began: os.atomic.Value(bool) = .init(false),
    let_go: os.atomic.Value(bool) = .init(false),
    ended: os.atomic.Value(bool) = .init(false),

    fn run(x: *Holding) void {
        x.began.store(true, .release);
        while (!x.let_go.load(.acquire)) os.thread.sleepMs(1);
        os.thread.sleepMs(20);
        x.ended.store(true, .release);
    }

    fn letGo(x: *Holding) void {
        os.thread.sleepMs(20);
        x.let_go.store(true, .release);
    }
};

test "dropping a callback waits out its running call, and dropping a queue ends what's posted" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = h.phases();
    var x: Holding = .{};
    const callback = t.before(W.DrawUi, .init(&x, Holding.run));
    const game = try os.thread.spawn("test", &h, Harness.present);
    while (!x.began.load(.acquire)) os.thread.sleepMs(1);
    const letter = try os.thread.spawn("test", &x, Holding.letGo);
    callback.drop();
    try testing.expect(x.ended.load(.acquire));
    letter.join();
    game.join();

    var trace: Trace = .{};
    const queue = t.queue(W.DrawUi, .before);
    try testing.expect(queue.post(trace.work('q')));
    queue.drop();
    try testing.expectEqualStrings(".", trace.got());
    h.present();
    try testing.expectEqualStrings("", trace.got());
}

/// Asks again from its first run.
const Asking = struct {
    work: W.AskedWork = .none,
    runs: u32 = 0,

    fn run(x: *Asking) void {
        x.runs += 1;
        if (x.runs == 1) x.work.ask();
    }
};

test "work that's asked for runs once a round, and again if asked for as it runs" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var x: Asking = .{};
    x.work = h.phases().whenAsked(W.DrawUi, .before, .init(&x, Asking.run));
    h.present();
    try testing.expectEqual(0, x.runs);
    x.work.ask();
    x.work.ask();
    h.present();
    try testing.expectEqual(1, x.runs);
    h.present();
    h.present();
    try testing.expectEqual(2, x.runs);
    x.work.ask();
    x.work.drop();
    h.present();
    try testing.expectEqual(2, x.runs);
}

/// A renderer that keeps the game's back buffer, and records its calls as letters.
const Painter = struct {
    trace: Trace = .{},
    frame: W.Frame = .{},
    buffer: ?*Buffer = null,
    thread: u32 = 0,

    const Dxgi = os.sys.Win32.Graphics.Dxgi;
    const Buffer = os.sys.Win32.Graphics.Direct3D11.ID3D11Texture2D;

    pub fn attach(p: *Painter, f: W.Frame) void {
        p.trace.add('a');
        p.frame = f;
    }

    pub fn resizing(p: *Painter) void {
        p.trace.add('r');
        p.letGo();
    }

    pub fn detach(p: *Painter) void {
        p.trace.add('d');
        p.thread = os.thread.currentId();
        p.letGo();
    }

    pub fn drop(p: *Painter) void {
        p.trace.add('.');
    }

    fn letGo(p: *Painter) void {
        if (p.buffer) |b| _ = b.Release();
        p.buffer = null;
    }

    /// Before `DrawUi`, where it's still the frame's.
    fn draw(p: *Painter) void {
        if (p.buffer != null) return;
        const s: *Dxgi.IDXGISwapChain = @ptrFromInt(p.frame.device.get().?.d3d11.swapChain);
        var got: *anyopaque = undefined;
        if (!os.com.ok(s.GetBuffer(0, @constCast(&Buffer.IID), &got))) return;
        p.buffer = @ptrCast(@alignCast(got));
        p.trace.add('p');
    }
};

test "a renderer's told of the device, lets go before a resize, and is detached as its plugin unloads" {
    for ([_]bool{ true, false }) |on_fibers| {
        const game: devices.d3d11.SwapChain = try .create();
        defer game.destroy();
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        try h.display.graphics.start(false, null);
        var p: Painter = .{};
        const g = h.plugins[0].drawing();
        _ = g.render(.from(&p));
        _ = h.phases().before(W.DrawUi, .init(&p, Painter.draw));
        try testing.expect(g.frame() == null);
        try testing.expectEqual(null, g.api());

        game.present();
        try testing.expectEqualStrings("ap", p.trace.got());
        try testing.expectEqual(.d3d11, g.api().?);
        try testing.expectEqual(@intFromPtr(game.swap_chain), g.frame().?.device.get().?.d3d11.swapChain);
        try testing.expectEqual(@intFromPtr(game.device), p.frame.device.get().?.d3d11.device);
        try testing.expectEqual(null, g.chain(1));
        // Which fails while its buffer's held
        try testing.expect(game.resize(128, 96));
        try testing.expectEqualStrings("r", p.trace.got());
        game.present();
        try testing.expectEqualStrings("p", p.trace.got());
        try testing.expectEqual(128, g.frame().?.size.width);
        try testing.expectEqual(1, h.plugins[0].frames().stats().totalFrames);

        // Nothing else presents, so do it here
        h.plugins[0].unload();
        try testing.expectEqualStrings("d.", p.trace.got());
        game.present();
        try testing.expectEqualStrings("", p.trace.got());
        try testing.expect(game.resize(64, 64));
    }
}

test "a renderer given late is attached at the next frame, and detached as it's dropped" {
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    try h.display.graphics.start(false, null);
    game.present();
    var p: Painter = .{};
    const given = h.plugins[0].drawing().render(.from(&p));
    try testing.expectEqualStrings("", p.trace.got());
    game.present();
    game.present();
    try testing.expectEqualStrings("a", p.trace.got());
    given.drop();
    try testing.expectEqualStrings("d.", p.trace.got());
    try testing.expectEqual(os.thread.currentId(), p.thread);
    game.present();
    try testing.expectEqualStrings("", p.trace.got());
}

test "the newest said of the output counts, and the one before comes back as it goes" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const first = h.plugins[0].drawing();
    const second = h.plugins[1].drawing();
    _ = first.hint(.hdr10);
    try testing.expectEqual(.hdr10, gfx.color_space_hint.get().?);
    const newer = second.hint(.scrgb);
    try testing.expectEqual(.scrgb, gfx.color_space_hint.get().?);
    newer.drop();
    try testing.expectEqual(.hdr10, gfx.color_space_hint.get().?);
    _ = second.hint(.srgb);
    h.plugins[0].unload();
    try testing.expectEqual(.srgb, gfx.color_space_hint.get().?);
    // Refused once it's unloading
    try testing.expectEqual(null, first.hint(.hdr10).table);

    _ = second.fullscreen(.{ .borderless = false });
    try testing.expect(!gfx.fullscreen.get().borderless);
    h.plugins[1].unload();
    try testing.expectEqual(null, gfx.color_space_hint.get());
    try testing.expect(gfx.fullscreen.get().borderless);
}

test "frames wait for the lowest limit, before the present or where the newest point is" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const first = h.plugins[0].pacing();
    const second = h.plugins[1].pacing();
    try testing.expectEqual(null, first.limit(0).table);
    try testing.expectEqual(null, first.limit(std.math.nan(f64)).table);
    try testing.expectEqual(null, first.current());
    _ = first.limit(100);
    const lower = second.limit(50);
    try testing.expectEqual(50, first.current().?);
    lower.drop();
    try testing.expectEqual(100, first.current().?);

    const p = &h.display.graphics.pacing;
    const step = 10 * std.time.ns_per_ms;
    p.beforePresent();
    var start = os.time.nanos();
    for (0..3) |_| p.beforePresent();
    try testing.expect(os.time.nanos() - start >= 2 * step);

    // Only the newest point waits, and presents don't
    const older = first.point();
    const newest = second.point();
    const due = p.beat.due;
    p.beforePresent();
    older.wait();
    try testing.expectEqual(due, p.beat.due);
    newest.wait();
    try testing.expect(p.beat.due != due);
    newest.drop();
    start = p.beat.due;
    older.wait();
    try testing.expect(p.beat.due != start);
    older.drop();
    h.plugins[0].unload();
    try testing.expectEqual(null, second.current());
}

test "frames that start late are held after the present, and still on time" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const pacing = h.plugins[0].pacing();
    const p = &h.display.graphics.pacing;
    _ = pacing.limit(100);
    try testing.expectEqual(null, pacing.queue(0).table);
    _ = pacing.queue(3);
    const fewer = pacing.queue(1);
    try testing.expectEqual(1, p.queued().?);
    fewer.drop();
    try testing.expectEqual(3, p.queued().?);
    const late = pacing.startLate();
    // Not till it knows how long they take
    for (0..33) |_| {
        p.beforePresent();
        p.afterPresent();
    }
    p.beforePresent();
    const start = os.time.nanos();
    p.afterPresent();
    const held = os.time.nanos() - start;
    try testing.expect(held > 3 * std.time.ns_per_ms and held < 40 * std.time.ns_per_ms);
    late.drop();
    p.beforePresent();
    p.afterPresent();
    try testing.expectEqual(0, p.started);
}

/// What `read` gives once the game's shown a frame.
fn readSeen(g: W.Graphics, game: devices.d3d11.SwapChain, handle: u64) W.CaptureError.Error!W.Image {
    const reading = g.read(.{ .handle = handle, .seen = true, .largest = 16 });
    while (!reading.settled()) {
        game.present();
        os.thread.sleepMs(1);
    }
    return rt.await(testing.io, reading) catch |err| @errorCast(err);
}

test "a texture is read until the game frees it, and what's marked and saved ends with its plugin" {
    const D = os.sys.Win32.Graphics.Direct3D11;
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    try testing.expect(g.markTexture(1, .hide).table == null);
    try h.display.graphics.start(false, null);
    game.present();
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 64, .Height = 32, .MipLevels = 0, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var texture: *D.ID3D11Texture2D = undefined;
    try testing.expect(os.com.ok(game.device.CreateTexture2D(&desc, null, @ptrCast(&texture))));
    const handle = @intFromPtr(texture);
    const small = try readSeen(g, game, handle);
    try testing.expectEqual(W.ImageInfo{ .size = .{ .width = 16, .height = 8 }, .format = .r8g8b8a8_unorm, .levels = 5 }, small.info());
    small.drop();
    const marked = g.markTexture(handle, .highlight);
    try testing.expectEqual(handle, gfx.Resources.getMarked().?.what.texture);
    marked.drop();
    try testing.expectEqual(null, gfx.Resources.getMarked());
    _ = texture.Release();
    try testing.expectError(error.Failed, readSeen(g, game, handle));

    const code = gpu.flat_shader;
    var shader: *D.ID3D11PixelShader = undefined;
    try testing.expect(os.com.ok(game.device.CreatePixelShader(@constCast(code.ptr), code.len, null, &shader)));
    defer _ = shader.Release();
    const hash = g.shaders()[0].hash;
    try testing.expectEqual(null, g.shaderCode(hash));
    _ = g.saveShaders();
    var again: *D.ID3D11PixelShader = undefined;
    try testing.expect(os.com.ok(game.device.CreatePixelShader(@constCast(code.ptr), code.len, null, &again)));
    defer _ = again.Release();
    const saved = g.shaderCode(hash).?;
    try testing.expectEqualSlices(u8, code, saved.bytes.slice());
    saved.owner.drop();
    try testing.expect(g.markShader(g.shaders()[0], .hide).table != null);
    h.plugins[0].unload();
    try testing.expectEqual(null, gfx.Resources.getMarked());
    try testing.expect(!gfx.Resources.saving.load(.monotonic));
}

test "what the game makes is listed, and its draws are counted while a plugin asks" {
    const D = os.sys.Win32.Graphics.Direct3D11;
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    try testing.expectEqual(0, g.textures().len);
    try h.display.graphics.start(false, null);
    game.present();
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 48, .Height = 24, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var texture: *D.ID3D11Texture2D = undefined;
    try testing.expect(os.com.ok(game.device.CreateTexture2D(&desc, null, @ptrCast(&texture))));
    defer _ = texture.Release();
    const found = for (g.textures()) |t| {
        if (t.handle == @intFromPtr(texture)) break t;
    } else return error.NotListed;
    try testing.expectEqual(48, found.size.width);

    const asked = g.countUses();
    game.present();
    game.context.Draw(3, 0);
    game.present();
    try testing.expectEqual(1, g.calls().draws);
    asked.drop();
    game.present();
    game.context.Draw(3, 0);
    game.present();
    try testing.expectEqual(0, g.calls().draws);
    _ = g.countUses();
    try testing.expect(gfx.Resources.counting.load(.monotonic));
    h.plugins[0].unload();
    try testing.expect(!gfx.Resources.counting.load(.monotonic));
}
