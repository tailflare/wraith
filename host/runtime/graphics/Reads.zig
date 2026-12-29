//! Reads the game's textures and frames back. The render thread only starts one, and never waits for the GPU.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const usage = @import("lib_usage");
const lib_gpu = @import("lib_gpu");
const host_gpu = @import("host_gpu");
const Graphics = @import("Graphics.zig");
pub const Saved = @import("Saved.zig");
const W = @import("wraith").Wraith;

const log = std.log.scoped(.graphics);
const Reads = @This();
const Device = lib_gpu.Device;
const Shared = lib_gpu.Shared;
const Ours = @import("Ours.zig");
const Clock = lib_gpu.Clock;
const Lists = lib_gpu.Lists;
pub const Reading = lib_gpu.Reading;
pub const Unsupported = lib_gpu.Unsupported;

const gpa = usage.heap.named("render");

/// How long the graphics card gets, in milliseconds.
pub const patience = 5000;

/// `D3D12_RESOURCE_STATE_ALL_SHADER_RESOURCE`.
const shader_read = 0xC0;

/// `VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL`.
const shader_read_layout = 5;

pub const Error = lib_gpu.Error || error{ NoFrames, Unknown };

/// The game's. Render thread only.
device: ?Device = null,

/// Its next user has it made again.
is_failed: bool = false,

/// Times what's drawn. Lists the game's recording can have it, so it stays.
clock: ?Clock = null,

/// What the lists of a frame's spots have room for. Grows as needed. Render thread only.
spots_room: Lists.Room = .{},

/// When the last frame that was asked for was, in nanoseconds.
asked: u64 = 0,

/// One's being taken, so what's written has to be heard from here on. Render thread only.
is_taking: bool = false,

saved: Saved.List = .{},

/// Before the game's device goes.
pub fn letGo(r: *Reads, observer: ?*host_gpu.Observer) void {
    {
        const ours: Ours = .enter();
        defer ours.leave();
        r.saved.letGo();
    }
    // It can be using the device
    if (observer) |o| {
        inline for (.{ "d3d9", "d3d10", "d3d11", "d3d12", "opengl", "vulkan" }) |api| @field(o, api).uses.taking.stop();
        if (lib_gpu.has_d3d8) o.d3d8.uses.taking.stop();
    }
    if (r.clock) |c| {
        if (observer) |o| switch (c) {
            .d3d9 => o.d3d9.uses.dropClock(),
            // D3D10's is one too
            .d3d11 => {
                o.d3d10.uses.dropClock();
                o.d3d11.uses.dropClock();
            },
            .d3d12 => o.d3d12.uses.dropClock(),
            .opengl => o.opengl.uses.dropClock(),
            .vulkan => o.vulkan.uses.dropClock(),
        };
        c.destroy();
    }
    r.clock = null;
    if (r.device) |d| d.release();
    r.device = null;
    r.is_failed = false;
}

/// Call once a frame, for those on their way.
pub fn step(r: *Reads) void {
    const ours: Ours = .enter();
    defer ours.leave();
    const d = r.device orelse return;
    d.step() catch |err| {
        if (err != error.DeviceLost) log.warn("what's read from the game's graphics device is lost: {t}", .{err});
        r.is_failed = true;
    };
}

/// The one on the game's device.
pub fn deviceOf(g: *Graphics, on: anytype) lib_gpu.Failure!Device {
    const r = &g.reads;
    if (r.device) |x| if (r.is_failed or !x.isOf(on)) r.letGo(g.observer);
    if (r.device == null) {
        const ours: Ours = .enter();
        defer ours.leave();
        r.device = try .create(gpa, on);
    }
    return r.device.?;
}

/// Starts reading one of the game's textures, in a draw phase. `said` only counts if it isn't recorded.
pub fn start(g: *Graphics, handle: u64, which: Reading.Which, said: ?W.GameTexture, why: *Unsupported) Error!Reading {
    const game: Graphics.OnGame = .{ .of = g };
    if (g.currentFrame() == null) return error.NoFrames;
    const device = try game.device();
    const ours: Ours = .enter();
    defer ours.leave();
    game.enter();
    defer game.leave();
    const reading = reading: {
        const held = game.hold(handle) catch |err| {
            if (err == error.NotYet) return error.OutOfMemory;
            const t = said orelse return error.Unknown;
            if (device == .vulkan and (g.observer.?.vulkan.seen.knows(handle) or t.size.width == 0 or t.size.height == 0)) return error.Unknown;
            break :reading try Reading.start(gpa, device, asSaid(&t, device), which, why);
        };
        defer game.drop(held);
        break :reading try Reading.start(gpa, device, held.what, which, why);
    };
    errdefer reading.drop();
    reading.sent(device, try device.send(g.waits()));
    return reading;
}

/// One that isn't recorded. Unity and Unreal leave them as shaders read them.
fn asSaid(t: *const W.GameTexture, on: Device) lib_gpu.Texture {
    const state: lib_gpu.State = if (on == .vulkan) .{ .layout = if (t.state == 0) shader_read_layout else @bitCast(t.state) } else .{ .access = if (t.state == 0) shader_read else t.state };
    return .{
        .handle = t.handle,
        .states = .{ .all = state },
        .what = if (on == .vulkan) .{ .format = t.format, .width = t.size.width, .height = t.size.height, .levels = t.levels, .layers = t.layer + @as(u32, if (t.cube) 6 else 1) } else null,
    };
}

/// A copy of the frame about to be shown, for `device` to send. In a draw phase, with nothing of the game's submitted meanwhile.
pub fn shareFrame(g: *Graphics, device: Device, why: *Unsupported) lib_gpu.Error!*Shared {
    const f = g.currentFrame() orelse return error.Failed;
    const x = try device.shareFrame(f.device.get() orelse return error.Failed, .{ .size = .{ f.size.width, f.size.height }, .waits = g.waits() }, why);
    x.of.frame = .{
        .output = switch (f.colorSpace) {
            .scrgb => .scRgb,
            .hdr10 => .hdr10,
            else => .srgb,
        },
        .white = f.sdrWhite,
        .at = os.time.nanos(),
        .seen = if (g.layers) |l| l.seen() else null,
    };
    return x;
}

/// As `shareFrame`, on its way already.
pub fn startFrame(g: *Graphics, why: *Unsupported) Error!*Shared {
    const f = g.currentFrame() orelse return error.NoFrames;
    const device = try deviceOf(g, f.device.get() orelse return error.NoFrames);
    const ours: Ours = .enter();
    defer ours.leave();
    const on = g.modern();
    if (on) |m| switch (m) {
        inline else => |x| x.hold(),
    };
    defer if (on) |m| switch (m) {
        inline else => |x| x.carryOn(),
    };
    const x = try shareFrame(g, device, why);
    errdefer x.release();
    device.sent(x, try device.send(g.waits()));
    return x;
}

/// What's in `x`, off the render thread. It's `a`'s.
pub fn readShared(g: *Graphics, x: *Shared, a: std.mem.Allocator) Error!lib_gpu.Read {
    const reading: Reading = .{ .a = gpa, .levels = try gpa.dupe(*Shared, &.{x}) };
    x.retain();
    return finish(g, reading, a);
}

/// Waits for it off the render thread, then drops it. What's read is `a`'s.
pub fn finish(g: *Graphics, reading: Reading, a: std.mem.Allocator) Error!lib_gpu.Read {
    defer reading.drop();
    const Work = struct {
        reading: Reading,
        reader: *lib_gpu.d3d11.Viewer.Reader,
        a: std.mem.Allocator,
        out: Error!lib_gpu.Read = error.Failed,

        fn run(w: *@This()) void {
            if (w.reading.wait(patience)) {
                w.out = w.reading.get(w.reader, w.a);
            } else log.warn("what's read isn't there after {d} ms: {t}", .{ patience, w.reading.levels[0].state.load(.acquire) });
        }
    };
    var work: Work = .{ .reading = reading, .reader = &(try g.viewsOf()).reader, .a = a };
    g.fibers.runBlocking(&work, Work.run);
    return work.out;
}

/// The longest a side of a scaled copy can be.
const most_side = 3840;

/// As `lib_gpu.Taking.With.side`, for a frame of `size`.
fn sideOf(how: W.FrameTaking, size: math.Size) u32 {
    const scale = how.scale.get() orelse return 0;
    const longest: f32 = @floatFromInt(@max(size.width, size.height));
    return @trunc(std.math.clamp(longest * scale, 1, most_side));
}

/// Makes what `x` has of steps as small as `how` says, off the render thread.
pub fn shrink(g: *Graphics, x: *const Taken, how: W.FrameTaking) Error!void {
    const Work = struct {
        saved: *Saved,
        reader: *lib_gpu.d3d11.Viewer.Reader,
        side: u32,
        out: lib_gpu.Failure!void = {},

        fn run(w: *@This()) void {
            w.out = w.saved.shrink(w.reader, w.side);
        }
    };
    const side = sideOf(how, x.size);
    if (side == 0) return;
    var work: Work = .{ .saved = x.saved orelse return, .reader = &(try g.viewsOf()).reader, .side = side };
    const from = os.time.nanos();
    g.fibers.runBlocking(&work, Work.run);
    try work.out;
    log.info("its copies are {d} MB, after {d:.1} ms", .{ x.saved.?.bytes() >> 20, @as(f64, @floatFromInt(os.time.nanos() - from)) / std.time.ns_per_ms });
}

/// Starts taking a frame of the game's, in a draw phase. False if another's being taken.
pub fn startTaking(g: *Graphics, how: W.FrameTaking) Error!bool {
    const f = g.currentFrame() orelse return error.NoFrames;
    const device = try deviceOf(g, f.device.get() orelse return error.NoFrames);
    const r = &g.reads;
    if (r.clock == null) {
        const ours: Ours = .enter();
        defer ours.leave();
        // It's worth having without
        r.clock = Clock.create(device) catch null;
    }
    r.asked = os.time.nanos();
    const with: host_gpu.With = .{ .pictures = how.pictures, .spots = how.spots, .room = r.spots_room, .side = sideOf(how, f.size) };
    const copies = how.pictures or how.spots;
    // They have what's written heard
    _ = try g.viewsOf();
    r.is_taking = true;
    errdefer r.is_taking = false;
    return switch (g.modern() orelse return error.NoFrames) {
        .d3d8 => |x| x.uses.take(null, if (copies) device.d3d8 else null, with),
        .d3d10 => |x| x.uses.take(if (r.clock) |c| c.d3d11 else null, if (copies) device.d3d11 else null, with),
        inline else => |x, api| x.uses.take(if (r.clock) |c| @field(c, @tagName(api)) else null, if (copies) @field(device, @tagName(api)) else null, with),
    };
}

/// The copies of `f`, and of the finished frame for `pictures`. With nothing of the game's submitted meanwhile.
fn save(g: *Graphics, x: anytype, f: *const host_gpu.Frame, pictures: bool) Error!?*Saved {
    const a = x.uses.taking.a;
    var copies = try x.uses.taking.copies(f);
    defer copies.deinit(a);
    var spots = x.uses.taking.takeLists();
    errdefer if (spots) |l| l.release();
    if (copies.all.count() == 0 and !pictures and spots == null) return null;
    const device = g.reads.device orelse return error.DeviceLost;
    const s = try Saved.create(&g.reads.saved, copies.all.count() + 1, spots);
    spots = null;
    errdefer s.destroy();
    if (pictures) {
        var last: Saved.One = .{ .it = error.Failed, .why = .not_2d };
        last.it = shareFrame(g, device, &last.why);
        s.all.putAssumeCapacity(Saved.finished, last);
    }
    var it = copies.all.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.it) |_| {} else |err| log.debug("couldn't copy what a step left, 0x{x}: {s}", .{ e.key_ptr.*, if (err == error.Unsupported) @tagName(e.value_ptr.why) else @errorName(err) });
        s.all.putAssumeCapacity(e.key_ptr.*, .{ .why = e.value_ptr.why, .it = e.value_ptr.it });
    }
    copies.all.clearRetainingCapacity();
    const game: Graphics.OnGame = .{ .of = g, .heard = host_gpu.previewed.load(.monotonic) };
    for (f.commands.items) |*c| for (c.before) |*one| {
        const version = game.versionOf(one.handle) orelse continue;
        // It's been written since
        if (one.writes != version.writes) continue;
        if (s.all.getPtr(one.number)) |to| to.live = .{ .handle = one.handle, .version = version };
    };
    // The game's own commands are all with the GPU by now
    const at = try device.send(g.waits());
    var all = s.all.valueIterator();
    var bytes: u64 = 0;
    while (all.next()) |one| if (one.it) |c| {
        device.sent(c, at);
        bytes += c.shape.bytes();
    } else |_| {};
    if (s.spots) |l| if (l.it) |c| device.sent(c, at);
    var draws: usize = 0;
    var known: usize = 0;
    for (f.commands.items) |*c| if (c.it.kind == .draw) {
        draws += 1;
        known += @intFromBool(c.spots.draw != host_gpu.Frame.none);
    };
    log.info("a frame of {d} commands on {d} queues was taken in {d:.1} ms and {d} tries, missing {d}, with {d} copies of {d} MB, and what {d} of {d} draws wrote", .{ f.commands.items.len, 1 + x.uses.taking.others.items.len, @as(f64, @floatFromInt(os.time.nanos() - g.reads.asked)) / std.time.ns_per_ms, x.uses.taking.tries, f.missed, s.all.count(), bytes >> 20, known, draws });
    return s;
}

/// Has all that `l` has read, off the render thread.
pub fn readSpots(g: *Graphics, l: *Lists) Error!void {
    const read = try readShared(g, l.it orelse return, gpa);
    defer gpa.free(read.pixels);
    try l.give(read.pixels);
}

pub fn stopTaking(g: *Graphics) void {
    g.reads.is_taking = false;
    if (g.modern()) |m| switch (m) {
        inline else => |x| x.uses.taking.stop(),
    };
}

/// The caller's to destroy, once `tell` has been given `times`.
pub const Taken = struct { frame: *host_gpu.Frame, size: math.Size, times: ?lib_gpu.Times, saved: ?*Saved };

/// The frame that's being taken, once it's there. In a draw phase, as with `pictures` the finished frame is copied too.
pub fn taken(g: *Graphics, pictures: bool) Error!?Taken {
    switch (g.modern() orelse return error.NoFrames) {
        inline else => |x| {
            const f = x.uses.taking.taken() orelse return if (x.uses.taking.isAny()) null else error.DeviceLost;
            errdefer f.destroy();
            defer g.reads.is_taking = false;
            const marks = try f.marks(gpa);
            defer gpa.free(marks);
            const ours: Ours = .enter();
            defer ours.leave();
            x.hold();
            defer x.carryOn();
            const saved = try save(g, x, f, pictures);
            return .{ .frame = f, .size = if (g.currentFrame()) |now| now.size else .{ .width = 1, .height = 1 }, .times = if (g.reads.clock) |c| c.read(marks) catch null else null, .saved = saved };
        },
    }
}

/// Waits off the render thread for how long it all took.
pub fn tell(g: *Graphics, x: *Taken) error{OutOfMemory}!void {
    const times = x.times orelse return x.frame.finish(&.{});
    defer times.drop();
    g.fibers.runBlocking(&times, struct {
        fn wait(t: *const lib_gpu.Times) void {
            _ = t.wait(patience);
        }
    }.wait);
    const told = if (times.wait(0)) times.get(gpa) catch null else null;
    defer if (told) |t| gpa.free(t);
    return x.frame.finish(told orelse &.{});
}
