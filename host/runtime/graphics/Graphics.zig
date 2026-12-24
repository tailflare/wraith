//! The game's frames for plugins: renderers, phases and color space hints.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const gfx = @import("host_gfx");
const gpu = @import("lib_gpu");
const Queued = @import("Queued.zig");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const FrameStats = @import("FrameStats.zig");
const Loop = @import("../time/Loop.zig");
const Pacing = @import("../time/Pacing.zig");
const Input = @import("../input/Input.zig");
const Layers = @import("../overlay/Layers.zig");
const Phases = @import("Phases.zig");
const Bridges = @import("../Bridges.zig");
const Images = @import("Images.zig");
const Things = @import("../Things.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const W = wraith.Wraith;
const Unit = @import("skry_lang").Unit;

const Graphics = @This();

const log = std.log.scoped(.graphics);

/// How long unloading waits for a frame to detach renderers on the render thread.
a: std.mem.Allocator,

fibers: *Fibers,
phases: Phases,

/// The game's frames.
loop: Loop,

/// When they wait, to limit them.
pacing: Pacing,

/// When the last frame was passed on, and stats since then. Render thread only.
presented: u64 = 0,

showing: ?*usage.timing.Record,

/// The game's input, which its frames deliver. Null when nothing's to, as in some tests.
input: ?*Input = null,

/// The messages the game's window took before this runtime.
messages_before: u64 = 0,

/// Null when nothing's hooked, as in tests.
paths: ?*gfx.Paths = null,

/// Held while plugins draw, so nothing is detached from another thread then.
render_lock: os.sync.Mutex = .{},

/// The thread holding `render_lock`, or 0.
render_holder: os.atomic.Value(u32) = .init(0),

/// For what follows.
lock: os.sync.Mutex = .{},

drawers: std.ArrayList(*Drawer) = .empty,
frame: ?W.Frame = null,
api: ?W.GraphicsApi = null,
hints: Things.Newest(W.ColorSpace, applyHint),
queued: Queued,
fullscreens: Things.Newest(W.Fullscreen, applyFullscreen),
counts_asked: Things.Newest(bool, applyCounting),
marks_asked: Things.Newest(gfx.Resources.Marked, gfx.Resources.mark),
saves_asked: Things.Newest(bool, applySaving),

/// The list `told` goes through, reused. Guarded by `render_lock`.
telling: std.ArrayList(*Drawer) = .empty,

/// Where its world's seen from. Null when nothing says, as in some tests.
layers: ?*Layers = null,

/// Its frames as they play, once something's wanted them.
live: os.atomic.Value(?*gpu.Live) = .init(null),

/// Looking at the game's DLLs, once it presents.
looking: Fibers.Group = .{},

/// Don't move it after this. Hooks nothing until `start`.
pub fn init(g: *Graphics, a: std.mem.Allocator, fibers: *Fibers) void {
    g.* = .{ .a = a, .fibers = fibers, .loop = .{ .node = &usage.timing.game, .counted = &g.phases.frames }, .showing = usage.timing.find("", .show, "") catch null, .phases = .init(a, fibers), .pacing = .init(a), .queued = .{ .time = usage.timing.find("", .scope, "Waiting for the graphics card") catch null }, .hints = .{ .a = a }, .fullscreens = .{ .a = a }, .counts_asked = .{ .a = a }, .marks_asked = .{ .a = a }, .saves_asked = .{ .a = a } };
}

/// Adds the phases from `unit`, the API's. What rounds are for goes through `bridges`.
pub fn declare(g: *Graphics, unit: *const Unit, variant: usize, bridges: *Bridges) error{OutOfMemory}!void {
    g.phases.bridges = bridges;
    try g.phases.declare(unit, variant, true);
    g.phases.phaseOf(W.DrawUi).opens = .{ .context = g, .call = copyLive };
}

/// Hooks the game's graphics API. `early` if no game code has run yet. `from` is the previous runtime's state.
pub fn start(g: *Graphics, early: bool, from: ?Reader) !void {
    if (from) |f| {
        g.loop.record.take(f);
        g.takeCounts(f);
    }
    g.paths = try .create(g.a, .of(Graphics, g), .{ .early = early, .from = from });
    g.paths.?.enable();
}

/// Call once no plugins are left. Fills `out` for the next runtime. False if a call is stuck in a hook.
pub fn deinit(g: *Graphics, out: ?*Writer) bool {
    if (g.paths) |p| {
        if (out) |w| p.handOver(w) catch |err| log.warn("the next runtime has to find the game's graphics again: {t}", .{err});
        if (!p.destroy()) return false;
    }
    if (out) |w| g.loop.record.handOver(w) catch |err| log.warn("frame times were reset: {t}", .{err});
    if (out) |w| w.put(Counts, "threads.counts", &.{g.counts()}) catch |err| log.warn("thread counts were reset: {t}", .{err});
    g.looking.wait(g.fibers);
    if (g.live.load(.acquire)) |l| {
        l.letGo();
        l.release();
    }
    g.phases.deinit();
    g.drawers.deinit(g.a);
    g.telling.deinit(g.a);
    g.pacing.deinit();
    g.hints.deinit();
    g.fullscreens.deinit();
    g.counts_asked.deinit();
    g.marks_asked.deinit();
    g.saves_asked.deinit();
    return true;
}

/// How many times each of the game's threads has gone round, for the next runtime.
pub const Counts = struct { frames: u64, ticks: u64, messages: u64 };

pub fn takeCounts(g: *Graphics, from: Reader) void {
    const was = from.one(Counts, "threads.counts") orelse return;
    g.phases.frames.store(was.frames, .monotonic);
    g.phases.ticks.store(was.ticks, .monotonic);
    g.messages_before = was.messages;
}

pub fn counts(g: *const Graphics) Counts {
    return .{ .frames = g.phases.frames.load(.monotonic), .ticks = g.phases.ticks.load(.monotonic), .messages = g.messages() };
}

/// What the game's window has taken.
pub fn messages(g: *const Graphics) u64 {
    const taken = if (g.input) |i| (if (i.hooked) |h| h.messages_taken.load(.monotonic) else 0) else 0;
    return g.messages_before + taken;
}

pub fn currentFrame(g: *Graphics) ?W.Frame {
    g.lock.lock();
    defer g.lock.unlock();
    return g.frame;
}

pub fn currentApi(g: *Graphics) ?W.GraphicsApi {
    g.lock.lock();
    defer g.lock.unlock();
    return g.api;
}

/// What the game's made and used. Null until it's presented.
pub fn resources(g: *Graphics) ?*gfx.Resources {
    return (g.paths orelse return null).resources();
}

// `gfx.Listener`, on the render thread

pub fn onAttach(g: *Graphics, f: *const gfx.Frame) void {
    g.lock.lock();
    const first = g.api == null;
    g.api = f.device.tag;
    g.lock.unlock();
    // Off the game's thread, as it reads files
    if (first) g.looking.start(g.fibers, f.device.tag, noteDlls) catch {};
}

pub fn onFrame(g: *Graphics, f: *const gfx.Frame) void {
    g.drawOn(f);
    // Last, so what's after it takes as long each time
    g.pacing.beforePresent();
    g.presented = os.time.nanos();
}

fn drawOn(g: *Graphics, f: *const gfx.Frame) void {
    g.lockRender();
    defer g.unlockRender();
    g.setFrame(f.*);
    g.settle(null, f);
    if (g.input) |i| {
        i.attach(gfx.windowOf(f));
        i.deliver();
    }
    g.phases.beforePresent();
}

pub fn onShown(g: *Graphics, f: *const gfx.Frame) void {
    if (g.showing) |r| if (g.presented != 0) r.add(os.time.nanos() -| g.presented);
    g.presented = 0;
    g.loop.shown();
    {
        g.lockRender();
        defer g.unlockRender();
        g.phases.afterPresent();
        if (g.input) |i| i.shown();
    }
    // Last, so the next frame starts right after
    g.queued.shown(&f.device, g.pacing.queued());
    g.pacing.afterPresent();
}

pub fn onResize(g: *Graphics, _: *const gfx.Frame) void {
    g.queued.letGo();
    g.lockRender();
    defer g.unlockRender();
    for (g.toTell()) |d| if (d.attached) d.tell(.resizing);
    if (g.live.load(.acquire)) |l| l.resizing();
}

pub fn onDetach(g: *Graphics, _: *const gfx.Frame) void {
    g.queued.letGo();
    g.lockRender();
    defer g.unlockRender();
    for (g.toTell()) |d| if (d.attached) d.tell(.detach);
    if (g.live.load(.acquire)) |l| l.letGo();
    g.setFrame(null);
}

/// Runs before anything of ours is drawn, once the game's update has been read.
fn copyLive(context: *anyopaque) void {
    const g: *Graphics = @ptrCast(@alignCast(context));
    const l = g.live.load(.acquire) orelse return;
    const f = g.currentFrame() orelse return;
    const seen = if (l.isAsked()) (if (g.layers) |x| x.seen() else null) else null;
    const look: gpu.Live.Look = .{ .seen = seen, .output = switch (f.colorSpace) {
        .scrgb => .scRgb,
        .hdr10 => .hdr10,
        else => .srgb,
    }, .white = f.sdrWhite };
    l.copy(f.device.get() orelse return, .{ f.size.width, f.size.height }, .{ .ctx = g, .pass = Images.passOn }, look);
}

/// Its frames as they play, which it has. Any thread.
pub fn livePicture(g: *Graphics) error{OutOfMemory}!*gpu.Live {
    g.lock.lock();
    defer g.lock.unlock();
    if (g.live.load(.acquire)) |l| return l;
    const l = try gpu.Live.create(g.a);
    g.live.store(l, .release);
    return l;
}

fn setFrame(g: *Graphics, f: ?W.Frame) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.frame = f;
}

fn noteDlls(api: W.GraphicsApi) void {
    const gpa = usage.heap.named("graphics");
    var report = gfx.dlls.scan(gpa) catch |err| return log.warn("the game uses {t}, but its DLLs can't be read: {t}", .{ api, err });
    defer report.deinit();
    log.info("the game uses {t}", .{api});
    for (report.dlls) |*d| if (d.replaced()) log.info("{s} is {f}, at {s}", .{ d.name, d, d.path });
}

// Renderers

fn lockRender(g: *Graphics) void {
    g.render_lock.lock();
    g.render_holder.store(os.thread.currentId(), .release);
}

fn unlockRender(g: *Graphics) void {
    g.render_holder.store(0, .release);
    g.render_lock.unlock();
}

/// A copy of `drawers`, so the list can change meanwhile. Under `render_lock`.
fn toTell(g: *Graphics) []const *Drawer {
    g.telling.clearRetainingCapacity();
    g.lock.lock();
    defer g.lock.unlock();
    g.telling.appendSlice(g.a, g.drawers.items) catch {};
    return g.telling.items;
}

/// Detaches finished renderers and attaches new ones to `device`. Null `things` means everyone's. Under `render_lock`.
fn settle(g: *Graphics, things: ?*Things, device: ?*const W.Frame) void {
    for (g.toTell()) |d| if (things == null or d.thing.things == things) {
        if (d.over.load(.acquire)) {
            // Its end detached it
            {
                g.lock.lock();
                defer g.lock.unlock();
                _ = g.drawers.orderedRemove(std.mem.indexOfScalar(*Drawer, g.drawers.items, d).?);
            }
            d.thing.unref();
        } else if (device) |x| if (!d.attached) d.tell(.{ .attach = x });
    };
}

/// Takes `things`' ended renderers off the list.
pub fn detachAll(g: *Graphics, things: *Things) void {
    g.lockRender();
    defer g.unlockRender();
    g.settle(things, null);
}

/// A plugin's `Wraith.Renderer`.
pub const Drawer = struct {
    thing: Things.Thing,
    graphics: *Graphics,
    renderer: Things.Callback(W.Renderer),

    /// Under `render_lock`.
    attached: bool = false,

    /// Ended and detached, so it's taken off the list.
    over: os.atomic.Value(bool) = .init(false),

    /// `renderer` is still the caller's on an error.
    pub fn create(things: *Things, renderer: W.Renderer) error{ OutOfMemory, Closing }!*Drawer {
        const g = &things.display.graphics;
        const d = try g.a.create(Drawer);
        errdefer g.a.destroy(d);
        // Its holder's reference, and the list's
        d.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .graphics = g, .renderer = .init(things, renderer) };
        errdefer d.renderer.forget();
        g.lock.lock();
        defer g.lock.unlock();
        try g.drawers.ensureUnusedCapacity(g.a, 1);
        try things.add(&d.thing);
        g.drawers.appendAssumeCapacity(d);
        return d;
    }

    pub fn drop(d: *Drawer) void {
        d.thing.drop();
    }

    const Told = union(enum) { attach: *const W.Frame, resizing, detach };

    /// Under `render_lock`.
    fn tell(d: *Drawer, told: Told) void {
        switch (told) {
            .attach => d.attached = true,
            .detach => d.attached = false,
            else => {},
        }
        if (!d.renderer.enter()) return;
        defer d.renderer.leave();
        const C = struct {
            drawer: *Drawer,
            told: Told,

            fn run(c: @This()) void {
                const r = &c.drawer.renderer;
                switch (c.told) {
                    .attach => |f| r.invokeMethod("attach", .{f.*}),
                    .resizing => r.invokeMethod("resizing", .{}),
                    .detach => r.invokeMethod("detach", .{}),
                }
            }
        };
        d.thing.things.tasks.runInGame(C{ .drawer = d, .told = told }, C.run);
    }

    /// Detaches it now, from the render thread or under its lock, then waits out its calls and drops it.
    fn end(t: *Things.Thing) void {
        const d = t.as(Drawer);
        const g = d.graphics;
        const holding = g.render_holder.load(.acquire) == os.thread.currentId();
        if (!holding) g.lockRender();
        if (d.attached) d.tell(.detach);
        if (!holding) g.unlockRender();
        d.renderer.end();
        d.over.store(true, .release);
    }

    fn destroy(t: *Things.Thing) void {
        const d = t.as(Drawer);
        d.graphics.a.destroy(d);
    }
};

// What plugins say of its output

fn applyHint(space: ?W.ColorSpace) void {
    gfx.color_space_hint.set(space);
}

fn applyFullscreen(how: ?W.Fullscreen) void {
    gfx.fullscreen.set(how orelse .{});
}

fn applySaving(on: ?bool) void {
    gfx.Resources.saving.store(on orelse false, .monotonic);
}

fn applyCounting(on: ?bool) void {
    gfx.Resources.counting.store(on orelse false, .monotonic);
}

test {
    _ = FrameStats;
    _ = Pacing;
    _ = Queued;
    _ = @import("LivePicture.zig");
    _ = @import("tests.zig");
}
