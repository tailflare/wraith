//! Hooks every graphics API as its DLL loads, and reports the one the game presents with.

const std = @import("std");
const os = @import("lib_os");
const presents = @import("root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;

const Paths = @This();
const log = std.log.scoped(.presents);

pub const Kind = enum {
    dxgi,
    d3d8,
    d3d9,
    opengl,
    vulkan,

    pub fn dll(kind: Kind) []const u8 {
        return switch (kind) {
            .dxgi => "dxgi.dll",
            .d3d8 => "d3d8.dll",
            .d3d9 => "d3d9.dll",
            .opengl => "opengl32.dll",
            .vulkan => "vulkan-1.dll",
        };
    }

    fn Path(comptime kind: Kind) type {
        return @typeInfo(@typeInfo(@FieldType(Hooked, @tagName(kind))).optional.child).pointer.child;
    }
};

const kinds = std.enums.values(Kind);

/// Null if the API isn't hooked.
const Hooked = struct {
    dxgi: ?*presents.dxgi.Path = null,
    d3d8: ?*presents.d3d8.Path = null,
    d3d9: ?*presents.d3d9.Path = null,
    opengl: ?*presents.opengl.Path = null,
    vulkan: ?*presents.vulkan.Path = null,
};

pub const Options = struct {
    /// Attached before the game made any device, so hook its creation instead of making our own.
    early: bool = false,

    /// How long a window can show nothing before we make our own device.
    grace_ms: u32 = 2000,

    /// What the previous runtime left. Only valid during `create`.
    from: ?Reader = null,
};

const poll_ms = 250;
const nobody = std.math.maxInt(u8);

gpa: std.mem.Allocator,
listener: presents.Listener,
options: Options,
relays: std.EnumArray(Kind, Relay),

/// The `Kind` reported to the listener, or `nobody`.
current: os.atomic.Value(u8) = .init(nobody),

/// Only the game can present through the API. Never set for DXGI, as drivers use it too.
claimed: os.atomic.Value(bool) = .init(false),

/// Held while paths are added or removed.
lock: os.sync.RwLock = .{},

hooked: Hooked = .{},
enabled: bool = false,

/// Kinds already tried. Used by `create`, then only by the thread.
tried: std.EnumSet(Kind) = .empty,

/// Early paths waiting for the game's device. Used by `create`, then only by the thread.
waiting: std.EnumSet(Kind) = .empty,

window_since: ?u64 = null,

watch: os.module.Watch,
thread: ?os.thread.Thread = null,
wake: os.sync.Signal = .{},

/// A bit for each `Kind` whose DLL has loaded.
loaded: os.atomic.Value(u32) = .init(0),

telling: std.EnumArray(Kind, os.Loads.Telling) = .initFill(.{}),

stopping: os.atomic.Value(bool) = .init(false),

/// Hooks loaded APIs now, and the rest when they load. Reports nothing until `enable`.
pub fn create(gpa: std.mem.Allocator, listener: presents.Listener, options: Options) !*Paths {
    const p = try gpa.create(Paths);
    errdefer gpa.destroy(p);
    p.* = .{ .gpa = gpa, .listener = listener, .options = options, .relays = undefined, .watch = .{ .ctx = p, .changed = dllChanged } };
    for (kinds) |kind| p.relays.set(kind, .{ .paths = p, .kind = kind });
    try p.watch.start();
    errdefer p.watch.stop();

    // If the previous runtime knew the game's API, hook only that
    if (options.from) |from| if (from.one(Kind, "presents.claimed")) |claimed| switch (claimed) {
        inline else => |kind| if (os.module.findBase(kind.dll())) |base| {
            p.add(kind, base, false);
            if (@field(p.hooked, @tagName(kind)) != null) p.claimed.store(true, .release);
        },
    };
    // After the watch starts, so no load is missed in between
    inline for (kinds) |kind| if (os.module.findBase(kind.dll())) |base| p.add(kind, base, options.early);
    errdefer _ = p.keepOnly(null);
    p.options.from = null;
    p.thread = try os.thread.spawn("Wraith graphics paths", p, run);
    return p;
}

/// Passes what each path knows to the next runtime. Call before `destroy`.
pub fn handOver(p: *Paths, out: *Writer) error{OutOfMemory}!void {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const current = p.current.load(.acquire);
    if (p.claimed.load(.acquire) and current != nobody) try out.put(Kind, "presents.claimed", &.{@fromBackingInt(@intCast(current))});
    inline for (kinds) |kind| if (@field(p.hooked, @tagName(kind))) |path| try path.handOver(out);
}

pub fn enable(p: *Paths) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.enabled = true;
    inline for (kinds) |kind| if (@field(p.hooked, @tagName(kind))) |path| path.enable();
}

/// Waits for running calls, without calling `detach`. False if one is stuck, with nothing freed.
pub fn destroy(p: *Paths) bool {
    p.watch.stop();
    p.stopping.store(true, .release);
    p.wake.set();
    p.thread.?.join();
    for (&p.telling.values) |*t| t.end();
    if (!p.keepOnly(null)) return false;
    p.gpa.destroy(p);
    return true;
}

pub fn isHooked(p: *Paths, kind: Kind) bool {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return switch (kind) {
        inline else => |k| @field(p.hooked, @tagName(k)) != null,
    };
}

/// For work drawn on a Vulkan frame while it's reported. See `vulkan.Path.chainOn`.
pub fn chainOn(p: *Paths, signal: u64) ?[]const u64 {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return (p.hooked.vulkan orelse return null).chainOn(signal);
}

/// Called with the loader lock held.
fn dllChanged(ctx: ?*anyopaque, change: os.module.Watch.Change) void {
    const p: *Paths = @ptrCast(@alignCast(ctx.?));
    if (!change.loaded) return;
    for (kinds) |kind| if (change.is(kind.dll())) {
        p.telling.getPtr(kind).begin();
        _ = p.loaded.fetchOr(bitOf(kind), .release);
        p.wake.set();
    }
}

fn bitOf(kind: Kind) u32 {
    return @as(u32, 1) << @backingInt(kind);
}

fn run(p: *Paths) void {
    while (!p.stopping.load(.acquire)) {
        const loaded = p.loaded.swap(0, .acquire);
        inline for (kinds) |kind| if (loaded & bitOf(kind) != 0) {
            p.addLoaded(kind);
            p.telling.getPtr(kind).end();
        }
        p.probeLate();
        _ = p.wake.wait(if (p.waiting.count() != 0) poll_ms else null);
    }
}

fn addLoaded(p: *Paths, comptime kind: Kind) void {
    const held = os.Library.ready(p.gpa, kind.dll()) orelse return;
    defer held.close();
    // It just loaded, so the game hasn't used it yet
    p.add(kind, held.base(), true);
}

fn add(p: *Paths, comptime kind: Kind, base: usize, early: bool) void {
    if (p.tried.contains(kind) or p.claimed.load(.acquire)) return;
    p.tried.insert(kind);
    const Path = kind.Path();
    const early_able = @hasDecl(Path, "createEarly");
    const found = os.module.pathOf(p.gpa, base) catch null;
    defer if (found) |x| p.gpa.free(x);
    const file = found orelse kind.dll();
    log.info("{t}: hooking {s}{s}{s}", .{
        kind,
        file,
        if (os.module.inSystemTree(file)) "" else ", which isn't from Windows",
        if (early and early_able) ", where the game makes its device" else "",
    });

    const listener: presents.Listener = .of(Relay, p.relays.getPtr(kind));
    const made = if (p.options.from) |from| Path.createFrom(p.gpa, listener, from) else if (early_able and early) Path.createEarly(p.gpa, listener) else Path.create(p.gpa, listener);
    const path = made catch |err| switch (@as(anyerror, err)) {
        error.NotInUse => return log.info("{t}: not used by the game", .{kind}),
        error.NoVulkan, error.NoVulkanDevice => return log.info("{t}: there's no driver for it", .{kind}),
        else => return log.warn("{t}: can't hook it: {t}", .{ kind, err }),
    };

    p.lock.lock();
    const wanted = !p.claimed.load(.acquire);
    if (wanted) {
        @field(p.hooked, @tagName(kind)) = path;
        if (p.enabled) path.enable();
        if (early_able and early) p.waiting.insert(kind);
    }
    p.lock.unlock();
    if (!wanted) _ = path.destroy();
}

/// Finds a device made before our hooks, if a window has been open a while with nothing presented.
fn probeLate(p: *Paths) void {
    if (p.waiting.count() == 0) return;
    if (p.current.load(.acquire) != nobody or p.claimed.load(.acquire)) {
        p.waiting = .empty;
        return;
    }
    const now = os.time.nanos();
    if (p.window_since == null and os.process.hasWindow(os.sys.Win32.System.Threading.GetCurrentProcessId())) p.window_since = now;
    if (now - (p.window_since orelse return) < @as(u64, p.options.grace_ms) * std.time.ns_per_ms) return;

    inline for (kinds) |kind| if (@hasDecl(kind.Path(), "createEarly") and p.waiting.contains(kind)) {
        // Shared, so `claim` can't destroy it
        p.lock.lockShared();
        defer p.lock.unlockShared();
        if (@field(p.hooked, @tagName(kind))) |path| if (!path.watching()) {
            log.info("{t}: the game's window is open but nothing has been presented, so it may have started before Wraith. Finding its methods with our own device", .{kind});
            path.probe() catch |err| log.warn("{t}: can't find them: {t}", .{ kind, err });
        }
    }
    p.waiting = .empty;
}

/// Waits for their calls. False if one is stuck.
fn keepOnly(p: *Paths, keep: ?Kind) bool {
    var taken: Hooked = .{};
    p.lock.lock();
    inline for (kinds) |kind| if (kind != keep) std.mem.swap(?*kind.Path(), &@field(taken, @tagName(kind)), &@field(p.hooked, @tagName(kind)));
    p.lock.unlock();
    var clear = true;
    inline for (kinds) |kind| if (@field(taken, @tagName(kind))) |path| if (!path.destroy()) {
        clear = false;
    }
    return clear;
}

/// `kind` is the game's API, as only games present through it.
fn claim(p: *Paths, kind: Kind) void {
    if (p.claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    log.info("the game presents through {t}", .{kind});
    const before = p.current.swap(@backingInt(kind), .acq_rel);
    // After the others' calls have left, so they report nothing after `detach`
    _ = p.keepOnly(kind);
    if (before == nobody or before == @backingInt(kind)) return;
    const relay = p.relays.getPtr(@fromBackingInt(@intCast(before)));
    if (relay.attached) |*f| p.listener.detach(p.listener.ctx, f);
    relay.attached = null;
}

/// A path's listener. Passes on its reports while it's the current one.
const Relay = struct {
    paths: *Paths,
    kind: Kind,

    /// The last frame the listener got. The path holds the references, so only compare it.
    attached: ?presents.Frame = null,

    fn isCurrent(r: *Relay) bool {
        return r.paths.current.load(.acquire) == @backingInt(r.kind);
    }

    pub fn onAttach(r: *Relay, f: *const presents.Frame) void {
        const p = r.paths;
        if (p.current.cmpxchgStrong(nobody, @backingInt(r.kind), .acq_rel, .acquire)) |current| if (current != @backingInt(r.kind)) return;
        r.attached = f.*;
        p.listener.attach(p.listener.ctx, f);
    }

    pub fn onFrame(r: *Relay, f: *const presents.Frame) void {
        if (r.isCurrent()) r.paths.listener.frame(r.paths.listener.ctx, f);
    }

    pub fn onShown(r: *Relay, f: *const presents.Frame) void {
        if (r.isCurrent()) r.paths.listener.shown(r.paths.listener.ctx, f);
    }

    pub fn onResize(r: *Relay, f: *const presents.Frame) void {
        if (r.isCurrent()) r.paths.listener.resize(r.paths.listener.ctx, f);
    }

    pub fn onDetach(r: *Relay, f: *const presents.Frame) void {
        if (!r.isCurrent()) return;
        r.paths.listener.detach(r.paths.listener.ctx, f);
        r.attached = null;
        r.paths.current.store(nobody, .release);
    }

    pub fn onPresented(r: *Relay) void {
        if (r.kind != .dxgi and !r.paths.claimed.load(.acquire)) r.paths.claim(r.kind);
    }
};

const tests = struct {
    const hook = @import("host_hook");
    const devices = @import("lib_devices");

    const testing = std.testing;

    fn gone(p: *Paths) void {
        if (!p.destroy() or !hook.deinit()) @panic("a call never left a hook");
    }

    test "what's loaded is hooked, and reported till it's destroyed" {
        const s: devices.d3d11.SwapChain = try .create();
        defer s.destroy();
        var recorder: presents.Recorder = .{};
        const p = try create(testing.allocator, .of(presents.Recorder, &recorder), .{});
        {
            defer gone(p);
            p.enable();
            try testing.expect(p.isHooked(.dxgi));
            s.present();
            s.present();
            try testing.expectEqual(1, recorder.attaches);
            try testing.expectEqual(2, recorder.frames);
            try testing.expectEqual(2, recorder.shown);
            try testing.expect(recorder.in_order);
            try testing.expectEqual(@intFromPtr(s.swap_chain), recorder.last.?.device.get().?.d3d11.swapChain);
            try testing.expect(s.resize(128, 96));
            try testing.expectEqual(1, recorder.resizes);
        }
        s.present();
        try testing.expectEqual(2, recorder.frames);
    }

    test "a DLL that loads later is hooked then" {
        if (os.module.findBase(Kind.vulkan.dll()) != null) return error.SkipZigTest;
        var recorder: presents.Recorder = .{};
        const p = try create(testing.allocator, .of(presents.Recorder, &recorder), .{});
        defer gone(p);
        p.enable();
        var game = try devices.vulkan.gameOrSkip(devices.vulkan.Game.srgb);
        defer game.destroy();
        var tries: u32 = 0;
        while (recorder.attaches == 0 and tries < 500) : (tries += 1) {
            os.thread.sleepMs(10);
            _ = try game.present();
        }
        try testing.expectEqual(1, recorder.attaches);
        try testing.expectEqual(.vulkan, recorder.last.?.device.tag);
    }

    test "a game that made its device before we hooked that is found once its window shows" {
        const s: devices.d3d11.SwapChain = try .create();
        defer s.destroy();
        var recorder: presents.Recorder = .{};
        const p = try create(testing.allocator, .of(presents.Recorder, &recorder), .{ .early = true, .grace_ms = 0 });
        defer gone(p);
        p.enable();
        s.present();
        try testing.expectEqual(0, recorder.attaches);

        _ = os.sys.Win32.UI.WindowsAndMessaging.ShowWindow(s.window, .SW_SHOWNOACTIVATE);
        var tries: u32 = 0;
        while (recorder.attaches == 0 and tries < 500) : (tries += 1) {
            os.thread.sleepMs(10);
            s.present();
        }
        try testing.expectEqual(1, recorder.attaches);
        try testing.expectEqual(@intFromPtr(s.swap_chain), recorder.last.?.device.get().?.d3d11.swapChain);
    }

    test "D3D9's presents are the game's, and the other paths are unhooked" {
        // Presents first, like a driver that shows D3D9's frames through DXGI
        const swap_chain: devices.d3d11.SwapChain = try .create();
        defer swap_chain.destroy();
        const device: devices.d3d9.Device = try .create(.{});
        defer device.destroy();
        var recorder: presents.Recorder = .{};
        const p = try create(testing.allocator, .of(presents.Recorder, &recorder), .{});
        defer gone(p);
        p.enable();
        swap_chain.present();
        try testing.expectEqual(.d3d11, recorder.last.?.device.tag);

        try testing.expect(device.present());
        try testing.expectEqual(1, recorder.detaches);
        try testing.expectEqual(2, recorder.attaches);
        try testing.expectEqual(.d3d9, recorder.last.?.device.tag);
        try testing.expect(!p.isHooked(.dxgi));
        swap_chain.present();
        try testing.expectEqual(2, recorder.frames);
        try testing.expect(device.reset(128, 96));
        try testing.expectEqual(1, recorder.resizes);
        try testing.expect(device.present());
        try testing.expectEqual(3, recorder.frames);
    }

    test "the next runtime hooks only the path the game was known to present through" {
        const swap_chain: devices.d3d11.SwapChain = try .create();
        defer swap_chain.destroy();
        const device: devices.d3d9.Device = try .create(.{});
        defer device.destroy();
        var recorder: presents.Recorder = .{};
        const listener: presents.Listener = .of(presents.Recorder, &recorder);
        var w: Writer = .init(testing.allocator);
        defer w.deinit();
        {
            const p = try create(testing.allocator, listener, .{});
            defer gone(p);
            p.enable();
            try testing.expect(device.present());
            try p.handOver(&w);
        }
        const block = try testing.allocator.alignedAlloc(u8, .fromByteUnits(@import("lib_handover").alignment), w.size());
        w.write(block);
        const p = blk: {
            defer testing.allocator.free(block);
            break :blk try create(testing.allocator, listener, .{ .from = Reader.at(@intFromPtr(block.ptr)) });
        };
        defer gone(p);
        p.enable();
        try testing.expect(p.isHooked(.d3d9) and !p.isHooked(.dxgi) and !p.isHooked(.opengl));
        try testing.expect(device.present());
        try testing.expectEqual(2, recorder.frames);
        try testing.expectEqual(.d3d9, recorder.last.?.device.tag);
    }
};

test {
    _ = tests;
}
