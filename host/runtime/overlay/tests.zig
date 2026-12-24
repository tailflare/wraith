//! What plugins put over the game, without a `Screen` to show it.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Harness = @import("../Harness.zig");
const math = @import("lib_math");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const testing = std.testing;

/// A panel's plugin, which can drop it while it's being built.
const Describes = struct {
    panel: W.OverlayPanel = .none,
    built: os.atomic.Value(u32) = .init(0),
    dropped: os.atomic.Value(u32) = .init(0),
    leaves: bool = false,

    fn build(d: *Describes, _: Ui.View) void {
        if (d.leaves) d.panel.drop();
        _ = d.built.fetchAdd(1, .monotonic);
    }

    fn drop(d: *Describes) void {
        _ = d.dropped.fetchAdd(1, .monotonic);
    }
};

fn reaches(n: *const os.atomic.Value(u32), want: u32) !void {
    for (0..2000) |_| {
        if (n.load(.monotonic) == want) return;
        os.thread.sleepMs(1);
    }
    return error.NeverReached;
}

test "a panel's in a window, built in its plugin's tasks, and goes with it" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        var windows: kit.Windows = .init(testing.allocator);
        defer windows.deinit();
        const panels = &h.display.overlay.panels;
        defer panels.forget();
        var d: Describes = .{};
        d.panel = h.plugins[1].panels().add(.{ .key = .from("camera"), .title = .from("Camera") }, .owned(&d, Describes.build, Describes.drop), .none);
        try testing.expect(!d.panel.isOpen());
        d.panel.setOpen(true);
        panels.follow(&windows);
        try testing.expect(d.panel.isOpen());
        try testing.expectEqual(1, windows.frames.items.len);
        try reaches(&d.built, 1);
        d.panel.changed();
        try reaches(&d.built, 2);
        d.panel.setTitle("Lens");
        d.panel.setSize(.{ .width = 320, .height = 90 });
        panels.follow(&windows);
        try testing.expectEqualStrings("Lens", windows.pages.items[0].title);
        try testing.expectEqual(320, d.panel.rect().?.width);
        try testing.expectEqual(90, d.panel.rect().?.height);
        // As the player closes it, which it hears of, but not as it closes it itself
        var closes: Count = .{};
        const other = h.plugins[1].panels().add(.{ .key = .from("other"), .title = .from("Other"), .open = true }, .init(&d, Describes.build), .init(&closes, Count.one));
        panels.follow(&windows);
        windows.close(windows.pages.items[1]);
        panels.follow(&windows);
        try reaches(&closes.n, 1);
        other.setOpen(true);
        panels.follow(&windows);
        other.setOpen(false);
        panels.follow(&windows);
        other.drop();
        try testing.expectEqual(1, closes.n.load(.monotonic));
        // Dropped during a build, so it's freed after
        d.leaves = true;
        d.panel.changed();
        try reaches(&d.dropped, 1);
        for (0..2000) |_| {
            panels.follow(&windows);
            if (windows.pages.items.len == 0) break;
            os.thread.sleepMs(1);
        } else return error.NeverGone;
        var e: Describes = .{};
        _ = h.plugins[1].panels().add(.{ .key = .from("late"), .title = .from("Late") }, .owned(&e, Describes.build, Describes.drop), .none);
        panels.follow(&windows);
        try testing.expectEqual(1, windows.pages.items.len);
        h.plugins[1].unload();
        panels.follow(&windows);
        try testing.expectEqual(0, windows.pages.items.len);
        try testing.expectEqual(1, e.dropped.load(.monotonic));
        try testing.expectEqual(null, h.plugins[1].panels().add(.{ .key = .from("no"), .title = .from("No") }, .owned(&e, Describes.build, Describes.drop), .none).table);
        try testing.expectEqual(2, e.dropped.load(.monotonic));
    }
}

test "a strip needs no window, is built while it's open, and goes with its plugin" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var windows: kit.Windows = .init(testing.allocator);
    defer windows.deinit();
    const panels = &h.display.overlay.panels;
    defer panels.forget();
    var d: Describes = .{};
    const strip = h.plugins[1].panels().strip(.{ .key = .from("flying"), .open = false }, .owned(&d, Describes.build, Describes.drop));
    panels.follow(&windows);
    try testing.expect(!panels.anyOpen(.strip) and !strip.isOpen());
    strip.setOpen(true);
    panels.follow(&windows);
    try testing.expect(panels.anyOpen(.strip));
    try reaches(&d.built, 1);
    try testing.expectEqual(0, windows.pages.items.len);
    h.plugins[1].unload();
    panels.follow(&windows);
    try testing.expect(!panels.anyOpen(.strip));
    try testing.expectEqual(1, d.dropped.load(.monotonic));
}

const Count = struct {
    n: os.atomic.Value(u32) = .init(0),

    fn one(c: *Count) void {
        _ = c.n.fetchAdd(1, .monotonic);
    }
};

fn expectTiles(h: *Harness, want: []const []const u8) !void {
    const tiles = h.display.overlay.bar.tiles.items;
    try testing.expectEqual(want.len, tiles.len);
    for (want, tiles) |label, t| try testing.expectEqualStrings(label, t.tile.label.slice());
}

test "tiles are by order, pressed as their plugin's tasks, and go with it" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(on_fibers);
        defer h.deinit();
        const bar = h.plugins[1].bar();
        var c: Count = .{};
        const late = bar.add(.{ .label = .from("Late"), .order = 5 }, .init(&c, Count.one));
        const early = bar.add(.{ .label = .from("Early"), .icon = .from("camera") }, .init(&c, Count.one));
        try expectTiles(&h, &.{ "Early", "Late" });
        early.setState(.{ .open = true });
        early.set(.{ .label = .from("Last"), .order = 9 });
        try expectTiles(&h, &.{ "Late", "Last" });
        const b = &h.display.overlay.bar;
        try testing.expect(b.tiles.items[1].state.open);
        b.press(b.tiles.items[1].id);
        b.press(1000);
        try reaches(&c.n, 1);
        late.drop();
        try expectTiles(&h, &.{"Last"});
        h.plugins[1].unload();
        try expectTiles(&h, &.{});
        try testing.expectEqual(null, bar.add(.{ .label = .from("No") }, .init(&c, Count.one)).table);
    }
}

test "a toast that stays goes with its plugin" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const t = &h.display.overlay.toasts;
    const toasts = h.plugins[1].toasts();
    _ = toasts.push(.{ .text = .from("one") });
    const two = toasts.push(.{ .text = .from("two"), .seconds = 0 });
    const three = toasts.push(.{ .text = .from("three"), .seconds = 0 });
    try testing.expectEqual(3, t.drawn.live);
    // It ends by itself after this
    try testing.expect(toasts.update(two, .{ .text = .from("second") }));
    try testing.expectEqual(1, t.staying.items.len);
    const four = h.plugins[0].toasts().push(.{ .text = .from("four"), .seconds = 0 });
    h.plugins[1].unload();
    try testing.expectEqual(1, t.staying.items.len);
    try testing.expectEqual(four, t.staying.items[0].id);
    for (t.drawn.slots.items[0..t.drawn.live]) |*s| try testing.expectEqual(s.id == three, s.closing);
    try testing.expectEqual(0, toasts.push(.{ .text = .from("five") }));
}

test "what hides it all ends as the bar's opened, or with its plugin" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const o = &h.display.overlay;
    const bar = h.plugins[0].bar();
    var c: Count = .{};
    const hide = h.plugins[1].overlay().hide(.init(&c, Count.one));
    try testing.expect(o.hides.any());
    // Only visible ones count
    bar.toggle();
    try testing.expect(!o.hides.any() and bar.isOpen());
    try reaches(&c.n, 1);
    hide.drop();
    // Dropped by its plugin, it isn't told
    h.plugins[1].overlay().hide(.init(&c, Count.one)).drop();
    try testing.expect(!o.hides.any());
    _ = h.plugins[1].overlay().hide(.init(&c, Count.one));
    try testing.expect(o.hides.any() and !bar.isOpen());
    h.plugins[1].unload();
    try testing.expect(!o.hides.any() and bar.isOpen());
    try testing.expectEqual(1, c.n.load(.monotonic));
}

/// Something in the world, and how often it's been drawn.
const Seen = struct {
    n: u32 = 0,

    fn draw(s: *Seen, _: Ui.Draw, world: W.WorldDraw) void {
        testing.expect(world.eye().approxEql(.init(0, 0, 10), 1e-4)) catch return;
        s.n += 1;
    }

    fn moved(_: *Seen, _: []const W.Transform, _: bool) void {}
};

fn cameraThere(there: *anyopaque) ?W.Camera {
    if (!@as(*const bool, @ptrCast(there)).*) return null;
    const view: math.Mat4d = .lookAt(.init(0, 0, 10), .init(0, 0, 0), .init(0, 1, 0), .right);
    return .{ .view = view, .projection = .perspective(1, 2, 0.1, 100, .right), .fov = 1, .near = 0.1, .far = 100 };
}

test "what's in the world is drawn while there's a camera, on the game if it's to be, with the newest gizmo over it" {
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var there = false;
    const layers = &h.display.overlay.layers;
    layers.camera = .{ .context = &there, .now = cameraThere };
    var s: Seen = .{};
    const p = h.plugins[1].overlay();
    const first = p.gizmo(.{}, .init(&s, Seen.moved));
    const second = p.gizmo(.{}, .init(&s, Seen.moved));
    const bones = p.world(.{ .key = .from("bones"), .label = .from("Bones"), .onGame = false }, .init(&s, Seen.draw));
    try testing.expect(layers.isEmpty());
    bones.setOnGame(true);
    second.show(true);
    first.show(true);
    var ids = try layers.in(a, .under);
    try testing.expectEqual(2, ids.len);
    try testing.expectEqual(layers.worlds.items[0].id, ids[0]);
    try testing.expectEqual(0, (try layers.in(a, .over)).len);
    const size: math.Vec2f = .{ .x = 200, .y = 100 };
    layers.draw(ids[0], .none, size);
    try testing.expectEqual(0, s.n);
    there = true;
    layers.draw(ids[0], .none, size);
    try testing.expectEqual(1, s.n);
    const newest = ids[1];
    first.show(false);
    ids = try layers.in(a, .under);
    try testing.expect(ids.len == 2 and ids[1] != newest);
    h.plugins[1].unload();
    try testing.expect(layers.isEmpty() and layers.worlds.items.len == 0);
    layers.draw(ids[0], .none, size);
    try testing.expectEqual(1, s.n);
}
