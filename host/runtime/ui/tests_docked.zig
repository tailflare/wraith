//! Tests docked tools, drawn with the UI plugins get.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Harness = @import("../tests_plugins.zig").Harness;
const Docked = @import("Docked.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const testing = std.testing;
const io = testing.io;

fn until(ctx: anytype, arg: anytype, comptime f: fn (@TypeOf(ctx), @TypeOf(arg)) bool) !void {
    for (0..5000) |_| {
        if (f(ctx, arg)) return;
        os.thread.sleepMs(1);
    }
    return error.TestTimedOut;
}

/// A plugin without code, to own what these tests make.
fn start(h: *Harness) !W.Api {
    try h.plugins.read(io, try h.folder("docks", "example.docks", "title: \"Docks\"", null), .{});
    try h.plugins.start();
    h.plugins.idle();
    return h.plugins.named("example.docks").?.plugin.?.lifetime.things.api;
}

/// A tool's docked panels, and the calls its plugin got.
const Docks = struct {
    tool: W.Tool = .none,
    list: W.DockPanel = .none,
    more: W.DockPanel = .none,
    file: W.DockPanel = .none,
    thread: os.atomic.Value(u32) = .init(0),
    wrong_thread: os.atomic.Value(bool) = .init(false),
    frames: os.atomic.Value(u32) = .init(0),
    hidden: os.atomic.Value(u32) = .init(0),
    lists: os.atomic.Value(u32) = .init(0),
    mores: os.atomic.Value(u32) = .init(0),
    files: os.atomic.Value(u32) = .init(0),
    empties: os.atomic.Value(u32) = .init(0),
    bars: os.atomic.Value(u32) = .init(0),

    /// Set to drop `file` in the next frame, like its own handler would.
    drops: os.atomic.Value(bool) = .init(false),

    fn called(d: *Docks, n: *os.atomic.Value(u32)) void {
        const now = os.thread.currentId();
        if (d.thread.cmpxchgStrong(0, now, .monotonic, .monotonic)) |was| if (was != now) d.wrong_thread.store(true, .monotonic);
        _ = n.fetchAdd(1, .release);
    }

    fn frame(d: *Docks, seen: bool) void {
        d.called(if (seen) &d.frames else &d.hidden);
        if (d.drops.swap(false, .acq_rel)) d.file.drop();
    }

    fn buildList(d: *Docks, ui: Ui.View) void {
        d.called(&d.lists);
        ui.text("A list");
    }

    fn buildMore(d: *Docks, ui: Ui.View) void {
        d.called(&d.mores);
        ui.text("More");
    }

    fn buildFile(d: *Docks, ui: Ui.View) void {
        d.called(&d.files);
        ui.text("A file");
    }

    fn buildEmpty(d: *Docks, ui: Ui.View) void {
        d.called(&d.empties);
        ui.text("Nothing's open");
    }

    fn buildBar(d: *Docks, ui: Ui.View) void {
        d.called(&d.bars);
        ui.text("example");
    }

    fn work(d: *Docks, at: W.Layout) void {
        const sides = at.across(0.3);
        sides.tabs(&[_]skry.String{.from("list")});
        sides.documents(&.{}, .init(d, buildEmpty));
    }

    fn look(_: *Docks, at: W.Layout) void {
        at.tabs(&[_]skry.String{ .from("more"), .from("missing") });
    }

    /// Waits for two more frames, so that one has started since.
    fn wait(d: *Docks) !void {
        try reaches(&d.frames, d.frames.load(.acquire) + 2);
    }
};

fn reaches(n: *os.atomic.Value(u32), least: u32) !void {
    try until(n, least, struct {
        fn f(x: *os.atomic.Value(u32), to: u32) bool {
            return x.load(.acquire) >= to;
        }
    }.f);
}

test "a docked tool's panels are where its modes have them, and all it's given is called on one thread" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    var d: Docks = .{};
    d.tool = api.tools().add(.{ .key = .from("docks"), .title = .from("Example docks"), .size = .{ .width = 640, .height = 400 } }, .init(&d, Docks.frame));
    try testing.expect(d.tool.table != null);
    d.list = d.tool.add(.{ .key = .from("list"), .title = .from("List"), .live = true }, .init(&d, Docks.buildList));
    d.more = d.tool.add(.{ .key = .from("more"), .title = .from("More") }, .init(&d, Docks.buildMore));
    d.tool.bar(.init(&d, Docks.buildBar));
    d.tool.mode("work", .init(&d, Docks.work));
    d.tool.mode("look", .init(&d, Docks.look));
    try reaches(&d.lists, 3);
    try reaches(&d.empties, 1);
    try reaches(&d.bars, 3);
    try d.wait();
    try testing.expect(d.list.isSeen() and d.list.isOpen());
    try testing.expect(!d.more.isSeen() and !d.more.isOpen());
    try testing.expectEqual(0, d.mores.load(.acquire));

    // Only rebuilt when it changes, unless it's live
    d.tool.setMode(1);
    try reaches(&d.mores, 1);
    try d.wait();
    try testing.expect(d.more.isSeen() and !d.list.isSeen());
    try testing.expectEqual(1, d.tool.currentMode());
    try testing.expectEqual(1, d.mores.load(.acquire));
    d.more.changed();
    try reaches(&d.mores, 2);

    // A document opens where there's a place for it
    d.file = d.tool.add(.{ .key = .from("file"), .title = .from("example.txt"), .document = true }, .init(&d, Docks.buildFile));
    try reaches(&d.files, 1);
    try d.wait();
    try testing.expect(d.file.isSeen() and d.file.isUsed() and d.list.isSeen() and !d.more.isSeen());
    try testing.expectEqual(0, d.tool.currentMode());
    d.file.setCount(3);
    d.file.setTitle("other.txt");
    d.file.setOpen(false);
    try d.wait();
    try testing.expect(!d.file.isOpen() and !d.file.isSeen());
    d.file.focus();
    try d.wait();
    try testing.expect(d.file.isSeen());
    d.drops.store(true, .release);
    const empties = d.empties.load(.acquire);
    try reaches(&d.empties, empties + 1);

    d.tool.setOpen(false);
    try reaches(&d.hidden, 1);
    try testing.expect(!d.list.isSeen());
    d.tool.setOpen(true);
    try d.wait();
    h.plugins.stop();
    h.plugins.idle();
    try testing.expect(!d.wrong_thread.load(.monotonic));
}

test "a docked tool without modes has its panels as tabs, and is dropped with them in it" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    var d: Docks = .{};
    d.tool = api.tools().add(.{ .key = .from("docks"), .title = .from("Example docks"), .size = .{ .width = 640, .height = 400 } }, .init(&d, Docks.frame));
    d.list = d.tool.add(.{ .key = .from("list"), .title = .from("List") }, .init(&d, Docks.buildList));
    d.more = d.tool.add(.{ .key = .from("more"), .title = .from("More") }, .init(&d, Docks.buildMore));
    d.more.focus();
    try reaches(&d.mores, 1);
    try d.wait();
    try testing.expect(d.list.isOpen() and d.more.isOpen());
    d.tool.drop();
    d.list.drop();
    d.more.drop();
}

fn openWith(api: W.Api, d: *Docks) void {
    d.tool = api.tools().add(.{ .key = .from("docks"), .title = .from("Example docks"), .size = .{ .width = 640, .height = 400 } }, .init(d, Docks.frame));
    d.list = d.tool.add(.{ .key = .from("list"), .title = .from("List") }, .init(d, Docks.buildList));
    d.more = d.tool.add(.{ .key = .from("more"), .title = .from("More") }, .init(d, Docks.buildMore));
    d.tool.mode("work", .init(d, Docks.work));
    d.tool.mode("look", .init(d, Docks.look));
}

fn isIn(d: *Docks, mode: u32) bool {
    return d.tool.currentMode() == mode;
}

test "a docked tool's as the player left it once it's made again, till every window's put back" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    const chosen = &h.player.chosen;
    const at: @import("../player/Chosen.zig").Place = .{ .in = .all, .path = &.{ "windows", "example.docks", "docks" } };
    var d: Docks = .{};
    openWith(api, &d);
    try reaches(&d.frames, 3);
    // Nothing's saved for one that's only been opened
    try testing.expectEqual(null, try chosen.read(testing.allocator, at));
    d.tool.setMode(1);
    d.list.focus();
    for (0..5000) |_| {
        const text = try chosen.read(testing.allocator, at) orelse "";
        defer testing.allocator.free(text);
        if (std.mem.find(u8, text, "list") != null) break;
        os.thread.sleepMs(1);
    } else return error.TestTimedOut;
    d.tool.drop();
    d.list.drop();
    d.more.drop();

    var again: Docks = .{};
    openWith(api, &again);
    try until(&again, @as(u32, 1), isIn);
    try again.wait();
    try testing.expect(again.list.isOpen() and again.more.isOpen());
    api.overlay().putWindowsBack();
    try until(&again, @as(u32, 0), isIn);
    again.tool.setMode(1);
    try until(&again, @as(u32, 1), isIn);
    try again.wait();
    try testing.expect(!again.list.isOpen() and again.more.isOpen());
    again.tool.drop();
    again.list.drop();
    again.more.drop();
}

test "a panel in its own window is listed under the tool's tile, and raised from there" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    const bar = &h.display.overlay.bar;
    var d: Docks = .{};
    d.tool = api.tools().add(.{ .key = .from("docks"), .title = .from("Example docks"), .size = .{ .width = 640, .height = 400 } }, .init(&d, Docks.frame));
    d.list = d.tool.add(.{ .key = .from("list"), .title = .from("List") }, .init(&d, Docks.buildList));
    // Which has no place for the other
    d.tool.mode("work", .init(&d, Docks.work));
    try reaches(&d.lists, 1);
    d.more = d.tool.add(.{ .key = .from("own"), .title = .from("On its own"), .size = .{ .width = 200, .height = 100 } }, .init(&d, Docks.buildMore));
    d.more.focus();
    const Listed = struct {
        fn is(b: @TypeOf(bar), n: usize) bool {
            b.lock.lock();
            defer b.lock.unlock();
            const t = b.tiles.items[b.tiles.items.len - 1];
            return t.windows.len == n and (n == 0 or std.mem.eql(u8, t.windows[0].title, "On its own"));
        }
    };
    try until(bar, @as(usize, 1), Listed.is);
    const t = bar.tiles.items[bar.tiles.items.len - 1];
    bar.raise(t.id, t.windows[0].id);
    bar.raise(t.id, 1000);
    try d.wait();
    d.more.setOpen(false);
    try until(bar, @as(usize, 0), Listed.is);
    d.tool.drop();
    d.more.drop();
    d.list.drop();
}

test "a path's picked over the docked tool in use, and let go as it's answered or the tool goes" {
    const Picking = @import("../files/Picking.zig");
    const Heard = struct {
        times: os.atomic.Value(u32) = .init(0),

        fn hear(ctx: *anyopaque, _: Picking.How) void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            _ = x.times.fetchAdd(1, .release);
        }
    };
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    const things = &h.plugins.named("example.docks").?.plugin.?.lifetime.things;
    var d: Docks = .{};
    d.tool = api.tools().add(.{ .key = .from("docks"), .title = .from("Example docks"), .size = .{ .width = 640, .height = 400 } }, .init(&d, Docks.frame));
    d.list = d.tool.add(.{ .key = .from("list"), .title = .from("List") }, .init(&d, Docks.buildList));
    try reaches(&d.lists, 1);
    // As if it had the focus, whoever has it here
    const front = &h.display.windows.front;
    const tool: *Docked = @ptrCast(@alignCast(d.tool.self.?));
    front.say(tool, true);

    var heard: Heard = .{};
    const p = try Picking.create(things, .{}, .{ .ctx = &heard, .func = Heard.hear });
    _ = p.held();
    try p.open();
    try until(p, {}, struct {
        fn f(x: *Picking, _: void) bool {
            return @atomicLoad(?*@import("lib_ui").Panel, &x.view, .acquire) != null;
        }
    }.f);
    try d.wait();
    try testing.expectEqual(0, heard.times.load(.acquire));
    p.cancel();
    try testing.expectEqual(1, heard.times.load(.acquire));
    try until(p, {}, struct {
        fn f(x: *Picking, _: void) bool {
            return x.thing.refs.load(.acquire) == 1;
        }
    }.f);
    p.thing.unref();

    front.say(tool, true);
    var left: Heard = .{};
    try Picking.start(things, .{}, .{ .ctx = &left, .func = Heard.hear });
    d.tool.drop();
    try reaches(&left.times, 1);
    try testing.expectEqual(null, front.take());
    d.list.drop();
}
