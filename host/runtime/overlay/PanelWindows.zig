//! Plugins' panels in windows over the game, each with a tile on the bar, and their strips at its edges. Plugins use them from any thread, the rest is on the render thread.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Rect = kit.paint.Rect;
const math = @import("lib_math");
const Vec2f = math.Vec2f;

const PanelWindows = @This();

const log = std.log.scoped(.panels);

const Build = @import("../ui/Panels.zig").Build;
const Due = @import("../ui/Panels.zig").Due;

a: std.mem.Allocator,

/// Over `added`.
lock: os.sync.Mutex = .{},

/// Not yet in `all`.
added: std.ArrayList(*Window) = .empty,

/// The render thread's.
all: std.ArrayList(*Window) = .empty,
last: u32 = 0,

/// One that's at an edge of the game, not in a window.
pub const Strip = struct { place: W.StripPlace, width: u32 };

pub const Window = struct {
    a: std.mem.Allocator,
    build: Build,
    due: Due,

    /// Its plugin's, and the window's.
    refs: os.atomic.RefCount(u32) = .init(2),

    /// Held while it's painted, for `panel`, and over `title`, `shape` and `rect`.
    lock: os.sync.Mutex = .{},

    /// Null once its plugin's done with it.
    panel: ?*kit.Panel,
    title: ?[]const u8 = null,

    /// What its plugin last asked for, until it's applied.
    shape: ?Shape = null,

    /// Its contents', at the last frame.
    rect: ?Rect = null,
    open: os.atomic.Value(bool),

    /// What its plugin last asked for, until it's applied.
    wanted: os.atomic.Value(Wanted) = .init(.nothing),

    /// The player closed it, which its plugin hasn't heard yet.
    closed: os.atomic.Value(bool) = .init(false),

    // The render thread's
    id: u32 = 0,
    page: ?*kit.Windows.Page = null,
    options: kit.Windows.Options,
    strip: ?Strip,

    /// Its tile's, if it has one.
    order: i32,
    developer: bool,
    tile: bool,

    const Wanted = enum(u8) { nothing, open, closed };
    const Shape = struct { at: ?Vec2f, size: Vec2f };

    fn create(a: std.mem.Allocator, o: W.PanelOptions, strip: ?Strip, build: Build, due: Due) error{OutOfMemory}!*Window {
        const x = try a.create(Window);
        errdefer a.destroy(x);
        const title = try a.dupe(u8, o.title.slice());
        errdefer a.free(title);
        x.* = .{
            .a = a,
            .build = build,
            .due = due,
            .title = title,
            .open = .init(o.open),
            .wanted = .init(if (o.open) .open else .nothing),
            .strip = strip,
            .panel = try .create(.{ .a = a, .build = .init(x, describe), .wake = .{ .ctx = x, .func = wake }, .padding = if (o.flush) .zero else if (strip != null) .{ .x = 14, .y = 10 } else .{ .x = 16, .y = 16 }, .open = false }),
            .options = .{
                .title = "",
                .icon = if (kit.icon.find(o.icon.slice())) |found| found else null,
                .size = .{ .x = @floatFromInt(o.size.width), .y = @floatFromInt(o.size.height) },
                .least = .{ .x = @floatFromInt(o.least.width), .y = @floatFromInt(o.least.height) },
                .fixed = o.fixed,
                .draw = .{ .ctx = x, .func = paint },
            },
            .order = o.order,
            .developer = o.developer,
            .tile = o.tile,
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

    /// Null while it's closed.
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

    /// Whether the player's closed it since the last call.
    pub fn wasClosed(x: *Window) bool {
        return x.closed.swap(false, .acq_rel);
    }

    pub fn setOpen(x: *Window, open: bool) void {
        x.open.store(open, .release);
        x.wanted.store(if (open) .open else .closed, .release);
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

/// What shows them has gone, and their plugins.
pub fn forget(p: *PanelWindows) void {
    for (p.added.items) |x| x.release();
    for (p.all.items) |x| x.release();
    p.added.clearRetainingCapacity();
    p.all.clearRetainingCapacity();
}

/// Once no plugin's left.
pub fn deinit(p: *PanelWindows) void {
    p.forget();
    p.added.deinit(p.a);
    p.all.deinit(p.a);
}

/// Its plugin's, to `drop`.
pub fn add(p: *PanelWindows, o: W.PanelOptions, strip: ?Strip, build: Build, due: Due) error{OutOfMemory}!*Window {
    const x = try Window.create(p.a, o, strip, build, due);
    p.lock.lock();
    defer p.lock.unlock();
    p.added.append(p.a, x) catch |err| {
        x.drop();
        x.release();
        return err;
    };
    return x;
}

/// Their windows as their plugins have them. Before the windows are drawn.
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

/// False once its plugin's done with it.
fn followOne(p: *PanelWindows, x: *Window, windows: *kit.Windows) bool {
    x.lock.lock();
    defer x.lock.unlock();
    const panel = x.panel orelse return false;
    if (x.id == 0) {
        p.last += 1;
        x.id = p.last;
    }
    if (x.strip != null) {
        panel.setOpen(x.isOpen());
        return true;
    }
    if (x.page == null) {
        x.page = windows.add(x.options) catch return true;
    }
    const page = x.page.?;
    if (x.title) |title| {
        x.title = null;
        windows.rename(page, title);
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
        .open => windows.open(page) catch |err| log.err("{s} can't open: {t}", .{ page.title, err }),
        .closed => windows.close(page),
    }
    x.rect = windows.contentsOf(page);
    panel.setOpen(page.frame != null);
    return true;
}

/// There are strips to paint, also while the bar is closed.
pub fn anyStrip(p: *const PanelWindows) bool {
    for (p.all.items) |x| if (x.strip != null and x.isOpen()) return true;
    return false;
}

/// The open strips, in `r`, the newest nearest the middle. The mouse goes through them if they're not `usable`.
pub fn drawStrips(p: *PanelWindows, w: *kit.Widgets, r: Rect, usable: bool) void {
    var top = r.y + gap;
    var bottom = r.bottom() - gap;
    const was = w.through;
    defer w.through = was;
    w.through = !usable;
    for (p.all.items) |x| {
        const s = x.strip orelse continue;
        if (!x.isOpen()) continue;
        const wide = @min(@as(f32, @floatFromInt(s.width)), r.w - 2 * gap);
        const high = x.heightIn(w, wide);
        if (wide <= 0 or high <= 0) continue;
        const y = if (s.place == .top) top else bottom - high;
        kit.strip.draw(w, x.id, .{ .x = @round(r.x + (r.w - wide) / 2), .y = @round(y), .w = wide, .h = high }, x.options.draw);
        if (s.place == .top) top += high + gap else bottom = y - gap;
    }
}

/// Between a strip and what's by it.
const gap = 16;

pub fn find(p: *const PanelWindows, id: u32) ?*kit.Windows.Page {
    for (p.all.items) |x| if (x.id == id) return x.page;
    return null;
}

const Title = struct {
    text: []const u8 = "",

    fn build(t: *Title, ui: Ui.View) void {
        ui.text(t.text);
    }

    fn due(_: *Title) void {}
};

test "its window's as its plugin has it, and goes with it" {
    const a = std.testing.allocator;
    var windows: kit.Windows = .init(a);
    defer windows.deinit();
    var p: PanelWindows = .{ .a = a };
    defer p.deinit();
    var t: Title = .{ .text = "It's here" };
    const one = try p.add(.{ .key = .from("one"), .title = .from("One"), .open = true }, null, .init(&t, Title.build), .init(&t, Title.due));
    const two = try p.add(.{ .key = .from("two"), .title = .from("Two") }, null, .init(&t, Title.build), .init(&t, Title.due));
    p.follow(&windows);
    try std.testing.expect(one.isOpen() and !two.isOpen());
    try std.testing.expectEqual(2, windows.pages.items.len);
    const page = p.find(1).?;
    try std.testing.expect(page.frame != null);
    one.run();
    one.setTitle("First");
    try std.testing.expectEqual(null, two.rectNow());
    two.setShape(.{ .x = 50, .y = 60 }, .{ .width = 300, .height = 200 });
    two.setOpen(true);
    // As the player closes it
    windows.close(page);
    p.follow(&windows);
    try std.testing.expectEqualStrings("First", page.title);
    try std.testing.expectEqual(math.Rect{ .x = 50, .y = 60, .width = 300, .height = 200 }, two.rectNow().?);
    try std.testing.expectEqual(null, one.rectNow());
    try std.testing.expect(!one.isOpen() and two.isOpen());
    try std.testing.expect(one.wasClosed() and !one.wasClosed() and !two.wasClosed());
    one.drop();
    p.follow(&windows);
    try std.testing.expectEqual(1, windows.pages.items.len);
    two.drop();
}
