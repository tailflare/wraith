//! Adds which pixels draws write to `Lists`, on a device of ours, for an API without compute shaders. On one thread.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d11 = @import("root.zig");
const Shared = @import("../Shared.zig");
const Viewer = @import("Viewer.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;
const Failure = root.Failure;
const Lists = root.Lists;
const check = dxgi.check;
const Adder = @This();

/// How many draws a canvas has.
pub const channels = 4;

on: d3d11.drawing.On,
device: *d3d11.Device,
spots: *d3d11.Spots,
viewer: Viewer,
pack: *D.ID3D11ComputeShader,

/// Those that aren't added yet, or that the GPU still reads. The oldest first.
canvases: std.ArrayList(Canvas) = .empty,

const Canvas = struct {
    it: *Shared,

    /// The depth before, where `it` is one after its only draw.
    before: ?*Shared = null,

    adding: [channels]Lists.Adding,
    count: usize,

    /// The mark after they're added.
    added: ?u64 = null,

    fn isReady(c: *const Canvas) bool {
        return c.it.isReady() and if (c.before) |x| x.isReady() else true;
    }

    fn drop(c: *const Canvas) void {
        c.it.release();
        if (c.before) |x| x.release();
    }
};

pub fn create(a: std.mem.Allocator, room: Lists.Room) root.Error!*Adder {
    const x = try a.create(Adder);
    errdefer a.destroy(x);
    const on = d3d11.drawing.On.createQuiet() catch return error.Unsupported;
    errdefer on.release();
    const device: *d3d11.Device = try .create(a, on.device, on.context, .d3d11);
    errdefer device.release();
    const spots: *d3d11.Spots = try .create(a, device, room);
    errdefer spots.drop();
    var viewer: Viewer = try .init(on);
    errdefer viewer.deinit(a);
    const code = root.shaders.dxbc.csSpotsChannel;
    var pack: *D.ID3D11ComputeShader = undefined;
    try check(on.device.CreateComputeShader(@constCast(code.ptr), code.len, null, &pack));
    x.* = .{ .on = on, .device = device, .spots = spots, .viewer = viewer, .pack = pack };
    return x;
}

pub fn destroy(x: *Adder) void {
    const a = x.device.a;
    x.empty();
    x.canvases.deinit(a);
    com.release(x.pack);
    x.viewer.deinit(a);
    x.spots.drop();
    x.device.release();
    x.on.release();
    a.destroy(x);
}

fn empty(x: *Adder) void {
    if (x.canvases.items.len != 0) x.on.settle();
    for (x.canvases.items) |*c| c.drop();
    x.canvases.clearRetainingCapacity();
}

/// For another frame.
pub fn clear(x: *Adder) Failure!void {
    x.empty();
    try x.spots.clear();
}

/// Has `it` added once it's ready, whose first channels have `adding`. Owns it unless it fails.
pub fn give(x: *Adder, it: *Shared, adding: []const Lists.Adding) error{OutOfMemory}!void {
    const c = try x.canvases.addOne(x.device.a);
    c.* = .{ .it = it, .adding = undefined, .count = adding.len };
    @memcpy(c.adding[0..adding.len], adding);
}

/// Has what a draw wrote of a depth added, from that after it and `before`. Owns them unless it fails.
pub fn compare(x: *Adder, it: *Shared, before: *Shared, adding: Lists.Adding) error{OutOfMemory}!void {
    const c = try x.canvases.addOne(x.device.a);
    c.* = .{ .it = it, .before = before, .adding = undefined, .count = 1 };
    c.adding[0] = adding;
}

/// Why Direct3D says our device is lost, 0 if it isn't.
pub fn lostBy(x: *const Adder) u32 {
    return com.code(x.on.device.GetDeviceRemovedReason());
}

/// The first that isn't ready.
pub fn oldest(x: *const Adder) ?*Shared {
    return for (x.canvases.items) |*c| {
        if (!c.it.isReady()) break c.it;
    } else null;
}

/// Adds those that are ready, and lets go of those it's done with.
pub fn step(x: *Adder) root.Error!void {
    for (x.canvases.items) |*c| if (c.added == null and c.isReady()) {
        try x.add(c);
        c.added = try x.device.send();
    };
    const reached = try x.device.reached();
    while (x.canvases.items.len != 0) {
        const c = &x.canvases.items[0];
        if ((c.added orelse return) > reached) return;
        c.drop();
        _ = x.canvases.orderedRemove(0);
    }
}

fn add(x: *Adder, c: *const Canvas) root.Error!void {
    // Opening another can move this one
    const texture = (try x.viewer.open(x.device.a, c.it)).texture;
    if (c.before) |b| {
        const old = (try x.viewer.open(x.device.a, b)).texture;
        const now = try d3d11.Spots.firstLayer(x.on.device, texture, c.it.of.view);
        defer com.release(now);
        const was = try d3d11.Spots.firstLayer(x.on.device, old, b.of.view);
        defer com.release(was);
        return x.spots.run(x.on.context, x.spots.packFor(2, c.it.shape.samples), &c.adding[0], &.{ now, was });
    }
    const view = try x.viewer.seen(texture, c.it.of.view, 1);
    defer com.release(view);
    for (c.adding[0..c.count], 0..) |adding, i| {
        var one = adding;
        one.how.channel = @intCast(i);
        x.spots.run(x.on.context, x.pack, &one, &.{view});
    }
}

/// Gives the lists what's been added, once `step` has added all of them.
pub fn finish(x: *Adder) root.Error!void {
    const lists = x.spots.lists;
    const reading = try x.device.readAll(x.spots.texture, .{ .plain = .r32_uint }, try lists.room.size());
    defer reading.drop();
    x.on.settle();
    try x.device.step();
    const read = try reading.get(x.device.a);
    defer x.device.a.free(read.pixels);
    try lists.give(read.pixels);
}
