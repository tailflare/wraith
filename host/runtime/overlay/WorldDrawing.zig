//! Something drawn in the game's world: a plugin's own, a `Plain` one or a `Gizmo`. In `Layers` until it ends.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Layers = @import("Layers.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;

const WorldDrawing = @This();

pub const Draw = @typeInfo(@TypeOf(W.Overlay.world)).@"fn".param_types[2].?;

thing: Things.Thing,
host: *Layers,
id: u32 = undefined,

/// What its holder has, which is how it says which it means.
holder: *anyopaque,
paint: *const fn (x: *WorldDrawing, world: *Layers.World, place: Layers.Place) void,
is_gizmo: bool = false,

/// Its plugin's id, a `/` and its key, and what the player sees of it.
name: []const u8 = "",
label: []const u8 = "",
icon: []const u8 = "",

// Under the host's lock

on_game: bool,
shown: bool = true,

/// Held while it's drawn, as several threads may do that.
drawing: os.sync.Mutex = .{},

/// Copies its name. Call `free`, even if this fails.
pub fn call(x: *WorldDrawing, key: []const u8, label: []const u8, icon: []const u8) error{OutOfMemory}!void {
    const a = x.host.a;
    x.name = try std.mem.concat(a, u8, &.{ x.thing.things.id, "/", key });
    x.label = try a.dupe(u8, label);
    x.icon = try a.dupe(u8, icon);
}

pub fn free(x: *const WorldDrawing) void {
    for ([_][]const u8{ x.name, x.label, x.icon }) |text| x.host.a.free(text);
}

/// Adds it to the host, which takes a reference.
pub fn begin(x: *WorldDrawing) error{ OutOfMemory, Closing }!void {
    const o = x.host;
    o.lock.lock();
    defer o.lock.unlock();
    try o.worlds.ensureUnusedCapacity(o.a, 1);
    try x.thing.things.add(&x.thing);
    o.last +%= 1;
    x.id = o.last;
    o.worlds.appendAssumeCapacity(x);
}

/// Out of the host. Its reference is still to give back.
pub fn leave(x: *WorldDrawing) void {
    const o = x.host;
    o.lock.lock();
    defer o.lock.unlock();
    _ = o.worlds.orderedRemove(std.mem.findScalar(*WorldDrawing, o.worlds.items, x).?);
}

pub fn setOnGame(x: *WorldDrawing, on: bool) void {
    x.host.lock.lock();
    defer x.host.lock.unlock();
    x.on_game = on;
}

/// One that a plugin draws.
pub const Plain = struct {
    is: WorldDrawing,
    draw: Things.Callback(Draw),

    /// `function` is still the caller's on an error.
    pub fn create(things: *Things, options: W.WorldDrawingOptions, function: Draw) error{ OutOfMemory, Closing }!*Plain {
        const o = &things.display.overlay.layers;
        const x = try o.a.create(Plain);
        errdefer o.a.destroy(x);
        // Its holder's reference, and the host's
        x.* = .{
            .is = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .host = o, .holder = x, .paint = paint_, .on_game = options.onGame },
            .draw = .init(things, function),
        };
        errdefer x.draw.forget();
        errdefer x.is.free();
        try x.is.call(options.key.slice(), options.label.slice(), options.icon.slice());
        try x.is.begin();
        return x;
    }

    pub fn setOnGame(x: *Plain, on: bool) void {
        x.is.setOnGame(on);
    }

    pub fn drop(x: *Plain) void {
        x.is.thing.drop();
    }

    fn paint_(w: *WorldDrawing, world: *Layers.World, _: Layers.Place) void {
        const x: *Plain = @alignCast(@fieldParentPtr("is", w));
        x.draw.call(.{ world.on, W.WorldDraw.from(world) });
    }

    fn of(t: *Things.Thing) *Plain {
        const w: *WorldDrawing = @alignCast(@fieldParentPtr("thing", t));
        return @alignCast(@fieldParentPtr("is", w));
    }

    fn end(t: *Things.Thing) void {
        const x = of(t);
        x.is.leave();
        x.draw.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = of(t);
        x.is.free();
        x.is.host.a.destroy(x);
    }
};
