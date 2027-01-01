//! Tests docked tools, drawn with the UI plugins get.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Harness = @import("../tests_plugins.zig").Harness;
const Docked = @import("Docked.zig");
const ToolDocument = @import("ToolDocument.zig");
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

/// Has no code, only owns what the tests make.
fn start(h: *Harness) !W.Api {
    try h.plugins.read(io, try h.folder("docks", "example.docks", "title: \"Docks\"", null), .{});
    try h.plugins.start();
    h.plugins.idle();
    return h.plugins.named("example.docks").?.plugin.?.lifetime.things.api;
}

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

    /// For two, so one started after this.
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

    // A document opens in a mode that has a place for it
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
    // Nothing is saved for a tool that was only opened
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
    // This mode has no place for the other panel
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
    // As if it had the focus, whatever really does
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

/// What plugins add to a tool, and the calls they get.
const Adds = struct {
    panel: wraith.Skry.Owned = .none,

    added: W.ToolPart = .none,

    words: wraith.Skry.Owned = .none,
    bytes: wraith.Skry.Owned = .none,
    tool: W.Tool = .none,
    list: W.DockPanel = .none,

    document: W.ToolDocument = .none,

    /// How many are open, and how many ever were.
    open: os.atomic.Value(u32) = .init(0),

    opened: os.atomic.Value(u32) = .init(0),
    frames: os.atomic.Value(u32) = .init(0),
    builds: os.atomic.Value(u32) = .init(0),
    details: os.atomic.Value(u32) = .init(0),
    shown: os.atomic.Value(u32) = .init(0),
    used: os.atomic.Value(u32) = .init(0),

    /// Of `words`, while it's open.
    page: W.ToolPage = .none,

    /// Of the last `bytes`.
    bytes_page: W.ToolPage = .none,

    /// For the next frame.
    asks: os.atomic.Value(enum(u32) { nothing, open_other, rename, close, let_go, move_out, put_back }) = .init(.nothing),

    /// First letter of the view last built.
    picked: os.atomic.Value(u32) = .init(0),

    const View = struct {
        of: *Adds,
        page: W.ToolPage,
        letter: u8,

        pub fn build(v: *View, ui: Ui.View, tools: Ui.View) void {
            v.of.picked.store(v.letter, .release);
            _ = v.of.builds.fetchAdd(1, .release);
            tools.button("Do it", .init(v, press));
            ui.text("A view");
        }

        fn press(_: *View) void {}

        pub fn hasDetails(_: *View) bool {
            return true;
        }

        pub fn details(v: *View, ui: Ui.View) void {
            _ = v.of.details.fetchAdd(1, .release);
            ui.text("Details");
        }

        pub fn detailedAsset(_: *View) ?W.AssetPart {
            return .{ .asset = 7 };
        }

        pub fn drop(v: *View) void {
            _ = v.of.open.fetchSub(1, .release);
            v.page.drop();
            testing.allocator.destroy(v);
        }
    };

    fn make(x: *Adds, page: W.ToolPage, letter: u8) W.ToolView {
        const v = testing.allocator.create(View) catch {
            page.drop();
            return .none;
        };
        v.* = .{ .of = x, .page = page, .letter = letter };
        _ = x.open.fetchAdd(1, .release);
        _ = x.opened.fetchAdd(1, .release);
        return .from(v);
    }

    fn openPanel(x: *Adds, page: W.ToolPage) W.ToolView {
        return x.make(page, 'P');
    }

    fn openWords(x: *Adds, page: W.ToolPage, name: []const u8) W.ToolView {
        if (!std.mem.eql(u8, name, "one")) {
            page.drop();
            return .none;
        }
        x.page = page;
        return x.make(page, 'W');
    }

    fn openBytes(x: *Adds, page: W.ToolPage, _: []const u8) W.ToolView {
        x.bytes_page = page;
        return x.make(page, 'B');
    }

    fn frame(x: *Adds, seen: bool) void {
        defer _ = x.frames.fetchAdd(1, .release);
        if (!seen) return;
        if (x.document.table != null and x.document.isUsed()) _ = x.used.fetchAdd(1, .release);
        switch (x.asks.swap(.nothing, .acq_rel)) {
            .nothing => {},
            .open_other => x.tool.openDocument(.of(.{ .named = .{ .kind = .from("example.thing"), .name = .from("other"), .title = .from("Another") } })),
            .rename => x.bytes_page.rename("moved", "Moved"),
            .close => x.bytes_page.close(),
            .put_back => x.page.close(),
            .move_out => {
                const d: *ToolDocument = @ptrCast(@alignCast(x.document.self.?));
                d.of.moveOut(d, d.views.all.items[0].id, false);
            },
            .let_go => {
                x.document.drop();
                x.document = .none;
            },
        }
    }

    fn opens(x: *Adds, document: W.ToolDocument) void {
        const named = document.subject().get().?.named;
        std.debug.assert(std.mem.eql(u8, named.kind.slice(), "example.thing"));
        std.debug.assert(std.mem.endsWith(u8, document.title(), if (named.title.len > 0) named.title.slice() else named.name.slice()));
        x.document.drop();
        x.document = document;
        std.debug.assert(document.detailedAsset().?.asset == 7);
        _ = x.shown.fetchAdd(1, .release);
    }

    fn takeAdded(x: *Adds, panel: W.ToolPart) void {
        std.debug.assert(std.mem.eql(u8, "Added", panel.title()));
        x.added = panel;
    }

    fn buildList(x: *Adds, ui: Ui.View) void {
        ui.text("A list");
        if (x.document.table != null and x.document.hasDetails()) x.document.details(ui);
    }

    fn arrange(x: *Adds, at: W.Layout) void {
        const sides = at.across(0.3);
        sides.tabs(&[_]skry.String{.from("list")});
        sides.documents(&.{}, .init(x, buildList));
    }

    fn isPicked(x: *Adds, letter: u8) bool {
        return x.picked.load(.acquire) == letter;
    }

    fn isOpen(x: *Adds, n: u32) bool {
        return x.open.load(.acquire) == n;
    }
};

test "a tool that takes them has the panels plugins add, and their views of what its documents are about" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const api = try start(&h);
    const tools = api.tools();
    var x: Adds = .{};
    const thing: W.Subject = .of(.{ .named = .{ .kind = .from("example.thing"), .name = .from("one") } });
    try testing.expect(!tools.openDocument(thing));
    x.panel = tools.addPanel(.{ .key = .from("example.panel"), .title = .from("Added"), .beside = .from("list") }, .init(&x, Adds.openPanel));
    x.bytes = tools.addSubjectView("example.thing", .{ .title = .from("Bytes"), .order = 1 }, .init(&x, Adds.openBytes));
    x.words = tools.addSubjectView("example.thing", .{ .title = .from("Words"), .tools = .from(&[_]skry.String{.from("adds")}) }, .init(&x, Adds.openWords));
    // Not for this tool
    const others = tools.addSubjectView("example.thing", .{ .title = .from("No"), .tools = .from(&[_]skry.String{.from("other")}) }, .init(&x, Adds.openBytes));
    x.tool = tools.add(.{ .key = .from("adds"), .title = .from("Example"), .size = .{ .width = 640, .height = 400 } }, .init(&x, Adds.frame));
    x.list = x.tool.add(.{ .key = .from("list"), .title = .from("List") }, .init(&x, Adds.buildList));
    x.tool.mode("one", .init(&x, Adds.arrange));
    x.tool.takes(.init(&x, Adds.opens), .init(&x, Adds.takeAdded));

    // The panel is a tab behind the list, so it only opens once shown
    try reaches(&x.frames, 3);
    try testing.expectEqual(0, x.opened.load(.acquire));
    try testing.expect(tools.openDocument(thing));
    try until(&x, @as(u8, 'W'), Adds.isPicked);
    try testing.expectEqual(1, x.shown.load(.acquire));
    try testing.expectEqual(2, x.opened.load(.acquire));
    try reaches(&x.builds, 1);
    x.list.changed();
    try reaches(&x.details, 1);
    try reaches(&x.used, 1);
    const builds = x.builds.load(.acquire);
    x.page.changed();
    try reaches(&x.builds, builds + 1);

    // A hidden view has no tab
    x.page.setShown(false);
    try until(&x, @as(u8, 'B'), Adds.isPicked);
    x.page.setTitle("Letters");
    x.page.setShown(true);
    try until(&x, @as(u8, 'W'), Adds.isPicked);

    // It moves to its own document as it is, and back when that closes
    x.asks.store(.move_out, .release);
    try reaches(&x.shown, 2);
    try reaches(&x.frames, x.frames.load(.acquire) + 3);
    try testing.expect(x.page.isUsed());
    try testing.expectEqual(2, x.opened.load(.acquire));
    try testing.expect(tools.openDocument(thing));
    try until(&x, @as(u8, 'B'), Adds.isPicked);
    try testing.expect(!x.page.isUsed() and x.bytes_page.isUsed());
    x.asks.store(.put_back, .release);
    try until(&x, @as(u8, 'W'), Adds.isPicked);
    try testing.expect(x.page.isUsed());
    try testing.expectEqual(2, x.opened.load(.acquire));
    try testing.expectEqual(2, x.open.load(.acquire));

    // Only one view has anything for the other subject
    x.asks.store(.open_other, .release);
    try until(&x, @as(u8, 'B'), Adds.isPicked);
    try testing.expectEqual(3, x.shown.load(.acquire));
    try testing.expectEqual(3, x.open.load(.acquire));

    // Already open, so its tab comes forward
    try testing.expect(tools.openDocument(thing));
    const frames = x.frames.load(.acquire);
    try reaches(&x.frames, frames + 3);
    try testing.expectEqual(3, x.shown.load(.acquire));
    try testing.expectEqual(3, x.open.load(.acquire));

    // After a rename, it's found by its new name
    x.asks.store(.open_other, .release);
    try until(&x, @as(u8, 'B'), Adds.isPicked);
    x.asks.store(.rename, .release);
    try reaches(&x.frames, x.frames.load(.acquire) + 2);
    try testing.expect(tools.openDocument(.of(.{ .named = .{ .kind = .from("example.thing"), .name = .from("moved") } })));
    try reaches(&x.frames, x.frames.load(.acquire) + 3);
    try testing.expectEqual(3, x.shown.load(.acquire));

    x.asks.store(.close, .release);
    try until(&x, @as(u32, 2), Adds.isOpen);
    x.asks.store(.open_other, .release);
    try until(&x, @as(u32, 3), Adds.isOpen);
    try testing.expectEqual(4, x.shown.load(.acquire));

    // The plugin can take its view back
    x.bytes.drop();
    try testing.expectEqual(1, x.open.load(.acquire));

    // Dropping a document leaves it open until its tool goes
    x.asks.store(.let_go, .release);
    try reaches(&x.frames, x.frames.load(.acquire) + 2);
    try testing.expectEqual(1, x.open.load(.acquire));
    x.tool.drop();
    x.list.drop();
    x.panel.drop();
    x.words.drop();
    others.drop();
    try testing.expect(!tools.openDocument(thing));
    try testing.expectEqual(0, x.open.load(.acquire));
    try testing.expect(x.added.isGone());
    x.added.drop();
}

const Plain = struct {
    fn frame(_: *Plain, _: bool) void {}
};

test "a withheld tool is closed, and nothing opens it until it's let go" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();
    const api = try start(&h);
    var plain: Plain = .{};
    const tools = api.tools();
    // Before the tool exists
    const early = tools.withhold("example.docks", "late", "Not yet");
    const tool = tools.add(.{ .key = .from("late"), .title = .from("Late"), .open = true }, .init(&plain, Plain.frame));
    try testing.expect(!tool.isOpen() and tools.isWithheld("example.docks", "late"));
    tool.setOpen(true);
    tool.focus();
    try testing.expect(!tool.isOpen());
    try testing.expectError(error.Withheld, tools.focus("example.docks", "late"));
    early.drop();
    try testing.expect(!tool.isOpen() and !tools.isWithheld("example.docks", "late"));
    try tools.focus("example.docks", "late");
    try testing.expect(tool.isOpen());
    // Withheld twice, it stays closed until both are gone. Without a reason, its tile goes too
    const a = testing.allocator;
    const withheld = &h.plugins.named("example.docks").?.plugin.?.lifetime.things.display.withheld;
    const one = tools.withhold("example.docks", "late", "Not now");
    try testing.expect(!tool.isOpen());
    const why = (try withheld.find(a, "example.docks", "late")).?.why.?;
    defer a.free(why);
    try testing.expectEqualStrings("Not now", why);
    const other = tools.withhold("example.docks", "late", null);
    try testing.expect((try withheld.find(a, "example.docks", "late")).?.why == null);
    one.drop();
    tool.setOpen(true);
    try testing.expect(!tool.isOpen());
    other.drop();
    tool.setOpen(true);
    try testing.expect(tool.isOpen());
    try testing.expectError(error.NotThere, tools.focus("example.docks", "other"));
    h.plugins.stop();
    h.plugins.idle();
}
