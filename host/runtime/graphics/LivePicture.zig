//! A plugin's `Wraith.LivePicture`, one of its `Things`, over the one the game has.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const kit = @import("lib_ui");
const CameraControls = @import("../scene/CameraControls.zig");
const CameraPictures = @import("../scene/CameraPictures.zig");
const Relay = @import("../drawers/Relay.zig");
const Things = @import("../Things.zig");
const Skeletons = @import("../overlay/Skeletons.zig");
const WorldDrawing = @import("../overlay/WorldDrawing.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;

const LivePicture = @This();

thing: Things.Thing,

/// The game's frame.
of: *gpu.Views.View,

/// Its plugin's id, a `/` and its key, which what the player has shown over it is saved under.
name: []const u8,

/// Held while drawing it, for `drawn`, and while reading or changing `shown`.
drawing: os.sync.Mutex = .{},

lock: os.sync.Mutex = .{},

/// Whose camera it shows, with a reference.
control: ?*CameraControls.Control = null,

/// The camera it shows instead, whose picture is in `there`, and in `coming` once that's there.
camera: ?*CameraPictures.One = null,

there: ?*gpu.Views.View = null,
coming: ?*gpu.Views.View = null,

/// Ids of the drawings its plugin turned on.
shown: std.ArrayList(u32) = .empty,

drawn: std.ArrayList(u32) = .empty,

pub fn create(things: *Things, key: []const u8) error{ OutOfMemory, Closing }!W.LivePicture {
    const g = &things.display.graphics;
    const of = try (try g.viewsOf()).view(.frame, 0);
    errdefer of.release();
    const p = try g.a.create(LivePicture);
    errdefer g.a.destroy(p);
    const name = try std.mem.concat(g.a, u8, &.{ things.id, "/", key });
    errdefer g.a.free(name);
    p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .of = of, .name = name };
    try things.add(&p.thing);
    return .from(p);
}

/// The game's frames are only copied while drawn, so there's nothing to stop.
fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const p = t.as(LivePicture);
    const a = t.things.display.graphics.a;
    if (p.control) |x| x.thing.unref();
    p.letGoCamera();
    p.of.release();
    a.free(p.name);
    p.shown.deinit(a);
    p.drawn.deinit(a);
    a.destroy(p);
}

// `Wraith.LivePicture`

pub fn drop(p: *LivePicture) void {
    p.thing.drop();
}

pub fn setControl(p: *LivePicture, to: W.CameraControl) void {
    const made = if (to.table == null) null else if (p.controls()) |c| c.find(to) else null;
    p.lock.lock();
    const before = p.control;
    p.control = made;
    p.lock.unlock();
    if (before) |x| x.thing.unref();
}

fn controls(p: *LivePicture) ?*CameraControls {
    return p.thing.things.display.graphics.cameras.controls;
}

/// Its control, with a reference.
fn controlNow(p: *LivePicture) ?*CameraControls.Control {
    p.lock.lock();
    defer p.lock.unlock();
    const x = p.control orelse return null;
    x.thing.ref();
    return x;
}

/// The camera to show. Null for the game's frame, which is the same as one from the camera it's drawn from.
pub fn wanted(p: *LivePicture) ?W.EntityId {
    const x = p.controlNow() orelse return null;
    defer x.thing.unref();
    const camera = x.camera() orelse return null;
    return if (camera == x.of.activeNow()) null else camera;
}

/// As it's drawn `room` big.
fn look(p: *LivePicture, on: Ui.Draw, camera: ?W.EntityId, room: math.Vec2f) void {
    const wide = room.scale(on.pixelScale());
    p.setCamera(camera, .{ .width = @trunc(@max(wide.x, 1)), .height = @trunc(@max(wide.y, 1)) });
}

pub fn setCamera(p: *LivePicture, camera: ?W.EntityId, big: math.Size) void {
    const pictures = &p.thing.things.display.graphics.cameras;
    p.lock.lock();
    defer p.lock.unlock();
    const entity = camera orelse return p.letGoCamera();
    const x = p.camera orelse {
        p.camera = pictures.add(entity, big) catch return p.thing.things.say("out of memory to show a camera", .{});
        return;
    };
    if (pictures.change(x, entity, big)) p.letGoViews();
}

/// Of the camera. Under the lock, or as nothing else has it.
fn letGoCamera(p: *LivePicture) void {
    p.letGoViews();
    if (p.camera) |x| p.thing.things.display.graphics.cameras.remove(x);
    p.camera = null;
}

fn letGoViews(p: *LivePicture) void {
    inline for (.{ &p.there, &p.coming }) |x| {
        if (x.*) |v| {
            v.freeze();
            v.release();
        }
        x.* = null;
    }
}

/// What it shows now, with a reference. Null until the camera's been drawn.
fn view(p: *LivePicture) ?*gpu.Views.View {
    p.lock.lock();
    defer p.lock.unlock();
    const now = if (p.camera) |x| p.viewOf(x) orelse return null else p.of;
    now.retain();
    return now;
}

/// The one before is shown till a new texture's picture is there.
fn viewOf(p: *LivePicture, x: *CameraPictures.One) ?*gpu.Views.View {
    const g = &p.thing.things.display.graphics;
    if (g.cameras.show(x)) |handle| {
        const newest = p.coming orelse p.there;
        if (newest == null or newest.?.source.texture.handle != handle or newest.?.is_frozen.load(.monotonic)) {
            if (newest) |v| v.freeze();
            if (p.coming) |v| v.release();
            p.coming = null;
            const views = g.viewsOf() catch return p.there;
            p.coming = views.view(.{ .texture = .{ .handle = handle } }, 0) catch return p.there;
        }
    } else {
        // Its texture may be gone, so what's there stays till it's drawn again
        if (p.there) |v| v.freeze();
        if (p.coming) |v| v.freeze();
    }
    if (p.coming) |v| {
        v.ask();
        if (v.take()) |s| {
            s.release();
            if (p.there) |old| old.release();
            p.there = v;
            p.coming = null;
        }
    }
    return p.there orelse p.coming;
}

pub fn size(p: *LivePicture) skry.Opt(math.Size) {
    const of = p.view() orelse return .none;
    defer of.release();
    const x = of.take() orelse {
        of.ask();
        return .none;
    };
    defer x.release();
    return .from(math.Size{ .width = x.of.size[0], .height = x.of.size[1] });
}

pub fn age(p: *LivePicture) skry.Opt(f64) {
    const of = p.view() orelse return .none;
    defer of.release();
    const x = of.take() orelse return .none;
    defer x.release();
    return .from(seconds(os.time.nanos() -| (x.of.frame orelse return .none).at));
}

/// Width over height of a camera's.
const shape = 16.0 / 9.0;

pub fn fit(p: *LivePicture, on: Ui.Draw, room: math.Vec2f) skry.Opt(W.DrawnPicture) {
    if (room.x < 8 or room.y < 8) return .none;
    const camera = p.wanted();
    const wide = @min(room.x, room.y * shape);
    p.look(on, camera, .init(wide, wide / shape));
    const known = p.size().get();
    // Drawn without one too, as it's only copied while it's drawn
    const big: math.Vec2f = if (known) |x| .init(@floatFromInt(x.width), @floatFromInt(x.height)) else room;
    const shown = big.scale(@min(room.x / big.x, room.y / big.y));
    const at = room.sub(shown).scale(0.5);
    p.paint(on, at, shown);
    if (known != null) return .from(W.DrawnPicture{ .at = at, .size = shown, .mouse = on.area(@intFromPtr(p), at, shown) });
    const why = p.stats().problem;
    _ = on.text(.init(16, room.y / 2 - 10), if (why.len > 0) why.slice() else "Waiting for the game to draw.", .{ .color = on.colors().soft, .room = room.x - 32, .@"align" = .center, .fit = .wrap });
    return .none;
}

pub fn fly(p: *LivePicture, mouse: Ui.Area) void {
    const x = p.controlNow() orelse return;
    defer x.thing.unref();
    x.of.aim(x, mouse);
}

const AddCamera = @typeInfo(@TypeOf(W.LivePicture.cameras)).@"fn".param_types[2].?;

/// The cameras in a list, after the game's.
const Listed = struct {
    a: std.mem.Allocator,
    control: *CameraControls.Control,
    all: []const W.EntityId,
    add: AddCamera,

    fn picked(l: *Listed, at: u32) void {
        if (at == 0) return l.control.choose(null);
        if (at <= l.all.len) return l.control.choose(l.all[at - 1]);
        l.add.call(.{});
    }

    fn drop(l: *Listed) void {
        l.add.drop();
        l.control.thing.unref();
        l.a.free(l.all);
        l.a.destroy(l);
    }
};

pub fn cameras(p: *LivePicture, ui: Ui.View, add: AddCamera) void {
    p.list(ui, add) catch p.thing.things.say("out of memory to list the cameras", .{});
}

/// The game's own as "Game", then the others.
fn list(p: *LivePicture, ui: Ui.View, add: AddCamera) error{OutOfMemory}!void {
    var given = add;
    defer given.drop();
    const g = &p.thing.things.display.graphics;
    const c = p.controls() orelse return;
    if (!g.cameras.canShow()) return;
    const control = p.controlNow() orelse return;
    defer control.thing.unref();
    const scene = c.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const camera = control.camera();
    const active = c.activeNow();
    var all: std.ArrayList(W.EntityId) = .empty;
    defer all.deinit(g.a);
    var names: std.ArrayList(skry.String) = .empty;
    defer names.deinit(g.a);
    try names.append(g.a, .from("Game"));
    var at: u32 = 0;
    for (v.having(W.Camera)) |x| {
        if (x == active and x != camera) continue;
        try all.append(g.a, x);
        try names.append(g.a, if (scene.components(W.Name).read(v, x)) |name| name.text else .from("Camera"));
        if (x == camera) at = @intCast(all.items.len);
    }
    if (given.table != null) try names.append(g.a, .from("New camera"));
    const l = try g.a.create(Listed);
    errdefer g.a.destroy(l);
    l.* = .{ .a = g.a, .control = control, .all = try all.toOwnedSlice(g.a), .add = given };
    control.thing.ref();
    given = .none;
    ui.choice("", names.items, at, .owned(l, Listed.picked, Listed.drop));
}

pub fn draw(p: *LivePicture, on: Ui.Draw, at: math.Vec2f, room: math.Vec2f) void {
    p.look(on, p.wanted(), room);
    p.paint(on, at, room);
}

fn paint(p: *LivePicture, on: Ui.Draw, at: math.Vec2f, room: math.Vec2f) void {
    // What's drawn over it is seen from where this frame was
    const of = p.view() orelse return;
    defer of.release();
    const x = of.take() orelse return of.ask();
    defer x.release();
    var taken: gpu.Views.Shown = .{ .of = of, .copy = x };
    on.picture(.from(&taken), at, room, 0xFFFFFFFF, false);
    const seen = (x.of.frame orelse return).seen orelse return;
    const layers = &p.thing.things.display.overlay.layers;
    p.drawing.lock();
    defer p.drawing.unlock();
    {
        layers.lock.lock();
        defer layers.lock.unlock();
        p.drawn.resize(p.thing.things.display.graphics.a, layers.worlds.items.len) catch return;
        p.drawn.items.len = layers.worldsIn(p.drawn.items, p, draws);
    }
    if (p.drawn.items.len == 0) return;
    const all = on.within(at, room);
    for (p.drawn.items) |id| layers.drawWorld(id, all.apart(id), .{ .id = @intFromPtr(p), .size = room, .seen = seen });
}

/// Whether to draw `x` over it: the player's choice, or else its plugin's.
fn draws(p: *LivePicture, x: *const WorldDrawing) bool {
    return p.thing.things.display.overlay.pictures.of(p.name, x.name) orelse p.isShownByPlugin(x.id);
}

fn isShownByPlugin(p: *LivePicture, id: u32) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return std.mem.findScalar(u32, p.shown.items, id) != null;
}

pub fn show(p: *LivePicture, x: W.WorldDrawing, on: bool) void {
    const layers = &p.thing.things.display.overlay.layers;
    layers.lock.lock();
    defer layers.lock.unlock();
    p.lock.lock();
    defer p.lock.unlock();
    // Also removes ones that are gone
    var n: usize = 0;
    var id: ?u32 = null;
    for (layers.worlds.items) |w| {
        if (w.holder == x.self) id = w.id;
    }
    for (p.shown.items) |one| {
        if (one == id) continue;
        for (layers.worlds.items) |w| if (w.id == one) {
            p.shown.items[n] = one;
            n += 1;
        };
    }
    p.shown.items.len = n;
    if (on) p.shown.append(p.thing.things.display.graphics.a, id orelse return) catch {};
}

pub fn isShown(p: *LivePicture, x: W.WorldDrawing) bool {
    const layers = &p.thing.things.display.overlay.layers;
    layers.lock.lock();
    defer layers.lock.unlock();
    return for (layers.worlds.items) |w| {
        if (w.holder == x.self) break p.draws(w);
    } else false;
}

pub fn drawings(p: *LivePicture, menu: Ui.View) void {
    p.thing.ref();
    Relay.addCommands(menu, .{ .ctx = p, .func = commands }, .owned(p, unused, letGo));
}

fn unused(_: *LivePicture) void {}

fn letGo(p: *LivePicture) void {
    p.thing.unref();
}

/// Its own plugin's drawings first, then the rest by plugin.
fn commands(ctx: *anyopaque, m: *kit.Menu) void {
    const p: *LivePicture = @ptrCast(@alignCast(ctx));
    const display = p.thing.things.display;
    const layers = &display.overlay.layers;
    var picked: ?*WorldDrawing = null;
    {
        layers.lock.lock();
        defer layers.lock.unlock();
        const all = layers.worlds.items;
        for ([_]bool{ true, false }) |mine| for (all, 0..) |first, n| {
            const whose = first.thing.things;
            if ((whose == p.thing.things) != mine or first.label.len == 0) continue;
            const is_again = for (all[0..n]) |x| {
                if (x.thing.things == whose and x.label.len > 0) break true;
            } else false;
            if (is_again) continue;
            m.heading(if (whose.title.len > 0) whose.title else whose.id);
            for (all[n..]) |x| if (x.thing.things == whose and x.label.len > 0) {
                if (m.command(.{ .label = x.label, .on = draws(p, x), .stays = true })) picked = x;
            };
            m.line();
        };
        if (picked) |x| x.thing.ref();
    }
    m.heading("Bone shape");
    const skeletons = &display.overlay.skeletons;
    const now = @backingInt(skeletons.shape.load(.acquire));
    for (Skeletons.names, 0..) |name, i| {
        if (m.command(.{ .label = name.slice(), .on = i == now, .stays = true })) skeletons.choose(@fromBackingInt(@intCast(i)));
    }
    const x = picked orelse return;
    defer x.thing.unref();
    const on = !draws(p, x);
    display.overlay.pictures.say(p.name, x.name, if (on == p.isShownByPlugin(x.id)) null else on) catch {};
}

pub fn stats(p: *LivePicture) W.LiveStats {
    const s = p.of.of.figures();
    const of = p.view();
    defer if (of) |x| x.release();
    const newest = if (of) |x| x.take() else null;
    defer if (newest) |x| x.release();
    return .{
        .copied = s.copied,
        .missed = s.missed,
        .way = if (newest) |x| .from(@as(W.LiveWay, if (x.handle == 0) .memory else .shared_texture)) else .none,
        .cpu = seconds(s.cpu),
        .problem = .from(if (of == null) (if (p.thing.things.display.graphics.cameras.canShow()) "" else "Other cameras can't be shown in this game.") else if (of.?.why()) |why| switch (why) {
            error.Unsupported => "The game's frames can't be copied.",
            error.OutOfMemory => "Out of memory.",
            error.DeviceLost => "The game's graphics device is lost.",
            error.Failed, error.Gone => "The game's graphics device can't share frames.",
            error.OtherGpu => "The game uses a different GPU than Wraith.",
        } else ""),
    };
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

const tests = struct {
    const builtin = @import("builtin");

    const testing = std.testing;
    const Harness = @import("../Harness.zig");
    const presents = @import("host_gpu").presents;
    const Game = @import("lib_devices").Game;

    test "a D3D8 game's frames, only while they're drawn, and gone with its device" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        try playedOn(.d3d8);
    }

    test "a D3D9 game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.d3d9);
    }

    test "a D3D10 game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.d3d10);
    }

    test "a D3D11 game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.d3d11);
    }

    test "a D3D12 game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.d3d12);
    }

    test "an OpenGL game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.opengl);
    }

    test "a Vulkan game's frames, only while they're drawn, and gone with its device" {
        try playedOn(.vulkan);
    }

    fn playedOn(api: Game.Api) !void {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var game = try Game.createOrSkip(api);
        defer game.destroy();
        // Windows' own OpenGL can't
        if (api == .opengl and !gpu.opengl.canShare()) return error.SkipZigTest;
        const g = &h.display.graphics;
        const window = @import("lib_window").clientSize(game.handle());
        try game.paint(@splat(0));
        var frame: presents.Frame = frameOf(&game, window);
        const live = h.plugins[0].drawing().live("game");
        try testing.expect(live.table != null);
        g.onFrame(&frame);
        g.onShown(&frame);
        try testing.expectEqual(null, live.size());
        // It's there once the GPU has copied it
        const until = os.time.nanos() + 5 * std.time.ns_per_s;
        while (live.size() == null) {
            try testing.expect(os.time.nanos() < until);
            frame = frameOf(&game, window);
            g.onFrame(&frame);
            g.onShown(&frame);
            try game.present();
            try game.paint(@splat(0));
            os.thread.sleepMs(1);
        }
        try testing.expectEqual(window.width, live.size().?.width);
        try testing.expect(live.age().? < 10);
        try testing.expect(live.stats().copied > 0);
        try testing.expectEqual(@as(W.LiveWay, if (api == .d3d8) .memory else .shared_texture), live.stats().way.get().?);
        if (api == .d3d8 or api == .d3d9) {
            g.onResize(&frame);
            try game.fit();
        }
        g.onDetach(&frame);
        try testing.expectEqual(null, live.size());
        live.drop();
    }

    fn frameOf(game: *Game, big: math.Size) presents.Frame {
        return .{ .size = big, .device = .of(switch (game.handles()) {
            .d3d8 => |x| .{ .d3d8 = .{ .device = x.device } },
            .d3d9 => |x| .{ .d3d9 = .{ .device = x.device, .swapChain = x.swapChain, .isEx = false } },
            .d3d10 => |x| .{ .d3d10 = .{ .device = x.device, .swapChain = x.swapChain } },
            .d3d11 => |x| .{ .d3d11 = .{ .device = x.device, .context = x.context, .swapChain = x.swapChain } },
            .d3d12 => |x| .{ .d3d12 = .{ .device = x.device, .queue = x.queue, .swapChain = x.swapChain } },
            .vulkan => |x| .{ .vulkan = .{ .device = x.device, .queue = x.queue, .swapchain = x.swapchain, .instance = x.instance, .physicalDevice = x.physicalDevice, .queueFamily = x.queueFamily, .format = x.format, .imageIndex = x.imageIndex, .copyable = x.copyable } },
            .opengl => |x| .{ .opengl = .{ .context = x.context, .dc = x.dc } },
        }) };
    }

    test "only what its plugin shows is over it, till the player says otherwise" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const Nothing = struct {
            fn draw(_: *u8, _: Ui.Draw, _: W.WorldDraw) void {}
        };
        var x: u8 = 0;
        const overlay = h.plugins[0].overlay();
        const bones = overlay.world(.{ .key = .from("bones"), .label = .from("Bones") }, .init(&x, Nothing.draw));
        _ = h.plugins[1].overlay().world(.{ .key = .from("boxes"), .label = .from("Boxes") }, .init(&x, Nothing.draw));
        const live = h.plugins[0].drawing().live("game");
        const p: *LivePicture = @ptrCast(@alignCast(live.self.?));
        const worlds = h.display.overlay.layers.worlds.items;
        try testing.expect(!draws(p, worlds[0]) and !draws(p, worlds[1]));
        live.show(bones, true);
        live.show(bones, true);
        try testing.expect(draws(p, worlds[0]) and !draws(p, worlds[1]));
        try testing.expect(live.isShown(bones));
        try testing.expectEqual(1, p.shown.items.len);
        const said = &h.display.overlay.pictures;
        try said.say(p.name, worlds[0].name, false);
        try said.say(p.name, worlds[1].name, true);
        try testing.expect(!draws(p, worlds[0]) and draws(p, worlds[1]));
        try said.say(p.name, worlds[0].name, null);
        live.show(bones, false);
        try testing.expect(!draws(p, worlds[0]));
        live.drop();
    }
};

test {
    _ = tests;
}
