const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const usage = @import("lib_usage");
const presents = @import("host_gpu").presents;
const host_gpu = @import("host_gpu");
const lib_gpu = @import("lib_gpu");
const rt = @import("skry_rt_zig");
const devices = @import("lib_devices");
const wraith = @import("wraith");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const Log = @import("shared_log");
const Tasks = @import("../Tasks.zig");
const Graphics = @import("Graphics.zig");
const Harness = @import("../Harness.zig");
const Images = @import("Images.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const testing = std.testing;

/// Draws on fake D3D11 and Vulkan devices, pressing F8 on each. With `drawTillHopped` after, each logs `drawn_lines`.
pub fn drawFrames(g: *Graphics) void {
    const router = g.input.?.router();
    const frames = [_]presents.Frame{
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
    // One that comes again outside starts a round, and the next update still runs once
    camera.begin();
    camera.end();
    try testing.expectEqualStrings("bcd", x.got());
    update.begin();
    try testing.expectEqualStrings("uv", x.got());
    update.end();
    try testing.expectEqualStrings("wrst", x.got());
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

/// A plugin's task that has work run in two phases, then waits for one that never comes.
const Hopper = struct {
    tasks: W.Tasks,
    on: [4]u32 = @splat(0),
    late: u32 = 0,
    worker: bool = false,
    result: anyerror!void = {},
    done: os.atomic.Value(bool) = .init(false),

    fn run(h: *Hopper) void {
        h.result = h.go();
        h.done.store(true, .release);
    }

    fn go(h: *Hopper) !void {
        h.on[0] = os.thread.currentId();
        try h.tasks.within(W.DrawUi, .before, .init(&h.on[1], note));
        try h.tasks.within(W.Present, .after, .init(&h.on[2], note));
        h.worker = h.tasks.isOnWorker();
        @atomicStore(u32, &h.on[3], os.thread.currentId(), .release);
        // Nothing presents from here, so this waits until it's cancelled
        try h.tasks.within(W.DrawUi, .before, .init(&h.late, note));
    }

    fn note(on: *u32) void {
        on.* = os.thread.currentId();
    }

    fn wait(h: *Hopper) void {
        while (!h.done.load(.acquire)) os.thread.sleepMs(1);
    }
};

/// A callback that waits for the phase it's in.
const Stayer = struct {
    tasks: W.Tasks,
    result: W.PhaseError.Error!void = error.Cancelled,

    fn run(s: *Stayer) void {
        s.result = s.tasks.within(W.DrawUi, .after, .init(s, never));
    }

    fn never(_: *Stayer) void {
        unreachable;
    }
};

test "a task has work run in phases and comes back, and is cancelled waiting for one as it unloads" {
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

    var s: Stayer = .{ .tasks = tasks };
    const callback = t.before(W.DrawUi, .init(&s, Stayer.run));
    h.present();
    try testing.expectError(error.Deadlock, s.result);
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
    try testing.expectEqual(0, x.late);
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
    var count: u32 = 0;
    while (@atomicLoad(u32, &x.times, .acquire) < 2) : (count += 1) {
        h.present();
        os.thread.sleepMs(1);
    }
    try testing.expect(g.wait());
    try x.result;
    try testing.expect(count >= 2);
}

/// Waits for one phase twice.
const Entering = struct {
    tasks: W.Tasks,
    times: u32 = 0,
    result: anyerror!void = {},

    fn run(e: *Entering) void {
        for (0..2) |_| {
            e.result = e.tasks.within(W.DrawUi, .after, .init(e, nothing));
            e.result catch return;
            _ = @atomicRmw(u32, &e.times, .Add, 1, .acq_rel);
        }
    }

    fn nothing(_: *Entering) void {}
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
        try testing.expectError(error.Deadlock, tasks.within(W.DrawUi, .before, .init(&x, Within.inside)));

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

test "a D3D10 game's frame is captured and taken, and its live picture follows, by its own present" {
    try capturedOn(.d3d10);
}

test "a D3D8 game's frame is captured and taken, and its live picture follows, by its own present" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    try capturedOn(.d3d8);
}

test "a D3D9 game's frame is captured and taken, and its live picture follows, by its own present" {
    try capturedOn(.d3d9);
}

test "a D3D11 game's frame is captured and taken, and its live picture follows, by its own present" {
    try capturedOn(.d3d11);
}

test "an OpenGL game's frame is captured and taken, and its live picture follows, by its own present" {
    try capturedOn(.opengl);
}

test "a Vulkan game's frame is captured and taken, and its live picture follows, by its own present" {
    try capturedOn(.vulkan);
}

fn capturedOn(api: devices.Game.Api) !void {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    // Loaded first, as a game's would be
    var game: devices.Game = try .createOrSkip(api);
    defer game.destroy();
    // Windows' own OpenGL can't
    if (api == .opengl and !lib_gpu.opengl.canShare()) return error.SkipZigTest;
    try h.display.graphics.start(false, null);
    const Step = struct {
        fn go(on: *devices.Game) !void {
            try on.paint(.{ 0, 0, 1, 1 });
            try on.present();
            os.thread.sleepMs(1);
        }
    };
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (g.frame() == null) {
        try testing.expect(os.time.nanos() < until);
        try Step.go(&game);
    }
    const capturing = g.capture(false);
    while (!capturing.settled()) {
        try testing.expect(os.time.nanos() < until);
        try Step.go(&game);
    }
    const picture = try rt.await(testing.io, capturing);
    defer picture.drop();
    try testing.expectEqual(g.frame().?.size, picture.info().size);
    const swaps = picture.info().format == .b8g8r8a8_unorm or picture.info().format == .b8g8r8a8_srgb;
    const want: [4]u8 = if (swaps) .{ 255, 0, 0, 255 } else .{ 0, 0, 255, 255 };
    try testing.expectEqual(want, picture.pixels()[0..4].*);

    const taking = g.takeFrame(.{ .pictures = true, .spots = true });
    while (!taking.settled()) {
        try testing.expect(os.time.nanos() < until);
        try Step.go(&game);
    }
    const drawn = try rt.await(testing.io, taking);
    defer drawn.drop();
    try testing.expectEqual(1, drawn.passes().len);
    try testing.expectEqual(.clear, drawn.commands()[0].kind);
    const into = drawn.passes()[0].targets.slice()[0];
    try testing.expectEqual(g.frame().?.size, into.size);
    try testing.expect(into.format.slice().len != 0);
    {
        const target = into.handle;
        try testing.expect(drawn.previewAfter(0, 7, 64).table == null);
        const small = drawn.previewAfter(0, target, 64);
        defer small.drop();
        while (small.size().x == 0) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        // It can be read whole after
        const left = drawn.readAfter(0, target);
        while (!left.settled()) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        const whole = try rt.await(testing.io, left);
        defer whole.drop();
        try testing.expectEqual(want, whole.pixels()[0..4].*);

        try testing.expect(drawn.viewAfter(0, 7).table == null);
        for ([_]W.TextureView{ drawn.viewAfter(0, target), drawn.view() }) |view| {
            defer view.drop();
            while (view.info() == null) {
                try testing.expect(os.time.nanos() < until);
                try testing.expectEqualStrings("", view.problem());
                previewOf(view).ask();
                try Step.go(&game);
            }
            try testing.expectEqual(g.frame().?.size, view.info().?.size);
        }
        const finishing = drawn.read();
        while (!finishing.settled()) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        const finished = try rt.await(testing.io, finishing);
        defer finished.drop();
        try testing.expectEqual(want, finished.pixels()[0..4].*);
    }
    {
        const again = g.takeFrame(.{ .pictures = true, .scale = .from(0.5) });
        while (!again.settled()) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        const scaled = try rt.await(testing.io, again);
        defer scaled.drop();
        const left = scaled.readAfter(0, scaled.passes()[0].targets.slice()[0].handle);
        while (!left.settled()) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        const half = try rt.await(testing.io, left);
        defer half.drop();
        const all = g.frame().?.size;
        try testing.expectEqual(@max(all.width, all.height) / 2, @max(half.info().size.width, half.info().size.height));
        // Its format's its own by now
        try testing.expect(half.info().format == .r8g8b8a8_unorm or half.info().format == .r8g8b8a8_srgb);
        try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, half.pixels()[0..4].*);
    }
    // It only clears
    try testing.expect(!drawn.hasSpots());

    // Vulkan's command pool was there first, so its queue isn't known, and D3D8 can't tell
    var is_timed = api == .vulkan or api == .d3d8 or drawn.passes()[0].nanos.get() != null;
    // The card says so where its clock changed meanwhile, which another isn't likely to see
    while (!is_timed) {
        const again = g.takeFrame(.{});
        while (!again.settled()) {
            try testing.expect(os.time.nanos() < until);
            try Step.go(&game);
        }
        const other = try rt.await(testing.io, again);
        defer other.drop();
        is_timed = other.passes()[0].nanos.get() != null;
    }

    const live = g.live("game");
    defer live.drop();
    while (live.size() == null) {
        try testing.expect(os.time.nanos() < until);
        try Step.go(&game);
        try testing.expectEqualStrings("", live.stats().problem.slice());
    }
    try testing.expectEqual(g.frame().?.size.width, live.size().?.width);
}

fn previewOf(view: W.TextureView) *lib_gpu.Views.View {
    return @as(*@import("TextureView.zig"), @ptrCast(@alignCast(view.self))).of[0].?;
}

test "a stopped frame tells which of a D3D11 game's draws wrote any spot" {
    try spottedOn(.d3d11);
}

test "a stopped frame tells which of a D3D12 game's draws wrote any spot" {
    try spottedOn(.d3d12);
}

test "a stopped frame tells which of a Vulkan game's draws wrote any spot" {
    try spottedOn(.vulkan);
}

test "a stopped frame tells which of an OpenGL game's draws wrote any spot" {
    try spottedOn(.opengl);
}

/// Draws the left half, then all of it.
const Halves = union(enum) {
    const D11 = os.sys.Win32.Graphics.Direct3D11;
    const D12 = os.sys.Win32.Graphics.Direct3D12;
    const dxbc = lib_gpu.shaders.dxbc;

    d3d11: struct { vs: *D11.ID3D11VertexShader, ps: *D11.ID3D11PixelShader, scissor: *D11.ID3D11RasterizerState },
    d3d12: struct { root: *D12.ID3D12RootSignature, state: *D12.ID3D12PipelineState },
    vulkan: Drawer,
    opengl,

    const Drawer = struct {
        const Vk = V.Vk;
        const V = devices.vulkan;

        game: *V.Game,
        pass: Vk.VkRenderPass,
        layout: Vk.VkPipelineLayout,
        pipeline: Vk.VkPipeline,

        fn init(game: *V.Game) !Drawer {
            const spirv = lib_gpu.shaders.spirv;
            var d: Drawer = .{ .game = game, .pass = try game.makePass(), .layout = undefined, .pipeline = undefined };
            var info: Vk.VkPipelineLayoutCreateInfo = .{};
            try V.check(game.fns.vkCreatePipelineLayout(game.device, &info, null, &d.layout));
            game.sets_views = true;
            d.pipeline = try game.makePipeline(testing.allocator, d.pass, d.layout, spirv.vsWhole, spirv.psFlat);
            return d;
        }

        fn deinit(d: *const Drawer) void {
            d.game.waitIdle();
            d.game.fns.vkDestroyPipeline(d.game.device, d.pipeline, null);
            d.game.fns.vkDestroyPipelineLayout(d.game.device, d.layout, null);
            d.game.fns.vkDestroyRenderPass(d.game.device, d.pass, null);
        }

        /// As far as `right`.
        const Cut = struct {
            game: *V.Game,
            right: u32,

            pub fn bind(c: @This(), commands: Vk.VkCommandBuffer) void {
                const size = c.game.extent;
                var port: Vk.VkViewport = .{ .width = @floatFromInt(size.width), .height = @floatFromInt(size.height), .maxDepth = 1 };
                var cut: Vk.VkRect2D = .{ .extent = .{ .width = c.right, .height = size.height } };
                c.game.fns.vkCmdSetViewport(commands, 0, 1, &port);
                c.game.fns.vkCmdSetScissor(commands, 0, 1, &cut);
            }
        };
    };

    fn on(game: *devices.Game) !Halves {
        switch (game.on) {
            .d3d11 => |x| {
                var vs: *D11.ID3D11VertexShader = undefined;
                try testing.expect(os.com.ok(x.device.CreateVertexShader(@constCast(dxbc.vsWhole.ptr), dxbc.vsWhole.len, null, &vs)));
                var ps: *D11.ID3D11PixelShader = undefined;
                try testing.expect(os.com.ok(x.device.CreatePixelShader(@constCast(dxbc.psFlat.ptr), dxbc.psFlat.len, null, &ps)));
                var desc: D11.D3D11_RASTERIZER_DESC = .{ .FillMode = .D3D11_FILL_SOLID, .CullMode = .D3D11_CULL_NONE, .ScissorEnable = os.sys.of(true) };
                var scissor: *D11.ID3D11RasterizerState = undefined;
                try testing.expect(os.com.ok(x.device.CreateRasterizerState(&desc, &scissor)));
                return .{ .d3d11 = .{ .vs = vs, .ps = ps, .scissor = scissor } };
            },
            .d3d12 => |x| {
                const Direct3D = os.sys.Win32.Graphics.Direct3D;
                var blob: *Direct3D.ID3DBlob = undefined;
                var root_desc: D12.D3D12_ROOT_SIGNATURE_DESC = .{};
                try testing.expect(os.com.ok(D12.D3D12SerializeRootSignature(&root_desc, .D3D_ROOT_SIGNATURE_VERSION_1, &blob, null)));
                defer os.com.release(blob);
                var out: *anyopaque = undefined;
                try testing.expect(os.com.ok(x.device.CreateRootSignature(0, blob.GetBufferPointer().?, blob.GetBufferSize(), @constCast(&D12.ID3D12RootSignature.IID), &out)));
                const root: *D12.ID3D12RootSignature = @ptrCast(@alignCast(out));
                var desc: D12.D3D12_GRAPHICS_PIPELINE_STATE_DESC = .{
                    .pRootSignature = root,
                    .VS = .{ .pShaderBytecode = @constCast(dxbc.vsWhole.ptr), .BytecodeLength = dxbc.vsWhole.len },
                    .PS = .{ .pShaderBytecode = @constCast(dxbc.psFlat.ptr), .BytecodeLength = dxbc.psFlat.len },
                    .SampleMask = 0xFFFFFFFF,
                    .RasterizerState = .{ .FillMode = .D3D12_FILL_MODE_SOLID, .CullMode = .D3D12_CULL_MODE_NONE },
                    .PrimitiveTopologyType = .D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
                    .NumRenderTargets = 1,
                    .SampleDesc = .{ .Count = 1 },
                };
                desc.RTVFormats[0] = .DXGI_FORMAT_R8G8B8A8_UNORM;
                desc.BlendState.RenderTarget[0].RenderTargetWriteMask = 15;
                try testing.expect(os.com.ok(x.device.CreateGraphicsPipelineState(&desc, @constCast(&D12.ID3D12PipelineState.IID), &out)));
                return .{ .d3d12 = .{ .root = root, .state = @ptrCast(@alignCast(out)) } };
            },
            .vulkan => |*x| return .{ .vulkan = try .init(x) },
            .opengl => return .opengl,
            else => unreachable,
        }
    }

    fn deinit(h: Halves) void {
        switch (h) {
            .vulkan => |*x| x.deinit(),
            .opengl => {},
            inline else => |x| inline for (@typeInfo(@TypeOf(x)).@"struct".field_names) |name| os.com.release(@field(x, name)),
        }
    }

    fn go(h: Halves, game: *devices.Game, size: @import("lib_math").Size) !void {
        try game.paint(.{ 0, 0, 1, 1 });
        switch (h) {
            .d3d11 => |x| {
                const c = game.on.d3d11.context;
                var target = try game.on.d3d11.target();
                defer os.com.release(target);
                c.OMSetRenderTargets(1, @ptrCast(&target), null);
                var port: D11.D3D11_VIEWPORT = .{ .Width = @floatFromInt(size.width), .Height = @floatFromInt(size.height), .MaxDepth = 1 };
                c.RSSetViewports(1, @ptrCast(&port));
                c.RSSetState(x.scissor);
                c.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
                c.VSSetShader(x.vs, null, 0);
                c.PSSetShader(x.ps, null, 0);
                for ([_]u32{ size.width / 2, size.width }) |right| {
                    var rect: os.sys.Win32.Foundation.RECT = .{ .left = 0, .top = 0, .right = @intCast(right), .bottom = @intCast(size.height) };
                    c.RSSetScissorRects(1, @ptrCast(&rect));
                    c.Draw(3, 0);
                }
            },
            .d3d12 => |x| try game.on.d3d12.drawAcross(x.state, x.root, null, &.{ 0.5, 1 }),
            .opengl => {
                const Gl = os.sys.Win32.Graphics.OpenGL;
                const gl = devices.opengl.wgl;
                const corners = [_]f32{ -1, -1, 3, -1, -1, 3 };
                gl("glViewport").?(0, 0, @intCast(size.width), @intCast(size.height));
                gl("glEnableClientState").?(Gl.GL_VERTEX_ARRAY);
                gl("glVertexPointer").?(2, Gl.GL_FLOAT, 0, @constCast(&corners));
                gl("glEnable").?(Gl.GL_SCISSOR_TEST);
                // Not its bottom quarter, as its rows go up
                gl("glScissor").?(0, @intCast(size.height / 4), @intCast(size.width / 2), @intCast(size.height));
                gl("glDrawArrays").?(Gl.GL_TRIANGLES, 0, 3);
                gl("glDisable").?(Gl.GL_SCISSOR_TEST);
                gl("glDrawArrays").?(Gl.GL_TRIANGLES, 0, 3);
            },
            .vulkan => |x| for ([_]u32{ size.width / 2, size.width }) |right| try x.game.drawWith(x.pipeline, x.pass, Drawer.Cut{ .game = x.game, .right = right }),
        }
        try game.present();
        os.thread.sleepMs(1);
    }
};

fn spottedOn(api: devices.Game.Api) !void {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    var game: devices.Game = try .createOrSkip(api);
    defer game.destroy();
    if (api == .opengl and !lib_gpu.opengl.canShare()) return error.SkipZigTest;
    try h.display.graphics.start(false, null);
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    // Its device was there first, and is only known from a frame
    while (g.frame() == null) {
        try testing.expect(os.time.nanos() < until);
        try game.paint(.{ 0, 0, 1, 1 });
        try game.present();
        os.thread.sleepMs(1);
    }
    const halves: Halves = try .on(&game);
    defer halves.deinit();
    const Step = struct {
        game: *devices.Game,
        g: W.Graphics,
        halves: Halves,

        fn go(x: *const @This()) !void {
            try x.halves.go(x.game, x.g.frame().?.size);
        }
    };
    const step: Step = .{ .game = &game, .g = g, .halves = halves };
    // The rest have too little, so they're taken again
    for ([_]?lib_gpu.Lists.Room{ null, .{ .entries = 1 }, .{ .heads = 1 } }) |room| {
        errdefer std.debug.print("room for {any}\n", .{room});
        if (room) |x| h.display.graphics.reads.spots_room = x;
        const taking = g.takeFrame(.{ .spots = true });
        while (!taking.settled()) {
            try testing.expect(os.time.nanos() < until);
            try step.go();
        }
        const drawn = rt.await(testing.io, taking) catch |err| {
            std.debug.print("{t}: {s}\n", .{ err, rt.explanation(h.runtime, err) });
            return err;
        };
        defer drawn.drop();
        try testing.expect(drawn.hasSpots());
        for ([_]struct { f32, f32, W.Drew }{ .{ 0.25, 0.5, .yes }, .{ 0.75, 0.5, .no }, .{ 0.25, 0.9, if (api == .opengl) .no else .yes } }) |case| {
            const asking = drawn.drewAt(.{ .x = case[0], .y = case[1] });
            while (!asking.settled()) {
                try testing.expect(os.time.nanos() < until);
                try step.go();
            }
            const drew = try rt.await(testing.io, asking);
            var seen: usize = 0;
            for (drawn.commands(), drew) |*c, is| {
                if (c.kind != .draw) continue;
                try testing.expectEqual(if (seen == 0) case[2] else .yes, is);
                seen += 1;
            }
            try testing.expectEqual(2, seen);
        }
        const now = h.display.graphics.reads.spots_room;
        if (room) |x| try testing.expect(now.entries > x.entries or now.heads > x.heads);
    }
}

test "draws are told of in a picture that's stretched to the screen" {
    const D = os.sys.Win32.Graphics.Direct3D11;
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    var game: devices.Game = try .create(.d3d11);
    defer game.destroy();
    try h.display.graphics.start(false, null);
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (g.frame() == null) {
        try testing.expect(os.time.nanos() < until);
        try game.present();
        os.thread.sleepMs(1);
    }
    const screen = g.frame().?.size;
    const wide: @TypeOf(screen) = .{ .width = screen.width * 3, .height = screen.height };
    const halves: Halves = try .on(&game);
    defer halves.deinit();
    const device = game.on.d3d11.device;
    var texture: *D.ID3D11Texture2D = undefined;
    var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = wide.width, .Height = wide.height, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true } };
    try testing.expect(os.com.ok(device.CreateTexture2D(&desc, null, &texture)));
    defer os.com.release(texture);
    var into: *D.ID3D11RenderTargetView = undefined;
    try testing.expect(os.com.ok(device.CreateRenderTargetView(@ptrCast(texture), null, &into)));
    defer os.com.release(into);
    var from: *D.ID3D11ShaderResourceView = undefined;
    try testing.expect(os.com.ok(device.CreateShaderResourceView(@ptrCast(texture), null, &from)));
    defer os.com.release(from);
    var stretch: *D.ID3D11PixelShader = undefined;
    const Fxc = os.sys.Win32.Graphics.Direct3D.Fxc;
    const source = "Texture2D from; float4 main(float4 at : SV_Position) : SV_Target { return from.Load(int3(at.xy, 0)); }";
    var code: *os.sys.Win32.Graphics.Direct3D.ID3DBlob = undefined;
    try testing.expect(os.com.ok(Fxc.D3DCompile(@constCast(source.ptr), source.len, null, null, null, "main", "ps_4_0", 0, 0, @ptrCast(&code), null)));
    defer os.com.release(code);
    try testing.expect(os.com.ok(device.CreatePixelShader(code.GetBufferPointer().?, code.GetBufferSize(), null, &stretch)));
    defer os.com.release(stretch);
    const Step = struct {
        game: *devices.Game,
        halves: Halves,
        screen: @import("lib_math").Size,
        wide: @import("lib_math").Size,
        into: *D.ID3D11RenderTargetView,
        from: *D.ID3D11ShaderResourceView,
        stretch: *D.ID3D11PixelShader,

        /// Its left third, all of it, then that on the screen.
        fn go(x: *const @This()) !void {
            const c = x.game.on.d3d11.context;
            const its = &x.halves.d3d11;
            c.RSSetState(its.scissor);
            c.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            c.VSSetShader(its.vs, null, 0);
            c.PSSetShader(its.ps, null, 0);
            c.OMSetRenderTargets(1, @ptrCast(@constCast(&x.into)), null);
            draw(c, x.wide, x.screen.width);
            draw(c, x.wide, x.wide.width);
            var target = try x.game.on.d3d11.target();
            defer os.com.release(target);
            c.OMSetRenderTargets(1, @ptrCast(&target), null);
            c.PSSetShader(x.stretch, null, 0);
            c.PSSetShaderResources(0, 1, @ptrCast(@constCast(&x.from)));
            draw(c, x.screen, x.screen.width);
            var nothing: ?*D.ID3D11ShaderResourceView = null;
            c.PSSetShaderResources(0, 1, @ptrCast(&nothing));
            try x.game.present();
            os.thread.sleepMs(1);
        }

        fn draw(c: *D.ID3D11DeviceContext, size: @import("lib_math").Size, right: u32) void {
            var port: D.D3D11_VIEWPORT = .{ .Width = @floatFromInt(size.width), .Height = @floatFromInt(size.height), .MaxDepth = 1 };
            c.RSSetViewports(1, @ptrCast(&port));
            var rect: os.sys.Win32.Foundation.RECT = .{ .left = 0, .top = 0, .right = @intCast(right), .bottom = @intCast(size.height) };
            c.RSSetScissorRects(1, @ptrCast(&rect));
            c.Draw(3, 0);
        }
    };
    const step: Step = .{ .game = &game, .halves = halves, .screen = screen, .wide = wide, .into = into, .from = from, .stretch = stretch };
    const taking = g.takeFrame(.{ .spots = true });
    while (!taking.settled()) {
        try testing.expect(os.time.nanos() < until);
        try step.go();
    }
    const drawn = try rt.await(testing.io, taking);
    defer drawn.drop();
    try testing.expectEqualSlices(@TypeOf(screen), &.{ screen, wide }, drawn.sizes());
    for ([_]struct { f32, W.Drew }{ .{ 0.2, .yes }, .{ 0.5, .no } }) |case| {
        const asking = drawn.drewAt(.{ .x = case[0], .y = 0.5 });
        while (!asking.settled()) {
            try testing.expect(os.time.nanos() < until);
            try step.go();
        }
        try testing.expectEqualSlices(W.Drew, &.{ case[1], .yes, .yes }, try rt.await(testing.io, asking));
    }
}

test "a small picture of a D3D10 or D3D11 game's texture is drawn while it's asked for, again once it's written" {
    try previewedOn(.d3d10);
    try previewedOn(.d3d11);
}

fn previewedOn(comptime api: devices.Game.Api) !void {
    const D = if (api == .d3d10) os.sys.Win32.Graphics.Direct3D10 else os.sys.Win32.Graphics.Direct3D11;
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    var game: devices.Game = try .create(api);
    defer game.destroy();
    try h.display.graphics.start(false, null);
    try game.present();
    const device = @field(game.on, @tagName(api)).device;
    const Texture = if (api == .d3d10) D.ID3D10Texture2D else D.ID3D11Texture2D;
    var texture: *Texture = undefined;
    if (api == .d3d10) {
        var desc: D.D3D10_TEXTURE2D_DESC = .{ .Width = 64, .Height = 32, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = @intCast(@backingInt(D.D3D10_BIND_FLAG.D3D10_BIND_SHADER_RESOURCE)) };
        try testing.expect(os.com.ok(device.CreateTexture2D(&desc, null, &texture)));
    } else {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 64, .Height = 32, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
        try testing.expect(os.com.ok(device.CreateTexture2D(&desc, null, &texture)));
    }
    var is_freed = false;
    defer if (!is_freed) os.com.release(texture);

    const picture = g.preview(@intFromPtr(texture), 16);
    try testing.expectEqual(0, picture.size().x);
    const x: *lib_gpu.Views.View = @ptrCast(@alignCast(picture.self));
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    var first: ?u32 = null;
    while (true) {
        try testing.expect(os.time.nanos() < until);
        if (picture.size().x != 0) x.ask();
        try game.present();
        os.thread.sleepMs(1);
        const s = x.take() orelse continue;
        defer s.release();
        if (first) |number| {
            if (s.number != number) break;
            continue;
        }
        first = s.number;
        try testing.expectEqual(16, picture.size().x);
        try testing.expectEqual(8, picture.size().y);
        const pixels: [64 * 32]u32 = @splat(0xFF00FF00);
        const into = if (api == .d3d10) device else game.on.d3d11.context;
        into.UpdateSubresource(@ptrCast(texture), 0, null, @constCast(&pixels), 64 * 4, 0);
    }
    // One the game's freed stays as it last was
    os.com.release(texture);
    is_freed = true;
    try game.present();
    const last = x.take();
    try testing.expect(last != null);
    last.?.release();
    // Its plugin drops it as it unloads
    h.plugins[0].unload();
    try game.present();
    try testing.expectEqual(0, h.display.graphics.views.load(.acquire).?.all.items.len);
}

test "what a taken frame only reads is the game's own, whole, till that's written" {
    const D = os.sys.Win32.Graphics.Direct3D11;
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    var game: devices.Game = try .create(.d3d11);
    defer game.destroy();
    try h.display.graphics.start(false, null);
    try game.present();
    const on = game.on.d3d11;
    var both: [2]*D.ID3D11Texture2D = undefined;
    const green: [256 * 128]u32 = @splat(0xFF00FF00);
    for (&both) |*to| {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 256, .Height = 128, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
        try testing.expect(os.com.ok(on.device.CreateTexture2D(&desc, null, to)));
        on.context.UpdateSubresource(@ptrCast(to.*), 0, null, @constCast(&green), 256 * 4, 0);
    }
    defer for (both) |x| os.com.release(x);
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    const Step = struct {
        on: *devices.Game,
        both: [2]*D.ID3D11Texture2D,
        until: u64,

        fn go(s: @This()) !void {
            try testing.expect(os.time.nanos() < s.until);
            s.on.on.d3d11.context.CopyResource(@ptrCast(s.both[1]), @ptrCast(s.both[0]));
            try s.on.paint(.{ 0, 0, 1, 1 });
            try s.on.present();
            os.thread.sleepMs(1);
        }
    };
    const step: Step = .{ .on = &game, .both = both, .until = until };
    while (g.frame() == null) try step.go();
    const size = g.frame().?.size;
    const taking = g.takeFrame(.{ .pictures = true, .scale = .from(32.0 / @as(f32, @floatFromInt(@max(size.width, size.height)))) });
    while (!taking.settled()) try step.go();
    const drawn = try rt.await(testing.io, taking);
    defer drawn.drop();
    // What it copies into is written, so that's never the game's
    for ([_]bool{ true, false }) |is_live| {
        for (both, [_]u32{ if (is_live) 256 else 32, 32 }) |texture, wide| {
            const reading = drawn.readAfter(0, @intFromPtr(texture));
            while (!reading.settled()) try step.go();
            const image = try rt.await(testing.io, reading);
            defer image.drop();
            try testing.expectEqual(wide, image.info().size.width);
            try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, image.pixels()[0..4].*);
            const view = drawn.viewAfter(0, @intFromPtr(texture));
            defer view.drop();
            const x = previewOf(view);
            while (true) {
                x.ask();
                try step.go();
                const s = x.take() orelse continue;
                defer s.release();
                try testing.expectEqual(wide, s.of.size[0]);
                break;
            }
        }
        const red: [256 * 128]u32 = @splat(0xFF0000FF);
        on.context.UpdateSubresource(@ptrCast(both[0]), 0, null, @constCast(&red), 256 * 4, 0);
    }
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
    try testing.expectEqual(.hdr10, presents.color_space_hint.get().?);
    const newer = second.hint(.scrgb);
    try testing.expectEqual(.scrgb, presents.color_space_hint.get().?);
    newer.drop();
    try testing.expectEqual(.hdr10, presents.color_space_hint.get().?);
    _ = second.hint(.srgb);
    h.plugins[0].unload();
    try testing.expectEqual(.srgb, presents.color_space_hint.get().?);
    // Refused once it's unloading
    try testing.expectEqual(null, first.hint(.hdr10).table);

    _ = second.fullscreen(.{ .borderless = false });
    try testing.expect(!presents.fullscreen.get().borderless);
    h.plugins[1].unload();
    try testing.expectEqual(null, presents.color_space_hint.get());
    try testing.expect(presents.fullscreen.get().borderless);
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
    try testing.expectEqual(handle, host_gpu.getMarked().?.handle);
    marked.drop();
    try testing.expectEqual(null, host_gpu.getMarked());

    const pictures: W.Images = .from(@as(*Images.Api, @ptrCast(&h.plugins[0].things)));
    const image = try pictures.make(.{ .size = .{ .width = 8, .height = 4 }, .format = .b8g8r8a8_srgb }, &@as([128]u8, @splat(9)));
    const replaced = &h.display.graphics.textures().?.replaced;
    const older = try rt.await(testing.io, g.replaceTexture(handle, image));
    const newer = try rt.await(testing.io, g.replaceTexture(handle, image));
    const one = replaced.get(handle).?;
    try testing.expectEqual(.r8g8b8a8_unorm, one.source.picture.format);
    try testing.expectEqual(4, one.source.picture.levels);
    one.release();
    newer.drop();
    const back = replaced.get(handle).?;
    try testing.expect(back != one);
    back.release();
    older.drop();
    try testing.expectEqual(null, replaced.get(handle));
    const flips = g.flipTextures();
    const upside_down = try readSeen(g, game, handle);
    try testing.expect(upside_down.info().isFlipped);
    upside_down.drop();
    const rows = try pictures.make(.{ .size = .{ .width = 1, .height = 2 }, .format = .r8g8b8a8_unorm }, &.{ 1, 1, 1, 255, 2, 2, 2, 255 });
    const turned = try rt.await(testing.io, g.replaceTexture(handle, rows));
    const its = replaced.get(handle).?;
    try testing.expectEqual(2, its.source.picture.bytes[0]);
    its.release();
    turned.drop();
    rows.drop();
    flips.drop();
    try testing.expect(!host_gpu.Textures.flipped.load(.monotonic));
    // Its plugin has this one till it ends
    _ = try rt.await(testing.io, g.replaceTexture(handle, image));
    _ = texture.Release();
    try testing.expectEqual(null, replaced.get(handle));
    try testing.expectError(error.Failed, rt.await(testing.io, g.replaceTexture(handle, image)));
    image.drop();
    try testing.expectError(error.Failed, readSeen(g, game, handle));

    const code = lib_gpu.shaders.dxbc.psFlat;
    var shader: *D.ID3D11PixelShader = undefined;
    _ = g.record(false);
    try testing.expect(os.com.ok(game.device.CreatePixelShader(@constCast(code.ptr), code.len, null, &shader)));
    defer _ = shader.Release();
    try testing.expectEqual(0, g.shaders().len);
    _ = g.record(true);
    var again: *D.ID3D11PixelShader = undefined;
    try testing.expect(os.com.ok(game.device.CreatePixelShader(@constCast(code.ptr), code.len, null, &again)));
    defer _ = again.Release();
    const saved = g.shaderCode(g.shaders()[0].hash).?;
    try testing.expectEqualSlices(u8, code, saved.bytes.slice());
    saved.owner.drop();
    try testing.expect(g.markShader(g.shaders()[0], .hide).table != null);
    h.plugins[0].unload();
    try testing.expectEqual(null, host_gpu.getMarked());
}

test "it's known if the game's device was made before Wraith came, on each API" {
    for (std.enums.values(devices.Game.Api)) |api| for ([_]bool{ true, false }) |is_late| {
        errdefer std.debug.print("{t}, late: {}\n", .{ api, is_late });
        // Or it's hooked on another thread as it loads
        const dll: []const u8 = switch (api) {
            .opengl => "opengl32.dll",
            .vulkan => "vulkan-1.dll",
            inline else => |x| @tagName(x) ++ ".dll",
        };
        _ = os.module.systemBase(dll) catch continue;
        _ = try os.module.systemBase("dxgi.dll");
        var game: ?devices.Game = if (is_late) devices.Game.create(api) catch continue else null;
        defer if (game) |*x| x.destroy();
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const g = h.plugins[0].drawing();
        try h.display.graphics.start(!is_late, null);
        if (game == null) game = devices.Game.create(api) catch continue;
        for (0..100) |_| {
            try testing.expect(!g.isLate() or g.api() != null);
            try game.?.paint(.{ 0, 0, 0, 1 });
            try game.?.present();
            if (g.api() != null) break;
            os.thread.sleepMs(5);
        } else return error.TestTimedOut;
        try testing.expectEqual(is_late, g.isLate());
    };
}

test "a Vulkan texture is read and told apart by what's in it" {
    var game = try devices.vulkan.gameOrSkip(devices.vulkan.Game.srgb);
    defer game.destroy();
    // From before Wraith came
    const older = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 16, 16, 1, .{});
    defer game.freeImage(older);
    try game.fillImage(older, 1, .{ 1, 0, 0, 1 }, .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    try h.display.graphics.start(false, null);
    for (0..100) |_| {
        _ = try game.present();
        if (g.frame() != null) break;
    } else return error.TestTimedOut;
    const image = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 64, 32, 2, .{});
    defer game.freeImage(image);
    // It has nothing in it yet
    const handle: u64 = @intCast(@backingInt(image.image));
    const wait = struct {
        fn wait(on: *devices.vulkan.Game, asked: anytype) !void {
            const until = os.time.nanos() + 60 * std.time.ns_per_s;
            while (!asked.settled()) {
                if (os.time.nanos() > until) return error.TestTimedOut;
                _ = try on.present();
            }
        }
    }.wait;
    const empty = g.read(.{ .handle = handle, .seen = true });
    try wait(&game, empty);
    try testing.expectError(error.Unsupported, rt.await(testing.io, empty));
    // Only by what whoever asks says of it
    const guessed = g.read(.{ .handle = @intCast(@backingInt(older.image)), .format = 37, .size = .{ .width = 16, .height = 16 } });
    try wait(&game, guessed);
    (try rt.await(testing.io, guessed)).drop();
    const untold = g.read(.{ .handle = @intCast(@backingInt(older.image)) });
    try wait(&game, untold);
    try testing.expectError(error.Failed, rt.await(testing.io, untold));

    try game.fillImage(image, 2, .{ 0, 1, 0, 1 }, .VK_IMAGE_LAYOUT_GENERAL);
    const reading = g.read(.{ .handle = handle, .seen = true, .largest = 32 });
    try wait(&game, reading);
    const picture = try rt.await(testing.io, reading);
    try testing.expectEqual(W.ImageInfo{ .size = .{ .width = 32, .height = 16 }, .format = .r8g8b8a8_unorm, .levels = 1 }, picture.info());
    picture.drop();
    const small = g.preview(handle, 16);
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (small.size().x == 0) {
        try testing.expect(os.time.nanos() < until);
        _ = try game.present();
    }
    try testing.expectEqual(16, small.size().x);
    small.drop();
    const asking = g.identifyTexture(handle);
    try wait(&game, asking);
    const green: [64 * 32][4]u8 = @splat(.{ 0, 255, 0, 255 });
    try testing.expectEqual(std.hash.XxHash3.hash(0, std.mem.sliceAsBytes(&green)), (try rt.await(testing.io, asking)).hash);

    const taking = g.takeFrame(.{});
    try wait(&game, taking);
    const drawn = try rt.await(testing.io, taking);
    defer drawn.drop();
    try testing.expectEqual(0, drawn.missed());
    try testing.expectEqual(1, drawn.passes().len);
    try testing.expectEqualStrings("vkCmdClearColorImage", drawn.commands()[0].name.slice());

    const again = g.takeFrame(.{ .pictures = true });
    while (!again.settled()) {
        try testing.expect(os.time.nanos() < until);
        try game.fillImage(image, 2, .{ 1, 0, 0, 1 }, .VK_IMAGE_LAYOUT_GENERAL);
        _ = try game.present();
    }
    const copied = try rt.await(testing.io, again);
    defer copied.drop();
    const pass: u32 = for (copied.passes(), 0..) |*p, i| {
        const targets = p.targets.slice();
        if (targets.len != 0 and targets[0].handle == handle) break @intCast(i);
    } else return error.TestUnexpectedResult;
    const left = copied.previewAfter(pass, handle, 16);
    defer left.drop();
    while (left.size().x == 0) {
        try testing.expect(os.time.nanos() < until);
        _ = try game.present();
    }
    try testing.expectEqual(16, left.size().x);
    try testing.expect(g.markTexture(handle, .hide).table != null);
}

test "a D3D12 texture and frame are read, unless recording's off" {
    const D = os.sys.Win32.Graphics.Direct3D12;
    const game: devices.d3d12.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    try h.display.graphics.start(false, null);
    try testing.expect(!g.isLate());
    // Its queue is only known from the first
    for (0..100) |_| {
        game.present();
        if (g.frame() != null) break;
    } else return error.TestTimedOut;
    // Its device was there first
    try testing.expect(g.isLate());
    const Game = struct {
        fn make(on: devices.d3d12.SwapChain) !*D.ID3D12Resource {
            var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
            var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 64, .Height = 32, .DepthOrArraySize = 1, .MipLevels = 3, .Format = .DXGI_FORMAT_R32G8X24_TYPELESS, .SampleDesc = .{ .Count = 1 }, .Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = true } };
            var out: *anyopaque = undefined;
            try testing.expect(os.com.ok(on.device.CreateCommittedResource(&heap, .{}, &desc, .{ .D3D12_RESOURCE_STATE_DEPTH_WRITE = true }, null, @constCast(&D.ID3D12Resource.IID), &out)));
            return @ptrCast(@alignCast(out));
        }

        fn settle(on: devices.d3d12.SwapChain, asked: anytype) !void {
            const until = os.time.nanos() + 60 * std.time.ns_per_s;
            while (!asked.settled()) {
                if (os.time.nanos() > until) return error.TestTimedOut;
                on.present();
                os.thread.sleepMs(1);
            }
        }

        /// Its list begins again each frame, as a game's do.
        fn draw(on: devices.d3d12.SwapChain, asked: anytype) !void {
            const until = os.time.nanos() + 60 * std.time.ns_per_s;
            while (!asked.settled()) {
                if (os.time.nanos() > until) return error.TestTimedOut;
                on.waitIdle();
                _ = on.allocator.Reset();
                _ = on.list.Reset(on.allocator, null);
                _ = on.list.Close();
                try on.paint(.{ 0, 1, 0, 1 });
                on.present();
                os.thread.sleepMs(1);
            }
        }

        fn read(on: devices.d3d12.SwapChain, from: W.Graphics, texture: *D.ID3D12Resource) W.CaptureError.Error!W.Image {
            const reading = from.read(.{ .handle = @intFromPtr(texture), .seen = true, .largest = 32 });
            settle(on, reading) catch return error.NoFrames;
            return rt.await(testing.io, reading) catch |err| @errorCast(err);
        }
    };
    const texture = try Game.make(game);
    defer _ = texture.Release();
    const picture = try Game.read(game, g, texture);
    try testing.expectEqual(W.ImageInfo{ .size = .{ .width = 32, .height = 16 }, .format = .r32_sfloat, .levels = 2 }, picture.info());
    picture.drop();
    const asking = g.identifyTexture(@intFromPtr(texture));
    try Game.settle(game, asking);
    try testing.expectEqual(64, (try rt.await(testing.io, asking)).size.width);

    const capturing = g.capture(false);
    try Game.settle(game, capturing);
    const frame = try rt.await(testing.io, capturing);
    try testing.expectEqual(64, frame.info().size.width);
    frame.drop();

    const taking = g.takeFrame(.{ .pictures = true });
    try Game.draw(game, taking);
    const drawn = try rt.await(testing.io, taking);
    try testing.expectEqual(0, drawn.missed());
    try testing.expectEqual(1, drawn.passes().len);
    try testing.expectEqual(1, drawn.passes()[0].targets.slice().len);
    try testing.expectEqualStrings("ClearRenderTargetView", drawn.commands()[0].name.slice());
    try testing.expectEqual(0, drawn.textures(0).len);
    try testing.expectEqual(null, drawn.state(7));
    const after = drawn.readAfter(0, drawn.passes()[0].targets.slice()[0].handle);
    const missing = drawn.readAfter(0, 7);
    try Game.settle(game, after);
    const left = try rt.await(testing.io, after);
    try testing.expectEqual(255, left.pixels()[1]);
    left.drop();
    const View = lib_gpu.Views.View;
    const smalls = [_]Ui.Picture{ drawn.previewAfter(0, drawn.passes()[0].targets.slice()[0].handle, 16), g.preview(@intFromPtr(texture), 16) };
    for (smalls) |small| {
        const until = os.time.nanos() + 60 * std.time.ns_per_s;
        while (small.size().x == 0) {
            try testing.expect(os.time.nanos() < until);
            const x: *View = @ptrCast(@alignCast(small.self));
            try testing.expectEqual(null, x.why());
            game.present();
            os.thread.sleepMs(1);
        }
        try testing.expectEqual(16, small.size().x);
        small.drop();
    }
    for ([_]W.TextureView{ drawn.viewAfter(0, drawn.passes()[0].targets.slice()[0].handle), drawn.view(), g.view(@intFromPtr(texture), .{}) }, [_]bool{ false, false, true }) |view, is_data| {
        defer view.drop();
        const until = os.time.nanos() + 60 * std.time.ns_per_s;
        while (view.info() == null) {
            try testing.expect(os.time.nanos() < until);
            try testing.expectEqualStrings("", view.problem());
            previewOf(view).ask();
            game.present();
            os.thread.sleepMs(1);
        }
        try testing.expectEqual(64, view.info().?.size.width);
        try testing.expectEqual(is_data, view.info().?.data);
    }
    const finishing = drawn.read();
    try Game.settle(game, finishing);
    const finished = try rt.await(testing.io, finishing);
    try testing.expectEqual(255, finished.pixels()[1]);
    finished.drop();
    // It's as it was after
    const again = try Game.read(game, g, texture);
    again.drop();
    try testing.expectError(error.Failed, rt.await(testing.io, missing));
    drawn.drop();

    const spotting = g.takeFrame(.{ .spots = true });
    try Game.draw(game, spotting);
    const spotted = try rt.await(testing.io, spotting);
    defer spotted.drop();
    // It was taken without
    try testing.expectError(error.Failed, rt.await(testing.io, spotted.readAfter(0, spotted.passes()[0].targets.slice()[0].handle)));
    // A clear isn't a draw, so nothing's known of it
    try testing.expectEqual(null, spotted.commands()[0].pixels.get());

    // It's forgotten, and known no more after
    g.record(false).drop();
    try testing.expectError(error.Failed, Game.read(game, g, texture));
    const later = try Game.make(game);
    defer _ = later.Release();
    (try Game.read(game, g, later)).drop();
}

test "every texture that's the same is replaced as it's filled, till it's written again" {
    const D = os.sys.Win32.Graphics.Direct3D11;
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const g = h.plugins[0].drawing();
    try h.display.graphics.start(false, null);
    game.present();
    const Game = struct {
        fn make(on: devices.d3d11.SwapChain, value: u8) !*D.ID3D11Texture2D {
            var pixels: [64]u8 = @splat(value);
            const data: D.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = &pixels, .SysMemPitch = 16 };
            var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 4, .Height = 4, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_TYPELESS, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
            var texture: *D.ID3D11Texture2D = undefined;
            try testing.expect(os.com.ok(on.device.CreateTexture2D(&desc, @constCast(&data), @ptrCast(&texture))));
            return texture;
        }

        /// Shows frames until `texture` is replaced or isn't.
        fn expect(on: devices.d3d11.SwapChain, replaced: *host_gpu.Replaced, texture: *D.ID3D11Texture2D, is: bool) !void {
            const until = os.time.nanos() + 60 * std.time.ns_per_s;
            while (replaced.has(@intFromPtr(texture)) != is) {
                if (os.time.nanos() > until) return error.TestTimedOut;
                on.present();
                os.thread.sleepMs(1);
            }
        }
    };
    const first: *D.ID3D11Texture2D = try Game.make(game, 7);
    defer _ = first.Release();
    const other: *D.ID3D11Texture2D = try Game.make(game, 8);
    defer _ = other.Release();
    const asking = g.identifyTexture(@intFromPtr(first));
    while (!asking.settled()) {
        game.present();
        os.thread.sleepMs(1);
    }
    const id = try rt.await(testing.io, asking);
    try testing.expectEqual(W.TextureId{ .hash = std.hash.XxHash3.hash(0, &@as([64]u8, @splat(7))), .size = .{ .width = 4, .height = 4 }, .format = .r8g8b8a8_unorm }, id);
    for (g.textures()) |t| if (t.handle == @intFromPtr(first)) try testing.expectEqual(id, t.id.get().?);

    const pictures: W.Images = .from(@as(*Images.Api, @ptrCast(&h.plugins[0].things)));
    const image = try pictures.make(.{ .size = .{ .width = 1, .height = 1 }, .format = .r8g8b8a8_unorm }, &.{ 1, 2, 3, 4 });
    const replaced = &h.display.graphics.textures().?.replaced;
    const all = try rt.await(testing.io, g.replaceTextures(id, image));
    try Game.expect(game, replaced, first, true);
    const later: *D.ID3D11Texture2D = try Game.make(game, 7);
    defer _ = later.Release();
    try Game.expect(game, replaced, later, true);
    try testing.expect(!replaced.has(@intFromPtr(other)));

    // Written with something else, then with the same again
    var pixels: [64]u8 = @splat(9);
    game.context.UpdateSubresource(@ptrCast(later), 0, null, &pixels, 16, 0);
    try Game.expect(game, replaced, later, false);
    pixels = @splat(7);
    game.context.UpdateSubresource(@ptrCast(later), 0, null, &pixels, 16, 0);
    try Game.expect(game, replaced, later, true);
    all.drop();
    try testing.expect(!replaced.has(@intFromPtr(first)) and !replaced.has(@intFromPtr(later)));
    try testing.expect(!host_gpu.Textures.matching.load(.monotonic));

    // Its plugin has this one till it ends
    _ = try rt.await(testing.io, g.replaceTextures(id, image));
    image.drop();
    try Game.expect(game, replaced, first, true);
    h.plugins[0].unload();
    try testing.expect(!replaced.has(@intFromPtr(first)));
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

    // A draw with no shaders can hang the card, which Windows then resets
    const dxbc = lib_gpu.shaders.dxbc;
    var vs: *D.ID3D11VertexShader = undefined;
    try testing.expect(os.com.ok(game.device.CreateVertexShader(@constCast(dxbc.vsWhole.ptr), dxbc.vsWhole.len, null, &vs)));
    defer os.com.release(vs);
    var ps: *D.ID3D11PixelShader = undefined;
    try testing.expect(os.com.ok(game.device.CreatePixelShader(@constCast(dxbc.psFlat.ptr), dxbc.psFlat.len, null, &ps)));
    defer os.com.release(ps);
    game.context.VSSetShader(vs, null, 0);
    game.context.PSSetShader(ps, null, 0);
    game.context.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);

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
    try testing.expect(host_gpu.counting.load(.monotonic));
    h.plugins[0].unload();
    try testing.expect(!host_gpu.counting.load(.monotonic));
}
