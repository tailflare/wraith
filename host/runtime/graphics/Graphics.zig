//! The game's frames for plugins: renderers, phases and color space hints.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const presents = @import("host_gpu").presents;
const gpu = @import("lib_gpu");
const host_gpu = @import("host_gpu");
const Observer = host_gpu.Observer;
const Ours = @import("Ours.zig");
const Reads = @import("Reads.zig");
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
const Matches = @import("Matches.zig");
const CameraPictures = @import("../scene/CameraPictures.zig");
const Things = @import("../Things.zig");
const Environment = @import("../Environment.zig");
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
paths: ?*presents.Paths = null,

/// Held while plugins draw, so nothing is detached from another thread then.
render_lock: os.sync.Mutex = .{},

/// The thread holding `render_lock`, or 0.
render_holder: os.atomic.Value(u32) = .init(0),

/// For what follows.
lock: os.sync.Mutex = .{},

drawers: std.ArrayList(*Drawer) = .empty,
frame: ?W.Frame = null,
api: ?W.GraphicsApi = null,

/// Told as what a frame is changes. Null in a test.
environment: ?*Environment = null,

/// Set as `api` first is.
first: ?*Fibers.Signal = null,

/// Its device was made before Wraith came.
is_late: bool = false,

hints: Things.Newest(W.ColorSpace, applyHint),
queued: Queued,
fullscreens: Things.Newest(W.Fullscreen, applyFullscreen),
counts_asked: Things.Newest(bool, applyCounting),
flips_asked: Things.Newest(bool, applyFlipping),
marks_asked: Things.Newest(host_gpu.Marked, host_gpu.mark),
records_asked: Things.Newest(bool, applyRecording),
matches: Matches = .{},

/// What the game does with its graphics API. Null as `paths` is.
observer: ?*Observer = null,

reads: Reads = .{},

/// The list `told` goes through, reused. Guarded by `render_lock`.
telling: std.ArrayList(*Drawer) = .empty,

/// Where its world's seen from. Null when nothing says, as in some tests.
layers: ?*Layers = null,

/// The cameras shown besides its frame.
cameras: CameraPictures,

/// Pictures of its frames and textures, once something's wanted one.
views: os.atomic.Value(?*gpu.Views) = .init(null),

/// The last number `host_gpu.previewed` was given.
previewed_last: u32 = 0,

/// Looking at the game's DLLs, once it presents.
looking: Fibers.Group = .{},

/// Don't move it after this. Hooks nothing until `start`.
pub fn init(g: *Graphics, a: std.mem.Allocator, fibers: *Fibers) void {
    g.* = .{ .a = a, .fibers = fibers, .loop = .{ .node = &usage.timing.game, .counted = &g.phases.frames }, .showing = usage.timing.find("", .show, "") catch null, .phases = .init(a, fibers), .pacing = .init(a), .queued = .{ .time = usage.timing.find("", .scope, "Waiting for the graphics card") catch null }, .hints = .{ .a = a }, .fullscreens = .{ .a = a }, .counts_asked = .{ .a = a }, .flips_asked = .{ .a = a }, .marks_asked = .{ .a = a }, .records_asked = .{ .a = a }, .cameras = .{ .a = a } };
}

/// Adds the phases from `unit`, the API's. What rounds are for goes through `bridges`.
pub fn declare(g: *Graphics, unit: *const Unit, variant: usize, bridges: *Bridges) error{OutOfMemory}!void {
    g.phases.bridges = bridges;
    try g.phases.declare(unit, variant, true);
    g.phases.phaseOf(W.DrawUi).opens = .{ .context = g, .call = stepViews };
}

/// Sets `signal` at the first present, until this is given null. False if that's been.
pub fn wakeAtFirst(g: *Graphics, signal: ?*Fibers.Signal) bool {
    g.lock.lock();
    defer g.lock.unlock();
    g.first = signal;
    return g.api == null;
}

/// Hooks the game's graphics API. `early` if no game code has run yet. `from` is the previous runtime's state.
pub fn start(g: *Graphics, early: bool, from: ?Reader) !void {
    if (from) |f| {
        g.loop.record.take(f);
        g.takeCounts(f);
    }
    g.observer = try .create(usage.heap.named("render"));
    g.paths = try .create(g.a, .of(Graphics, g), .{ .early = early, .from = from });
    g.paths.?.enable();
}

/// Call once no plugins are left. Fills `out` for the next runtime. False if a call is stuck in a hook.
pub fn deinit(g: *Graphics, out: ?*Writer) bool {
    if (g.paths) |p| {
        if (out) |w| p.handOver(w) catch |err| log.warn("the next runtime has to find the game's graphics again: {t}", .{err});
        if (!p.destroy()) return false;
    }
    g.matches.letGo(g.fibers);
    g.reads.letGo(g.observer);
    if (g.observer) |o| if (!o.destroy()) return false;
    if (out) |w| g.loop.record.handOver(w) catch |err| log.warn("frame times were reset: {t}", .{err});
    if (out) |w| w.put(Counts, "threads.counts", &.{g.counts()}) catch |err| log.warn("thread counts were reset: {t}", .{err});
    g.looking.wait(g.fibers);
    host_gpu.previewed.store(0, .monotonic);
    if (g.views.load(.acquire)) |v| {
        v.letGo();
        v.forget();
        v.release();
    }
    g.phases.deinit();
    g.drawers.deinit(g.a);
    g.telling.deinit(g.a);
    g.cameras.deinit();
    g.pacing.deinit();
    g.hints.deinit();
    g.fullscreens.deinit();
    g.counts_asked.deinit();
    g.flips_asked.deinit();
    g.marks_asked.deinit();
    g.records_asked.deinit();
    g.matches.deinit();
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

/// An API's side of `observer`.
pub const Modern = union(enum) { d3d8: if (gpu.has_d3d8) *host_gpu.D3D8 else noreturn, d3d9: *host_gpu.D3D9, d3d10: *host_gpu.D3D10, d3d11: *host_gpu.D3D11, d3d12: *host_gpu.D3D12, opengl: *host_gpu.OpenGL, vulkan: *host_gpu.Vulkan };

/// What it makes and draws. Null until it's presented.
pub fn modern(g: *Graphics) ?Modern {
    const o = g.observer orelse return null;
    return switch (g.currentApi() orelse return null) {
        .d3d8 => if (gpu.has_d3d8) .{ .d3d8 = &o.d3d8 } else null,
        .d3d9 => .{ .d3d9 = &o.d3d9 },
        .d3d10 => .{ .d3d10 = &o.d3d10 },
        .d3d11 => .{ .d3d11 = &o.d3d11 },
        .d3d12 => .{ .d3d12 = &o.d3d12 },
        .opengl => .{ .opengl = &o.opengl },
        .vulkan => .{ .vulkan = &o.vulkan },
        else => null,
    };
}

/// The game's textures. Null until it's presented.
pub fn textures(g: *Graphics) ?*host_gpu.Textures {
    return switch (g.modern() orelse return null) {
        inline else => |x| &x.seen,
    };
}

// `presents.Listener`, on the render thread

pub fn onAttach(g: *Graphics, f: *const presents.Frame) void {
    g.lock.lock();
    const first = g.api == null;
    g.api = f.device.tag;
    if (first) if (g.first) |s| s.set();
    g.lock.unlock();
    if (first) {
        const seen = g.textures();
        const is_late = seen == null or !seen.?.saw_device.load(.monotonic);
        g.lock.lock();
        g.is_late = is_late;
        g.lock.unlock();
        if (is_late) log.info("late: the game made its {t} device before Wraith was in, so what it made till then may be missing", .{f.device.tag}) else log.info("early: Wraith was in before the game made its {t} device", .{f.device.tag});
    }
    // Off the game's thread, as it reads files
    if (first) g.looking.start(g.fibers, f.device.tag, noteDlls) catch {};
}

pub fn onFrame(g: *Graphics, f: *const presents.Frame) void {
    g.drawOn(f);
    // Last, so what's after it takes as long each time
    g.pacing.beforePresent();
    g.presented = os.time.nanos();
}

fn drawOn(g: *Graphics, f: *const presents.Frame) void {
    g.lockRender();
    defer g.unlockRender();
    g.setFrame(f.*);
    if (g.observer) |o| o.step(f.device, .{ f.size.width, f.size.height });
    g.settle(null, f);
    if (g.input) |i| {
        i.attach(presents.windowOf(f));
        i.deliver();
    }
    g.reads.step();
    g.matches.step(g, f);
    g.phases.beforePresent();
}

pub fn onShown(g: *Graphics, f: *const presents.Frame) void {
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
    // Only the game's thread can ask D3D9's GPU, and by now it's often done
    if (f.device.tag == .d3d9) {
        g.lockRender();
        defer g.unlockRender();
        g.reads.step();
    }
}

pub fn onResize(g: *Graphics, f: *const presents.Frame) void {
    g.queued.letGo();
    g.lockRender();
    defer g.unlockRender();
    for (g.toTell()) |d| if (d.attached) d.tell(.resizing);
    // Its device resets only once nothing's left of ours
    if (f.device.tag == .d3d8 or f.device.tag == .d3d9) g.letGo();
}

pub fn onDetach(g: *Graphics, _: *const presents.Frame) void {
    g.queued.letGo();
    g.lockRender();
    defer g.unlockRender();
    for (g.toTell()) |d| if (d.attached) d.tell(.detach);
    g.letGo();
    g.setFrame(null);
}

/// Of what's on the game's device.
fn letGo(g: *Graphics) void {
    const ours: Ours = .enter();
    defer ours.leave();
    if (g.views.load(.acquire)) |v| v.letGo();
    g.matches.letGo(g.fibers);
    g.reads.letGo(g.observer);
}

/// Runs before anything of ours is drawn, once the game's update has been read.
fn stepViews(context: *anyopaque) void {
    const g: *Graphics = @ptrCast(@alignCast(context));
    const v = g.views.load(.acquire) orelse return;
    const ours: Ours = .enter();
    defer ours.leave();
    const heard = host_gpu.previewed.load(.monotonic);
    // What a stopped frame only read is the game's own till it's written
    const is_showing = v.isShowing() or g.reads.is_taking or g.reads.saved.isAny();
    if (is_showing != (heard != 0)) {
        if (is_showing) g.previewed_last = @max(g.previewed_last +% 1, 1);
        host_gpu.previewed.store(if (is_showing) g.previewed_last else 0, .monotonic);
    }
    v.step(OnGame{ .of = g, .heard = heard });
}

/// The semaphores the present of a Vulkan game waits on, in a draw phase.
pub fn waits(g: *Graphics) []const u64 {
    return (g.paths orelse return &.{}).chainOn(0) orelse &.{};
}

/// The game, for `gpu.Views`.
pub const OnGame = struct {
    of: *Graphics,

    /// As `host_gpu.previewed` was for the last frame.
    heard: u32 = 0,

    pub fn device(o: OnGame) gpu.Failure!gpu.Device {
        const f = o.of.currentFrame() orelse return error.DeviceLost;
        return Reads.deviceOf(o.of, f.device.get() orelse return error.DeviceLost);
    }

    pub fn enter(o: OnGame) void {
        if (o.of.modern()) |m| switch (m) {
            inline else => |x| x.hold(),
        };
    }

    pub fn leave(o: OnGame) void {
        if (o.of.modern()) |m| switch (m) {
            inline else => |x| x.carryOn(),
        };
    }

    pub fn waits(o: OnGame) []const u64 {
        return o.of.waits();
    }

    pub fn frame(o: OnGame, on: gpu.Device, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
        return Reads.shareFrame(o.of, on, why);
    }

    pub fn saved(o: OnGame, id: u32, number: u32, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
        return o.of.reads.saved.get(id, number, why);
    }

    /// As `Held.version`. Null for one that shaders or draws can change too.
    pub fn versionOf(o: OnGame, handle: u64) ?gpu.Views.Version {
        const m = o.of.modern() orelse return null;
        const what, const at = switch (m) {
            inline else => |x| x.seen.describe(handle),
        } orelse return null;
        return if (host_gpu.Textures.tellsWrites(&what)) o.versionAt(at) else null;
    }

    fn versionAt(o: OnGame, at: host_gpu.Textures.Version) ?gpu.Views.Version {
        const m = o.of.modern() orelse return null;
        const is_heard = m != .d3d12 and m != .vulkan;
        if (is_heard and o.heard == 0) return null;
        return .{ .number = at.number, .writes = at.writes, .heard = if (is_heard) o.heard else 0 };
    }

    /// The game's own, for a step's copy that's still the same as.
    pub fn liveOf(o: OnGame, id: u32, number: u32) ?u64 {
        const x = o.of.reads.saved.liveOf(id, number) orelse return null;
        const version = o.versionOf(x.handle) orelse return null;
        return if (std.meta.eql(version, x.version)) x.handle else null;
    }

    pub fn hold(o: OnGame, handle: u64) error{ Gone, NotYet }!gpu.Views.Held {
        const m = o.of.modern() orelse return error.Gone;
        const what, const at = switch (m) {
            inline else => |x| x.seen.describe(handle),
        } orelse return error.Gone;
        var out: gpu.Views.Held = .{
            .what = .{ .handle = handle, .states = .{ .all = .{ .access = 0 } } },
            .version = o.versionAt(at),
            .is_target = !host_gpu.Textures.tellsWrites(&what),
            .is_up = switch (m) {
                inline else => |x| x.seen.isFlipped(&what),
            },
        };
        if (o.of.cameras.drawnIn(handle)) |x| {
            out.frame = .{ .at = os.time.nanos(), .seen = x.seen };
            out.is_target = true;
            out.is_up = out.is_up or x.is_up;
        }
        switch (m) {
            .d3d12 => |x| out.what = ((x.borrow(borrowing, handle) catch return error.NotYet) orelse return error.Gone).texture,
            .vulkan => |x| out.what = ((x.borrow(borrowing, o.of.currentFrame().?.device.get().?.vulkan.device, handle) catch return error.NotYet) orelse return error.Gone).texture,
            inline else => |x| if ((x.seen.hold(handle) orelse return error.Gone).object) |object| {
                out.holder = @intFromPtr(object);
            },
        }
        return out;
    }

    pub fn drop(o: OnGame, held: gpu.Views.Held) void {
        switch (o.of.modern().?) {
            .d3d12 => (host_gpu.D3D12.Borrowed{ .a = borrowing, .texture = held.what }).drop(),
            .vulkan => |x| {
                // It has to last till the copy's done
                if (o.of.reads.device.?.vulkan.sending()) |sent| x.readBy(held.what.handle, sent);
                (host_gpu.Vulkan.Borrowed{ .a = borrowing, .texture = held.what }).drop();
            },
            else => if (held.holder != 0) (host_gpu.Textures.Held{ .object = @ptrFromInt(held.holder) }).drop(),
        }
    }

    const borrowing = usage.heap.named("render");
};

/// Pictures of its frames and textures, which it has. Any thread.
pub fn viewsOf(g: *Graphics) error{OutOfMemory}!*gpu.Views {
    g.lock.lock();
    defer g.lock.unlock();
    if (g.views.load(.acquire)) |v| return v;
    const v = try gpu.Views.create(usage.heap.named("render"));
    g.views.store(v, .release);
    return v;
}

fn setFrame(g: *Graphics, f: ?W.Frame) void {
    g.lock.lock();
    const was = g.frame;
    g.frame = f;
    g.lock.unlock();
    const e = g.environment orelse return;
    const same = if (was) |*x| if (f) |*y| Environment.isSame(x, y) else false else f == null;
    if (!same) e.touch();
}

fn noteDlls(api: W.GraphicsApi) void {
    const gpa = usage.heap.named("graphics");
    var report = presents.dlls.scan(gpa) catch |err| return log.warn("the game uses {t}, but its DLLs can't be read: {t}", .{ api, err });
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
    presents.color_space_hint.set(space);
}

fn applyFullscreen(how: ?W.Fullscreen) void {
    presents.fullscreen.set(how orelse .{});
}

fn applyRecording(on: ?bool) void {
    Observer.setOn(on orelse true);
}

fn applyCounting(on: ?bool) void {
    host_gpu.counting.store(on orelse false, .monotonic);
}

fn applyFlipping(on: ?bool) void {
    host_gpu.Textures.flipped.store(on orelse false, .monotonic);
}

test {
    _ = FrameStats;
    _ = Pacing;
    _ = Queued;
    _ = @import("LivePicture.zig");
    _ = @import("Preview.zig");
    _ = @import("TextureView.zig");
    _ = @import("tests.zig");
}
