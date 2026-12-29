//! Which cameras live pictures show in place of the game's frame, and what the plugin that draws them made. Any thread.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const CameraControls = @import("CameraControls.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const CameraPictures = @This();

/// How long one's drawn after it was last shown, in nanoseconds.
const wanted_for = 250 * std.time.ns_per_ms;

/// How long a new size has to last, so a dragged edge doesn't make a texture each frame.
const settled_for = 150 * std.time.ns_per_ms;

a: std.mem.Allocator,

/// For all that follows.
lock: os.sync.Mutex = .{},

/// The live pictures that show a camera.
all: std.ArrayList(*One) = .empty,

/// The newest draws them.
drawers: std.ArrayList(*Drawer) = .empty,

last_id: u32 = 0,

/// Null in tests without the host's plugin.
controls: ?*CameraControls = null,

pub const One = struct {
    id: u32,
    camera: W.EntityId,

    /// What it's drawn at.
    size: math.Size,

    /// What it was last asked at, and since when.
    asked_size: math.Size,
    asked_since: u64,

    /// When it was last shown.
    shown: u64,

    drawn: ?Drawn = null,

    /// In the texture before, shown till the new one's there.
    before: ?Drawn = null,
};

pub const Drawn = struct { handle: u64, is_up: bool, seen: gpu.Shared.Frame.Seen };

pub fn deinit(p: *CameraPictures) void {
    std.debug.assert(p.all.items.len == 0 and p.drawers.items.len == 0);
    p.all.deinit(p.a);
    p.drawers.deinit(p.a);
}

/// Its caller's until `remove`.
pub fn add(p: *CameraPictures, camera: W.EntityId, size: math.Size) error{OutOfMemory}!*One {
    const x = try p.a.create(One);
    errdefer p.a.destroy(x);
    const now = os.time.nanos();
    p.lock.lock();
    defer p.lock.unlock();
    p.last_id +%= 1;
    x.* = .{ .id = p.last_id, .camera = camera, .size = size, .asked_size = size, .asked_since = now, .shown = now };
    try p.all.append(p.a, x);
    return x;
}

pub fn remove(p: *CameraPictures, x: *One) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        _ = p.all.swapRemove(std.mem.findScalar(*One, p.all.items, x).?);
    }
    p.a.destroy(x);
}

/// True if it's of another camera now.
pub fn change(p: *CameraPictures, x: *One, camera: W.EntityId, size: math.Size) bool {
    const now = os.time.nanos();
    p.lock.lock();
    defer p.lock.unlock();
    const is_new = x.camera != camera;
    if (is_new) {
        x.camera = camera;
        x.drawn = null;
        x.before = null;
    }
    if (!std.meta.eql(x.asked_size, size)) {
        x.asked_size = size;
        x.asked_since = now;
    } else if (now -| x.asked_since > settled_for) x.size = size;
    return is_new;
}

/// What it's in, and has it drawn for now.
pub fn show(p: *CameraPictures, x: *One) ?u64 {
    p.lock.lock();
    defer p.lock.unlock();
    x.shown = os.time.nanos();
    return if (x.drawn) |d| d.handle else null;
}

/// What was last drawn into one of their textures.
pub fn drawnIn(p: *CameraPictures, handle: u64) ?Drawn {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |x| for ([_]?Drawn{ x.drawn, x.before }) |one| if (one) |d| if (d.handle == handle) return d;
    return null;
}

pub fn canShow(p: *CameraPictures) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return p.drawers.items.len != 0;
}

/// A `Wraith.CameraPictures`.
const Drawer = struct {
    thing: Things.Thing,
    of: *CameraPictures,

    pub fn wanted(d: *Drawer) skry.ConstSlice(W.CameraPicture) {
        const a = Answers.fresh() catch return .empty;
        const p = d.of;
        const now = os.time.nanos();
        p.lock.lock();
        defer p.lock.unlock();
        if (p.drawers.getLastOrNull() != d) return .empty;
        const out = a.alloc(W.CameraPicture, p.all.items.len) catch return .empty;
        var n: usize = 0;
        for (p.all.items) |x| if (now -| x.shown < wanted_for) {
            out[n] = .{ .id = x.id, .camera = x.camera, .size = x.size };
            n += 1;
        } else {
            // Its texture may be freed from here
            x.before = x.drawn orelse x.before;
            x.drawn = null;
        };
        return .from(@as([]const W.CameraPicture, out[0..n]));
    }

    pub fn drew(d: *Drawer, picture: W.CameraPicture, texture: u64, lens: W.Camera, isLastRowFirst: bool) void {
        const p = d.of;
        p.lock.lock();
        defer p.lock.unlock();
        if (p.drawers.getLastOrNull() != d) return;
        for (p.all.items) |x| if (x.id == picture.id and x.camera == picture.camera) {
            if (x.drawn) |last| if (last.handle != texture) {
                x.before = last;
            };
            x.drawn = .{ .handle = texture, .is_up = isLastRowFirst, .seen = .{ .view = lens.view, .projection = lens.projection.mul(lens.screen) } };
        };
    }

    pub fn drop(d: *Drawer) void {
        d.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const d = t.as(Drawer);
        {
            const p = d.of;
            p.lock.lock();
            defer p.lock.unlock();
            const at = std.mem.findScalar(*Drawer, p.drawers.items, d).?;
            // Its textures go with it, but what's shown stays till then
            if (at + 1 == p.drawers.items.len) for (p.all.items) |x| {
                x.before = x.drawn orelse x.before;
                x.drawn = null;
            };
            _ = p.drawers.orderedRemove(at);
        }
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const d = t.as(Drawer);
        d.of.a.destroy(d);
    }
};

pub fn addDrawer(p: *CameraPictures, things: *Things) error{ OutOfMemory, Closing }!W.CameraPictures {
    const d = try p.a.create(Drawer);
    errdefer p.a.destroy(d);
    // Its holder's reference, and the list's
    d.* = .{ .thing = .{ .things = things, .end = Drawer.end, .destroy = Drawer.destroy, .refs = .init(2) }, .of = p };
    p.lock.lock();
    defer p.lock.unlock();
    try p.drawers.ensureUnusedCapacity(p.a, 1);
    try things.add(&d.thing);
    for (p.all.items) |x| x.drawn = null;
    p.drawers.appendAssumeCapacity(d);
    return .from(d);
}
