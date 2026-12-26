//! `Wraith.DrawnFrame`: a frame of the game's that was taken, for a plugin.

const std = @import("std");
const math = @import("lib_math");
const lib_gpu = @import("lib_gpu");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const host_gpu = @import("host_gpu");
const jobs = @import("../jobs.zig");
const Images = @import("Images.zig");
const Graphics = @import("Graphics.zig");
const Phases = @import("Phases.zig");
const Preview = @import("Preview.zig");
const Reads = @import("Reads.zig");
const Saved = @import("Saved.zig");
const TextureView = @import("TextureView.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Drawn = @This();
const gpa = usage.heap.named("render");
const log = std.log.scoped(.render);

pub const Taken = skry.Result(W.CaptureError, W.DrawnFrame);

thing: Things.Thing,
frame: *host_gpu.Frame,

/// Null if it was taken without.
saved: ?*Saved,

/// Whether its spots' lists hadn't room for all of them.
is_full: bool,

/// Its picture's size, then those of what's stretched to it.
shapes: []const math.Size,

/// The game's next frame that's whole, by a task of the plugin's.
pub fn take(things: *Things, how: W.FrameTaking) Skry.Promise(Taken) {
    return jobs.later(things.tasks, Taken, null, .{ things, how }, struct {
        fn work(of: *Things, with: W.FrameTaking, _: std.mem.Allocator) Taken {
            return .from(taken(of, with));
        }
    }.work);
}

fn taken(things: *Things, how: W.FrameTaking) W.CaptureError.Error!W.DrawnFrame {
    const r = things.tasks.runtime;
    try start(things, how, null);
    var x = try wait(things, how);
    var is_full = false;
    // Its spots' lists were too short
    while (needed(things, &x) catch |err| {
        dropTaken(&x);
        return err;
    }) |room| {
        start(things, how, room) catch |err| {
            log.warn("can't tell every draw's pixels, which takes room for {any}: {t}", .{ room, err });
            is_full = true;
            break;
        };
        dropTaken(&x);
        x = try wait(things, how);
    }
    Reads.shrink(&things.display.graphics, &x, how) catch |err| log.warn("a frame's copies stay as big as they are: {t}", .{err});
    const shapes = shapesOf(things, &x, is_full) catch |err| {
        dropTaken(&x);
        return err;
    };
    if (!is_full) tellPixels(&x) catch {
        dropTaken(&x);
        return rt.explain(r, error.Failed, "out of memory", .{});
    };
    return create(things, x.frame, x.saved, is_full, shapes) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}

/// How many each draw wrote.
fn tellPixels(x: *const Reads.Taken) error{OutOfMemory}!void {
    const lists = (x.saved orelse return).spots orelse return;
    const all = try lists.pixels(gpa);
    defer gpa.free(all);
    for (x.frame.given, x.frame.commands.items) |*to, *c| if (c.spots.draw < all.len) {
        to.pixels = .from(all[c.spots.draw]);
    };
}

/// In the frame's arena.
fn shapesOf(things: *Things, x: *const Reads.Taken, is_full: bool) W.CaptureError.Error![]const math.Size {
    const f = x.frame;
    const r = things.tasks.runtime;
    const no_memory = "out of memory";
    var out: std.ArrayList(math.Size) = .empty;
    const a = f.arena.allocator();
    out.append(a, x.size) catch return rt.explain(r, error.Failed, no_memory, .{});
    const s = (if (isSpotted(f)) x.saved else null) orelse return out.items;
    const covers = gpa.alloc(bool, f.commands.items.len) catch return rt.explain(r, error.Failed, no_memory, .{});
    defer gpa.free(covers);
    @memset(covers, false);
    while (true) {
        var points: [host_gpu.Shapes.covering.len]host_gpu.Point = undefined;
        for (host_gpu.Shapes.covering, &points) |at, *p| p.* = .of(at[0], at[1], out.getLast());
        const drew = ask(s, f, &points, is_full, gpa) catch return rt.explain(r, error.Failed, no_memory, .{});
        defer gpa.free(drew);
        for (covers, 0..) |*all, i| {
            const has_all = for (0..points.len) |n| {
                if (drew[n * covers.len + i] != .yes) break false;
            } else true;
            all.* = all.* or has_all;
        }
        const next = host_gpu.Shapes.stretched(gpa, f, out.items, covers, things.display.graphics.textures()) catch return rt.explain(r, error.Failed, no_memory, .{});
        out.append(a, next orelse return out.items) catch return rt.explain(r, error.Failed, no_memory, .{});
    }
}

fn dropTaken(x: *const Reads.Taken) void {
    if (x.saved) |s| s.destroy();
    x.frame.destroy();
}

/// How much room its spots' lists need, if they had too little.
fn needed(things: *Things, x: *const Reads.Taken) W.CaptureError.Error!?lib_gpu.Lists.Room {
    const s = x.saved orelse return null;
    const lists = s.spots orelse return null;
    Reads.readSpots(&things.display.graphics, lists) catch |err| return failed(things.tasks.runtime, err);
    return lists.needed();
}

/// With `room` for spots, if it's to have more than the last.
fn start(things: *Things, how: W.FrameTaking, room: ?lib_gpu.Lists.Room) W.CaptureError.Error!void {
    const g = &things.display.graphics;
    while (true) {
        try Images.enterFrame(things);
        const before = g.reads.spots_room;
        if (room) |x| g.reads.spots_room = .{ .heads = @max(before.heads, x.heads), .entries = @max(before.entries, x.entries) };
        const started = Reads.startTaking(g, how);
        // The frames after can't have it either
        _ = started catch {
            g.reads.spots_room = before;
        };
        Phases.hop(things.tasks.fibers, null) catch {};
        // Another's is first
        if (started catch |err| return failed(things.tasks.runtime, err)) return;
    }
}

/// The frame that was started.
fn wait(things: *Things, how: W.FrameTaking) W.CaptureError.Error!Reads.Taken {
    const g = &things.display.graphics;
    const r = things.tasks.runtime;
    const fibers = things.tasks.fibers;
    var x = while (true) {
        Images.enterFrame(things) catch |err| {
            Reads.stopTaking(g);
            return err;
        };
        const given = Reads.taken(g, how.pictures);
        Phases.hop(fibers, null) catch {};
        if (given catch |err| return failed(r, err)) |x| break x;
    };
    Reads.tell(g, &x) catch |err| {
        dropTaken(&x);
        return failed(r, err);
    };
    return x;
}

fn failed(r: rt.Runtime, err: Reads.Error) W.CaptureError.Error {
    return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game isn't drawing", .{}),
        error.DeviceLost => rt.explain(r, error.Failed, "the game's graphics device is lost", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        else => rt.explain(r, error.Failed, "taking the frame failed: {t}", .{err}),
    };
}

/// `frame` and `saved` are its own from here, and gone if it fails.
fn create(things: *Things, frame: *host_gpu.Frame, saved: ?*Saved, is_full: bool, shapes: []const math.Size) error{ OutOfMemory, Closing }!W.DrawnFrame {
    errdefer {
        if (saved) |s| s.destroy();
        frame.destroy();
    }
    const d = try gpa.create(Drawn);
    errdefer gpa.destroy(d);
    d.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .frame = frame, .saved = saved, .is_full = is_full, .shapes = shapes };
    try things.add(&d.thing);
    return .from(d);
}

/// Stays until none of its plugin's code runs, as it may be in use.
fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const d = t.as(Drawn);
    if (d.saved) |s| s.destroy();
    d.frame.destroy();
    gpa.destroy(d);
}

fn commandAt(d: *Drawn, i: u32) ?*const host_gpu.Frame.Command {
    const all = d.frame.commands.items;
    return if (i < all.len) &all[i] else null;
}

fn programAt(d: *Drawn, i: u32) ?*const host_gpu.Frame.Drawer {
    const c = d.commandAt(i) orelse return null;
    return if (c.program == host_gpu.Frame.none) null else &d.frame.programs.items[c.program];
}

// `Wraith.DrawnFrame`

pub fn drop(d: *Drawn) void {
    d.thing.drop();
}

pub fn passes(d: *Drawn) skry.ConstSlice(W.DrawnPass) {
    return .from(d.frame.passes);
}

pub fn commands(d: *Drawn) skry.ConstSlice(W.DrawnCommand) {
    return .from(d.frame.given);
}

pub fn textures(d: *Drawn, command: u32) skry.ConstSlice(W.DrawnTexture) {
    const span = (d.commandAt(command) orelse return .from(&.{})).textures;
    return .from(d.frame.textures.items[span.first..][0..span.count]);
}

pub fn shaders(d: *Drawn, command: u32) skry.ConstSlice(W.SeenShader) {
    return .from((d.programAt(command) orelse return .from(&.{})).shaders);
}

pub fn state(d: *Drawn, command: u32) skry.Opt(W.DrawState) {
    return .from((d.commandAt(command) orelse return .none).state);
}

pub fn missed(d: *Drawn) u32 {
    return d.frame.missed;
}

pub fn hasSpots(d: *Drawn) bool {
    return isSpotted(d.frame);
}

fn isSpotted(f: *const host_gpu.Frame) bool {
    for (f.commands.items) |*c| if (c.spots.draw != host_gpu.Frame.none) return true;
    return false;
}

pub fn sizes(d: *Drawn) skry.ConstSlice(math.Size) {
    return .from(d.shapes);
}

const Spotted = skry.Result(W.CaptureError, skry.ConstSlice(W.Drew));

pub fn drewAt(d: *Drawn, at: math.Vec2f) Skry.Promise(Spotted) {
    return jobs.later(d.thing.things.tasks, Spotted, &d.thing, .{ d, at }, struct {
        fn work(of: *Drawn, spot: math.Vec2f, a: std.mem.Allocator) Spotted {
            return .from(if (of.spotted(spot, a)) |all| skry.ConstSlice(W.Drew).from(all) else |err| err);
        }
    }.work);
}

fn spotted(d: *Drawn, at: math.Vec2f, a: std.mem.Allocator) W.CaptureError.Error![]const W.Drew {
    const things = d.thing.things;
    const r = things.tasks.runtime;
    const s = (if (d.hasSpots()) d.saved else null) orelse return rt.explain(r, error.Failed, "this frame was taken without spots", .{});
    const points = a.alloc(host_gpu.Point, d.shapes.len) catch return rt.explain(r, error.Failed, "out of memory", .{});
    for (points, d.shapes) |*p, shape| p.* = .of(at.x, at.y, shape);
    const all = ask(s, d.frame, points, d.is_full, a) catch return rt.explain(r, error.Failed, "out of memory", .{});
    // Each is only of one shape
    const out = all[0..d.frame.commands.items.len];
    for (all[out.len..], out.len..) |drew, i| if (drew != .unknown) {
        out[i % out.len] = drew;
    };
    return out;
}

/// Which of `f`'s commands wrote each of `points`: all of them for the first, then the next. In `a`.
fn ask(s: *const Saved, f: *const host_gpu.Frame, points: []const host_gpu.Point, is_full: bool, a: std.mem.Allocator) error{OutOfMemory}![]W.Drew {
    const count = f.commands.items.len;
    const out = try a.alloc(W.Drew, count * points.len);
    errdefer a.free(out);
    @memset(out, .unknown);
    const lists = s.spots orelse return out;
    // What wrote each pixel that's asked for
    var known: std.array_hash_map.Auto(lib_gpu.Lists.Place, std.DynamicBitSetUnmanaged) = .empty;
    defer {
        for (known.values()) |*x| x.deinit(gpa);
        known.deinit(gpa);
    }
    for (points, 0..) |*at, nth| for (f.commands.items, out[nth * count ..][0..count]) |*c, *to| {
        if (c.spots.draw == host_gpu.Frame.none) continue;
        const pixel = switch (at.place(c.spots.view, c.spots.size, c.spots.is_up)) {
            .at => |x| x,
            .outside => {
                to.* = .no;
                continue;
            },
            .unknown => continue,
        };
        const place: lib_gpu.Lists.Place = .{ .width = c.spots.size[0], .height = c.spots.size[1], .x = pixel[0], .y = pixel[1] };
        const wrote = known.getPtr(place) orelse new: {
            try known.ensureUnusedCapacity(gpa, 1);
            var all: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, lists.draws);
            lists.at(place, &all);
            known.putAssumeCapacity(place, all);
            break :new known.getPtr(place).?;
        };
        to.* = if (c.spots.draw < wrote.bit_length and wrote.isSet(c.spots.draw)) .yes else if (is_full) .unknown else .no;
    };
    return out;
}

pub fn copyAfter(d: *Drawn, pass: u32, handle: u64) ?u32 {
    const number = d.frame.copyAfter(pass, handle) orelse return null;
    return if (d.saved == null or number == host_gpu.Frame.none) null else number;
}

pub fn previewAfter(d: *Drawn, pass: u32, handle: u64, side: u32) Ui.Picture {
    const s = d.saved orelse return .none;
    const number = d.copyAfter(pass, handle) orelse return .none;
    return Preview.create(d.thing.things, .{ .copy = .{ .of = s.id, .number = number } }, side) catch .none;
}

pub fn viewAfter(d: *Drawn, pass: u32, handle: u64) W.TextureView {
    return d.viewOf(d.copyAfter(pass, handle) orelse return .none);
}

pub fn view(d: *Drawn) W.TextureView {
    return d.viewOf(Saved.finished);
}

fn viewOf(d: *Drawn, number: u32) W.TextureView {
    const s = d.saved orelse return .none;
    if (number == host_gpu.Frame.none or !s.has(number)) return .none;
    return TextureView.create(d.thing.things, .{ .copy = .{ .of = s.id, .number = number } }) catch .none;
}

pub fn readAfter(d: *Drawn, pass: u32, handle: u64) Skry.Promise(Images.Captured) {
    return jobs.later(d.thing.things.tasks, Images.Captured, &d.thing, .{ d, pass, handle }, struct {
        fn work(of: *Drawn, in: u32, texture: u64, _: std.mem.Allocator) Images.Captured {
            const r = of.thing.things.tasks.runtime;
            if (of.saved == null) return .from(rt.explain(r, error.Failed, "this frame was taken without pictures", .{}));
            return .from(of.readCopy(of.copyAfter(in, texture) orelse
                return .from(rt.explain(r, error.Failed, "this frame has no copy of 0x{x} by pass {d}", .{ texture, in }))));
        }
    }.work);
}

pub fn read(d: *Drawn) Skry.Promise(Images.Captured) {
    return jobs.later(d.thing.things.tasks, Images.Captured, &d.thing, .{d}, struct {
        fn work(of: *Drawn, _: std.mem.Allocator) Images.Captured {
            return .from(of.readCopy(Saved.finished));
        }
    }.work);
}

/// All of the game's own texture, while that's still what was copied. Null if it isn't.
fn readLive(things: *Things, s: *Saved, number: u32) W.CaptureError.Error!?W.Image {
    const g = &things.display.graphics;
    try Images.enterFrame(things);
    const game: Graphics.OnGame = .{ .of = g, .heard = host_gpu.previewed.load(.monotonic) };
    var why: Reads.Unsupported = .not_2d;
    const started: ?Reads.Error!Reads.Reading = if (game.liveOf(s.id, number)) |handle| Reads.start(g, handle, .{}, null, &why) else null;
    Phases.hop(things.tasks.fibers, null) catch {};
    const reading = (started orelse return null) catch return null;
    const c = Reads.finish(g, reading, Images.gpa) catch return null;
    return Images.Image.create(things, Images.infoOf(&c), c.pixels) catch |err| rt.explain(things.tasks.runtime, error.Failed, "{t}", .{err});
}

fn readCopy(d: *Drawn, number: u32) W.CaptureError.Error!W.Image {
    const things = d.thing.things;
    const r = things.tasks.runtime;
    const s = d.saved orelse return rt.explain(r, error.Failed, "this frame was taken without pictures", .{});
    // It couldn't even be written down
    if (number == host_gpu.Frame.none) return rt.explain(r, error.Failed, "out of memory", .{});
    var why: Reads.Unsupported = .not_2d;
    const g = &things.display.graphics;
    if (g.reads.saved.liveOf(s.id, number) != null) if (try readLive(things, s, number)) |image| return image;
    const x = s.get(number, &why) catch |err| return switch (err) {
        error.OutOfMemory => rt.explain(r, error.Failed, "too little memory is left to copy what this step drew", .{}),
        else => |e| Images.unread(r, e, why),
    };
    defer x.release();
    const c = Reads.readShared(g, x, Images.gpa) catch |err| return Images.unread(r, err, why);
    return Images.Image.create(things, Images.infoOf(&c), c.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}
