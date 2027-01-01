//! Plugins' panels over the game, with their tiles, edge strips and dialogs. Plugins use any thread, the rest is on the render thread.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Rect = kit.paint.Rect;
const math = @import("lib_math");
const Vec2f = math.Vec2f;
const Picture = kit.Pictures.Picture;

const PanelWindows = @This();

const log = std.log.scoped(.panels);

const Bar = @import("Bar.zig");
const Places = @import("../ui/Places.zig");
const Build = @import("../ui/Panels.zig").Build;
const Due = @import("../ui/Panels.zig").Due;

a: std.mem.Allocator,

/// For `added`.
lock: os.sync.Mutex = .{},

added: std.ArrayList(*Window) = .empty,

/// Render thread only.
all: std.ArrayList(*Window) = .empty,

last: u32 = 0,

pub const Place = union(enum) {
    /// A copy. Null if its position isn't saved.
    window: ?Places.Named,

    strip: struct { place: W.StripPlace, width: u32 },

    /// In the middle, over everything.
    dialog: struct { width: u32 },
};

pub const Window = struct {
    a: std.mem.Allocator,
    build: Build,
    due: Due,

    /// For its plugin and the window.
    refs: os.atomic.RefCount(u32) = .init(2),

    /// Held while painting. For `panel`, `title`, `shape` and `rect`.
    lock: os.sync.Mutex = .{},

    /// Null once its plugin is done with it.
    panel: ?*kit.Panel,

    title: ?[]const u8 = null,

    /// From its plugin, until applied.
    picture: Given = .same,

    /// From its plugin, until applied.
    shape: ?Shape = null,

    /// Of its contents, in the last frame.
    rect: ?Rect = null,

    open: os.atomic.Value(bool),

    /// From its plugin, until applied.
    wanted: os.atomic.Value(Wanted) = .init(.nothing),

    /// By the player, and its plugin hasn't heard yet.
    closed: os.atomic.Value(bool) = .init(false),

    /// Marks its tile until the panel is looked at.
    notifies: os.atomic.Value(bool) = .init(false),

    // Render thread only
    id: u32 = 0,
    page: ?*kit.Windows.Page = null,

    /// Shown on its page.
    shown_picture: ?Picture = null,
    options: kit.Windows.Options,
    place: Place,

    /// `Places.resets` when its layout was read.
    resets: u32 = 0,

    /// A dialog's fade, from 0 to 1.
    shown: f32 = 0,

    /// `id` of the frame a dialog is over, the one in use when it opened. 0 is the game.
    over: u32 = 0,

    /// Its tile's order.
    order: i32,

    /// Its tile only shows while it's open.
    while_open: bool,

    /// Its plugin opened it, so the bar stays up until it closes.
    brings_bar: bool = false,

    const Wanted = enum(u8) { nothing, open, closed };
    const Shape = struct { at: ?Vec2f, size: Vec2f };
    const Given = union(enum) { same, now: ?Picture };

    fn create(a: std.mem.Allocator, o: W.PanelOptions, place: Place, build: Build, due: Due) error{OutOfMemory}!*Window {
        const x = try a.create(Window);
        errdefer a.destroy(x);
        const title = try a.dupe(u8, o.title.slice());
        errdefer a.free(title);
        const where: Place = if (place == .window) .{ .window = if (place.window) |n| try n.copy(a) else null } else place;
        errdefer if (where == .window) if (where.window) |n| n.free(a);
        x.* = .{
            .a = a,
            .build = build,
            .due = due,
            .title = title,
            .open = .init(o.open),
            .wanted = .init(if (o.open) .open else .nothing),
            .place = where,
            .panel = try .create(.{ .a = a, .build = .init(x, describe), .wake = .{ .ctx = x, .func = wake }, .look = if (o.small) .small else .usual, .padding = if (o.flush) .zero else switch (place) {
                .window => if (o.small) .{ .x = 12, .y = 10 } else .{ .x = 16, .y = 16 },
                .strip => .{ .x = 14, .y = 10 },
                .dialog => .zero,
            }, .open = false }),
            .options = .{
                .title = "",
                .icon = if (kit.icon.find(o.icon.slice())) |found| found else null,
                .size = .{ .x = @floatFromInt(o.size.width), .y = @floatFromInt(o.size.height) },
                .least = .{ .x = @floatFromInt(o.least.width), .y = @floatFromInt(o.least.height) },
                .fixed = o.fixed,
                .draw = .{ .ctx = x, .func = paint },
            },
            .order = o.order,
            .while_open = o.whileOpen,
        };
        return x;
    }

    fn describe(x: *Window, ui: Ui.View) void {
        x.build.call(.{ui});
    }

    fn wake(ctx: *anyopaque) void {
        of(ctx).due.call(.{});
    }

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }

    fn release(x: *Window) void {
        if (!x.refs.release()) return;
        if (x.title) |t| x.a.free(t);
        x.forgetGiven();
        if (x.shown_picture) |p| p.release();
        if (x.place == .window) if (x.place.window) |n| n.free(x.a);
        x.a.destroy(x);
    }

    fn paint(ctx: *anyopaque, w: *kit.Widgets, r: Rect) void {
        const x = of(ctx);
        x.lock.lock();
        defer x.lock.unlock();
        if (x.panel) |p| p.show(w, r);
    }

    fn heightIn(x: *Window, w: *const kit.Widgets, wide: f32) f32 {
        x.lock.lock();
        defer x.lock.unlock();
        const p = x.panel orelse return 0;
        const high = p.height(w, wide - 2 * p.padding.x);
        return if (high > 0) @ceil(high + 2 * p.padding.y) else 0;
    }

    // For `Panels.Panel`

    pub fn run(x: *Window) void {
        x.panel.?.run();
    }

    pub fn changed(x: *Window) void {
        x.panel.?.changed();
    }

    pub fn setTitle(x: *Window, title: []const u8) void {
        const copy = x.a.dupe(u8, title) catch return;
        x.lock.lock();
        defer x.lock.unlock();
        if (x.title) |t| x.a.free(t);
        x.title = copy;
    }

    /// Drops a picture not applied yet.
    fn forgetGiven(x: *Window) void {
        if (x.picture == .now) if (x.picture.now) |p| p.release();
        x.picture = .same;
    }

    pub fn setPicture(x: *Window, picture: ?Picture) void {
        if (picture) |p| p.retain();
        x.lock.lock();
        defer x.lock.unlock();
        x.forgetGiven();
        x.picture = .{ .now = picture };
    }

    pub fn rectNow(x: *Window) ?math.Rect {
        x.lock.lock();
        defer x.lock.unlock();
        const r = if (x.shape) |s| Rect{ .x = if (s.at) |at| at.x else if (x.rect) |now| now.x else return null, .y = if (s.at) |at| at.y else x.rect.?.y, .w = s.size.x, .h = s.size.y } else x.rect orelse return null;
        return .{ .x = @round(r.x), .y = @round(r.y), .width = @round(r.w), .height = @round(r.h) };
    }

    pub fn setShape(x: *Window, at: ?Vec2f, size: math.Size) void {
        x.lock.lock();
        defer x.lock.unlock();
        const before = if (x.shape) |s| s.at else null;
        x.shape = .{ .at = at orelse before, .size = .{ .x = @floatFromInt(size.width), .y = @floatFromInt(size.height) } };
    }

    pub fn isOpen(x: *Window) bool {
        return x.open.load(.acquire);
    }

    pub fn notify(x: *Window) void {
        x.notifies.store(true, .release);
    }

    /// Called when the player closes it.
    pub fn close(x: *Window) void {
        x.open.store(false, .release);
        x.closed.store(true, .release);
        x.due.call(.{});
    }

    /// Whether the player closed it since the last call.
    pub fn wasClosed(x: *Window) bool {
        return x.closed.swap(false, .acq_rel);
    }

    pub fn setOpen(x: *Window, open: bool) void {
        x.open.store(open, .release);
        x.wanted.store(if (open) .open else .closed, .release);
    }

    /// Puts it where the player left it, or at its first place.
    fn arrange(x: *Window, windows: *kit.Windows) void {
        const n = x.place.window orelse return;
        const page = x.page.?;
        x.resets = n.places.resets.load(.acquire);
        page.in_game = n.inGame();
        page.placed = false;
        var arena: std.heap.ArenaAllocator = .init(x.a);
        defer arena.deinit();
        windows.arrange(page, n.read(arena.allocator(), kit.Windows.Layout));
    }

    /// Saves where the player put it.
    fn savePlace(x: *Window, windows: *kit.Windows) void {
        const n = x.place.window orelse return;
        const page = x.page.?;
        if (x.resets != n.places.resets.load(.acquire)) return x.arrange(windows);
        const now = kit.Windows.layoutOf(page);
        if (page.placed) if (now) |layout| n.save(layout);
        page.placed = false;
        if (!page.flipped) return;
        page.flipped = false;
        if (n.flip(now)) x.arrange(windows) else page.in_game = n.inGame();
    }

    /// Closes its window at the next frame.
    pub fn drop(x: *Window) void {
        {
            x.lock.lock();
            defer x.lock.unlock();
            x.panel.?.destroy();
            x.panel = null;
        }
        x.release();
    }
};

/// Call once what shows them is gone, and their plugins.
pub fn forget(p: *PanelWindows) void {
    for (p.added.items) |x| x.release();
    for (p.all.items) |x| x.release();
    p.added.clearRetainingCapacity();
    p.all.clearRetainingCapacity();
}

/// Call once no plugins are left.
pub fn deinit(p: *PanelWindows) void {
    p.forget();
    p.added.deinit(p.a);
    p.all.deinit(p.a);
}

/// The plugin must `drop` it.
pub fn add(p: *PanelWindows, o: W.PanelOptions, place: Place, build: Build, due: Due) error{OutOfMemory}!*Window {
    const x = try Window.create(p.a, o, place, build, due);
    p.lock.lock();
    defer p.lock.unlock();
    p.added.append(p.a, x) catch |err| {
        x.drop();
        x.release();
        return err;
    };
    return x;
}

/// Applies what plugins asked for. Call before the windows are drawn.
pub fn follow(p: *PanelWindows, windows: *kit.Windows) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.all.ensureUnusedCapacity(p.a, p.added.items.len)) {
            p.all.appendSliceAssumeCapacity(p.added.items);
            p.added.clearRetainingCapacity();
        } else |_| {}
    }
    var i: usize = 0;
    while (i < p.all.items.len) {
        const x = p.all.items[i];
        if (p.followOne(x, windows)) {
            i += 1;
            continue;
        }
        if (x.page) |page| windows.remove(page);
        _ = p.all.orderedRemove(i);
        x.release();
    }
}

/// False once its plugin is done with it.
fn followOne(p: *PanelWindows, x: *Window, windows: *kit.Windows) bool {
    x.lock.lock();
    defer x.lock.unlock();
    const panel = x.panel orelse return false;
    if (x.id == 0) {
        p.last += 1;
        x.id = p.last;
    }
    if (x.place != .window) {
        panel.setOpen(x.isOpen());
        return true;
    }
    if (x.page == null) {
        x.page = windows.add(x.options) catch return true;
        x.arrange(windows);
    }
    const page = x.page.?;
    if (x.title) |title| {
        x.title = null;
        windows.rename(page, title);
    }
    if (x.picture == .now) {
        if (x.shown_picture) |was| was.release();
        x.shown_picture = x.picture.now;
        page.of.picture = x.shown_picture;
        x.picture = .same;
    }
    if (x.shape) |s| {
        x.shape = null;
        windows.shape(page, s.at, s.size);
    }
    switch (x.wanted.swap(.nothing, .acq_rel)) {
        .nothing => if (x.open.swap(page.frame != null, .acq_rel) and page.frame == null) {
            x.closed.store(true, .release);
            x.due.call(.{});
        },
        .open => {
            const was_open = page.frame != null;
            if (windows.open(page)) {
                // Only bringing it to the front leaves the bar as it is
                if (!was_open and !page.frame.?.stays()) x.brings_bar = true;
            } else |err| log.err("{s} can't open: {t}", .{ page.title, err });
        },
        .closed => windows.close(page),
    }
    x.savePlace(windows);
    x.rect = windows.contentsOf(page);
    panel.setOpen(windows.isSeen(page));
    return true;
}

/// Opens or closes `bar` for windows plugins opened. Call after `follow`. Closing a window or the bar ends its say.
pub fn bringBar(p: *PanelWindows, windows: *const kit.Windows, bar: *Bar, was: Bar.Shown) void {
    var brings = false;
    var used_other = windows.used != null;
    for (p.all.items) |x| {
        const page = x.page orelse continue;
        if (page.frame == null) x.brings_bar = false;
        if (!x.brings_bar) continue;
        brings = true;
        if (windows.used == page.frame) used_other = false;
    }
    if (!brings) return bar.change(.window, .none);
    if (was == .none) return bar.change(.none, .window);
    // The player moved to another window, so the bar is theirs
    if (used_other) bar.change(.window, .player);
}

/// From here, only newly opened windows bring the bar up.
pub fn barClosed(p: *PanelWindows) void {
    for (p.all.items) |x| x.brings_bar = false;
}

/// For strips or dialogs, which show even with the bar closed.
pub fn anyOpen(p: *const PanelWindows, what: std.meta.Tag(Place)) bool {
    for (p.all.items) |x| if (x.place == what and x.isOpen()) return true;
    return false;
}

/// Newest nearest the middle. The mouse goes through them unless `usable`.
pub fn drawStrips(p: *PanelWindows, w: *kit.Widgets, r: Rect, usable: bool) void {
    var top = r.y + gap;
    var bottom = r.bottom() - gap;
    const was = w.through;
    defer w.through = was;
    w.through = !usable;
    for (p.all.items) |x| {
        if (x.place != .strip or !x.isOpen()) continue;
        const s = x.place.strip;
        const wide = @min(@as(f32, @floatFromInt(s.width)), r.w - 2 * gap);
        const high = x.heightIn(w, wide);
        if (wide <= 0 or high <= 0) continue;
        const y = if (s.place == .top) top else bottom - high;
        kit.strip.draw(w, x.id, .{ .x = @round(r.x + (r.w - wide) / 2), .y = @round(y), .w = wide, .h = high }, x.options.draw);
        if (s.place == .top) top += high + gap else bottom = y - gap;
    }
}

/// Between a strip and its neighbours.
const gap = 16;

/// Each over the window that was in use, or the game.
pub fn drawDialogs(p: *PanelWindows, w: *kit.Widgets, windows: *const kit.Windows) void {
    var newest: ?*Window = null;
    for (p.all.items) |x| if (x.place == .dialog and x.isOpen()) {
        newest = x;
    }
    for (p.all.items) |x| {
        if (x.place != .dialog) continue;
        if (!x.isOpen()) {
            x.shown = 0;
            continue;
        }
        if (x.shown == 0) x.over = if (windows.used) |f| f.id else 0;
        const over = windows.overOf(x.over);
        const wide = kit.Dialog.room(@floatFromInt(x.place.dialog.width), over);
        const high = x.heightIn(w, wide);
        if (high <= 0) continue;
        var name: [24]u8 = undefined;
        const id = std.fmt.bufPrintSentinel(&name, "Dialog {d}", .{x.id}, 0) catch unreachable;
        const d = d: {
            x.lock.lock();
            defer x.lock.unlock();
            break :d kit.Dialog.open(w, id, &x.shown, .{ .title = x.title orelse "", .wide = wide, .high = high, .over = over });
        };
        defer d.close(w);
        // It stays in front and focused until closed
        if (x == newest and !c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows)) c.ImGui_SetWindowFocus();
        x.options.draw.func(x.options.draw.ctx, w, .{ .x = d.inside.x, .y = d.inside.y, .w = wide, .h = d.inside.h });
        if (d.closed) x.close();
    }
}

/// For a pressed tile. One only there while its window is open never closes it, as that can answer for the player.
pub fn press(p: *const PanelWindows, windows: *kit.Windows, id: u32) void {
    for (p.all.items) |x| if (x.id == id) {
        const page = x.page orelse return;
        (if (x.while_open) windows.open(page) else windows.toggle(page)) catch |err| log.err("{s} can't open: {t}", .{ page.title, err });
        return;
    }
}

const tests = struct {
    const Title = struct {
        text: []const u8 = "",

        fn build(t: *Title, ui: Ui.View) void {
            ui.text(t.text);
        }

        fn due(_: *Title) void {}
    };

    test "a dialog needs no window, keeps its title and says as the player closes it" {
        const a = std.testing.allocator;
        var windows: kit.Windows = .init(a);
        defer windows.deinit();
        var p: PanelWindows = .{ .a = a };
        defer p.deinit();
        var t: Title = .{ .text = "Sure?" };
        const x = try p.add(.{ .key = .from("sure"), .title = .from("SURE"), .open = true }, .{ .dialog = .{ .width = 300 } }, .init(&t, Title.build), .init(&t, Title.due));
        p.follow(&windows);
        try std.testing.expectEqual(0, windows.pages.items.len);
        try std.testing.expect(p.anyOpen(.dialog) and !p.anyOpen(.strip));
        try std.testing.expectEqualStrings("SURE", x.title.?);
        x.close();
        try std.testing.expect(!p.anyOpen(.dialog) and x.wasClosed() and !x.wasClosed());
        x.setOpen(true);
        try std.testing.expect(p.anyOpen(.dialog));
        x.drop();
        p.follow(&windows);
        try std.testing.expect(!p.anyOpen(.dialog));
    }

    test "its window's as its plugin has it, and goes with it" {
        const a = std.testing.allocator;
        var windows: kit.Windows = .init(a);
        defer windows.deinit();
        var p: PanelWindows = .{ .a = a };
        defer p.deinit();
        var t: Title = .{ .text = "It's here" };
        const one = try p.add(.{ .key = .from("one"), .title = .from("One"), .open = true }, .{ .window = null }, .init(&t, Title.build), .init(&t, Title.due));
        const two = try p.add(.{ .key = .from("two"), .title = .from("Two") }, .{ .window = null }, .init(&t, Title.build), .init(&t, Title.due));
        p.follow(&windows);
        try std.testing.expect(one.isOpen() and !two.isOpen());
        try std.testing.expectEqual(2, windows.pages.items.len);
        const page = one.page.?;
        try std.testing.expect(page.frame != null);
        one.run();
        one.setTitle("First");
        const image = try @import("lib_gpu").Image.fromPixels(a, 1, 1, 1, &.{ 255, 255, 255, 255 });
        one.setPicture(.{ .image = image });
        one.setPicture(.{ .image = image });
        image.release();
        try std.testing.expectEqual(null, two.rectNow());
        two.setShape(.{ .x = 50, .y = 60 }, .{ .width = 300, .height = 200 });
        two.setOpen(true);
        // Like the player closing it
        windows.close(page);
        p.follow(&windows);
        try std.testing.expectEqualStrings("First", page.title);
        try std.testing.expectEqual(image, page.of.picture.?.image);
        try std.testing.expectEqual(math.Rect{ .x = 50, .y = 60, .width = 300, .height = 200 }, two.rectNow().?);
        try std.testing.expectEqual(null, one.rectNow());
        try std.testing.expect(!one.isOpen() and two.isOpen());
        try std.testing.expect(one.wasClosed() and !one.wasClosed() and !two.wasClosed());
        one.drop();
        p.follow(&windows);
        try std.testing.expectEqual(1, windows.pages.items.len);
        two.drop();
    }

    test "its window's where the player left it, for every game or this one, till they're all put back" {
        const a = std.testing.allocator;
        const Fibers = @import("host_fibers").Fibers;
        const Chosen = @import("../player/Chosen.zig");
        const Log = @import("shared_log");
        var fibers: Fibers = undefined;
        try fibers.init(a, .{ .workers = 1, .stack = 1 << 20 });
        defer fibers.deinit();
        var logs: Log = .init(a);
        defer logs.deinit();
        var chosen: Chosen = .{ .a = a, .fibers = &fibers, .log = &logs };
        defer chosen.deinit();
        var places: Places = .{};
        var t: Title = .{ .text = "Here" };
        const place: Place = .{ .window = .{ .places = &places, .chosen = &chosen, .plugin = "example.a", .key = "one" } };
        const options: W.PanelOptions = .{ .key = .from("one"), .title = .from("One"), .open = true };
        const to: Rect = .{ .x = 70, .y = 80, .w = 400, .h = 300 };
        for (0..2) |round| {
            var windows: kit.Windows = .init(a);
            defer windows.deinit();
            var p: PanelWindows = .{ .a = a };
            defer p.deinit();
            const x = try p.add(options, place, .init(&t, Title.build), .init(&t, Title.due));
            defer x.drop();
            p.follow(&windows);
            const page = x.page.?;
            try std.testing.expectEqual(false, page.in_game);
            if (round == 0) {
                page.frame.?.rect = to;
                windows.pin(page.frame.?);
                p.follow(&windows);
                try std.testing.expect(!page.placed);
                continue;
            }
            try std.testing.expectEqual(to, page.frame.?.rect);
            try std.testing.expect(page.frame.?.pinned);
            windows.flip(page.frame.?);
            p.follow(&windows);
            try std.testing.expectEqual(true, page.in_game);
            windows.pin(page.frame.?);
            p.follow(&windows);
            windows.flip(page.frame.?);
            p.follow(&windows);
            try std.testing.expect(page.frame.?.pinned and page.in_game == false);
            places.reset(&chosen);
            p.follow(&windows);
            try std.testing.expect(!page.frame.?.pinned and page.frame.?.rect.x != to.x);
        }
    }

    test "the bar comes up with one its plugin opens, and goes with it unless it's the player's by then" {
        const a = std.testing.allocator;
        var windows: kit.Windows = .init(a);
        defer windows.deinit();
        var p: PanelWindows = .{ .a = a };
        defer p.deinit();
        var bar: Bar = .{ .a = a };
        const Each = struct {
            fn frame(q: *PanelWindows, ws: *kit.Windows, b: *Bar) Bar.Shown {
                const was = b.shown.load(.monotonic);
                if (was == .none) q.barClosed();
                q.follow(ws);
                q.bringBar(ws, b, was);
                return b.shown.load(.monotonic);
            }
        };
        var t: Title = .{};
        const always = try p.add(.{ .key = .from("always"), .title = .from("Always") }, .{ .window = null }, .init(&t, Title.build), .init(&t, Title.due));
        defer always.drop();
        const x = try p.add(.{ .key = .from("form"), .title = .from("Form"), .open = true, .whileOpen = true }, .{ .window = null }, .init(&t, Title.build), .init(&t, Title.due));
        defer x.drop();
        try std.testing.expectEqual(.window, Each.frame(&p, &windows, &bar));
        // Its tile never closes it
        p.press(&windows, x.id);
        try std.testing.expectEqual(.window, Each.frame(&p, &windows, &bar));
        x.setOpen(false);
        try std.testing.expectEqual(.none, Each.frame(&p, &windows, &bar));
        // Once the player closes the bar, asking again for an open window doesn't bring it back
        x.setOpen(true);
        try std.testing.expectEqual(.window, Each.frame(&p, &windows, &bar));
        bar.toggle();
        x.setOpen(true);
        try std.testing.expectEqual(.none, Each.frame(&p, &windows, &bar));
        x.setOpen(false);
        _ = Each.frame(&p, &windows, &bar);
        // The player opens another
        x.setOpen(true);
        _ = Each.frame(&p, &windows, &bar);
        p.press(&windows, always.id);
        try std.testing.expectEqual(.player, Each.frame(&p, &windows, &bar));
        x.setOpen(false);
        try std.testing.expectEqual(.player, Each.frame(&p, &windows, &bar));
    }
};

test {
    _ = tests;
}
