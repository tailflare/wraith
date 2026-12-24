//! A plugin's `Wraith.LivePicture`, one of its `Things`, over the one the game has.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const kit = @import("lib_ui");
const Things = @import("../Things.zig");
const WorldDrawing = @import("../overlay/WorldDrawing.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;

const LivePicture = @This();

thing: Things.Thing,
of: *gpu.Live,

/// Its plugin's id, a `/` and its key, which what the player has shown over it is saved under.
name: []const u8,

/// Held while drawing it, for `drawn`, and while reading or changing `shown`.
drawing: os.sync.Mutex = .{},

lock: os.sync.Mutex = .{},

/// Ids of the drawings its plugin turned on.
shown: std.ArrayList(u32) = .empty,

drawn: std.ArrayList(u32) = .empty,

pub fn create(things: *Things, key: []const u8) error{ OutOfMemory, Closing }!W.LivePicture {
    const g = &things.display.graphics;
    const of = try g.livePicture();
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
    a.free(p.name);
    p.shown.deinit(a);
    p.drawn.deinit(a);
    a.destroy(p);
}

// `Wraith.LivePicture`

pub fn drop(p: *LivePicture) void {
    p.thing.drop();
}

pub fn size(p: *LivePicture) skry.Opt(math.Size) {
    const n = p.of.current() orelse return .none;
    return .from(math.Size{ .width = n.width, .height = n.height });
}

pub fn age(p: *LivePicture) skry.Opt(f64) {
    const n = p.of.current() orelse return .none;
    return .from(seconds(os.time.nanos() -| n.sent.at));
}

pub fn draw(p: *LivePicture, on: Ui.Draw, at: math.Vec2f, room: math.Vec2f) void {
    // What's drawn over it is seen from where this frame was
    var taken: gpu.Live.Taken = .{ .of = p.of, .frame = p.of.take() };
    defer if (taken.frame) |*n| p.of.giveBack(n);
    on.picture(.from(&taken), at, room, 0xFFFFFFFF, false);
    const seen = (taken.frame orelse return).sent.look.seen orelse return;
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
    kit.Panel.addCommands(menu, .{ .ctx = p, .func = commands }, .owned(p, unused, letGo));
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
            m.heading(whose.id);
            for (all[n..]) |x| if (x.thing.things == whose and x.label.len > 0) {
                if (m.command(.{ .label = x.label, .on = draws(p, x), .stays = true })) picked = x;
            };
            m.line();
        };
        if (picked) |x| x.thing.ref();
    }
    const x = picked orelse return;
    defer x.thing.unref();
    const on = !draws(p, x);
    display.overlay.pictures.say(p.name, x.name, if (on == p.isShownByPlugin(x.id)) null else on) catch {};
}

pub fn stats(p: *LivePicture) W.LiveStats {
    const s = p.of.figures();
    return .{
        .copied = s.copied,
        .missed = s.missed,
        .cpu = seconds(s.cpu),
        .gpu = if (s.gpu) |ns| .from(seconds(ns)) else .none,
        .problem = .from(if (s.problem) |why| switch (why) {
            .api => "D3D8 games aren't supported here yet.",
            .sharing => "The game's graphics device can't share frames.",
            .late => "The game made its graphics device before Wraith was attached. Start the game with Wraith instead.",
            .other_gpu => "The game uses a different GPU than Wraith.",
        } else ""),
    };
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

const testing = std.testing;
const Harness = @import("../Harness.zig");
const gfx = @import("host_gfx");
const Game = @import("lib_devices").Game;

test "the game's frames, only while they're drawn, and gone with its device" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var game = try Game.create(.d3d11);
    defer game.destroy();
    const g = &h.display.graphics;
    const handles = game.handles().d3d11;
    const frame: gfx.Frame = .{ .device = .of(.{ .d3d11 = .{ .device = handles.device, .context = handles.context, .swapChain = handles.swapChain } }), .size = .{ .width = 1, .height = 1 } };
    const live = h.plugins[0].drawing().live("game");
    try testing.expect(live.table != null);
    g.onFrame(&frame);
    g.onShown(&frame);
    try testing.expectEqual(null, live.size());
    g.live.load(.acquire).?.ask();
    g.onFrame(&frame);
    g.onShown(&frame);
    const window = @import("lib_window").clientSize(game.handle());
    try testing.expectEqual(window.width, live.size().?.width);
    try testing.expect(live.age().? < 10);
    try testing.expectEqual(1, live.stats().copied);
    g.onDetach(&frame);
    try testing.expectEqual(null, live.size());
    live.drop();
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
