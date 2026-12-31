//! A `Wraith.Tool`: a window with docked panels. Any thread can call it, and changes apply on its own thread before the next frame.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const c = @import("lib_imgui").c;
const kit = @import("lib_ui");
const Themes = @import("shared_themes");
const Tool = @import("Tool.zig");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Added = @import("Added.zig");
const DockPanel = @import("DockPanel.zig");
const PluginScene = @import("../scene/PluginScene.zig");
const ToolDetails = @import("../scene/ToolDetails.zig");
const ToolViews = @import("ToolViews.zig");
const Bar = @import("../overlay/Bar.zig");
const Mode = @import("DockMode.zig");
const Build = @import("Panels.zig").Build;
const Places = @import("Places.zig");
const Relay = @import("../drawers/Relay.zig");
const ToolDocument = @import("ToolDocument.zig");
const ToolPanel = @import("ToolPanel.zig");
const ToolThread = @import("ToolThread.zig");
const Picking = @import("../files/Picking.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Dock = kit.Dock;
const Rect = kit.paint.Rect;
const frame = kit.frame;

const Docked = @This();

const log = std.log.scoped(.tools);

pub const Frame = @typeInfo(@TypeOf(W.Tools.add)).@"fn".param_types[2].?;
const Arrange = Mode.Arrange;
const OpenedFn = @typeInfo(@TypeOf(W.Tool.takes)).@"fn".param_types[1].?;
const Opened = Things.Callback(OpenedFn);
const AddedFn = @typeInfo(@TypeOf(W.Tool.takes)).@"fn".param_types[2].?;
const AddedPanel = Things.Callback(AddedFn);

const status_h = 27;

/// Clear of the window's cut corner.
const corner = 36;

/// Before its title bar's first thing.
const logo_w = 39;

const name_gap = 10;
const bar_buttons = [_]frame.Button{ .maximize, .close };

/// How the player left it.
const Layout = struct {
    /// While it isn't maximized.
    rect: ?math.Rect = null,

    maximized: bool = false,
    mode: ?[]const u8 = null,

    /// By their labels.
    modes: std.json.ArrayHashMap(Dock.Saved) = .{},
};

thing: Things.Thing,
a: std.mem.Allocator,
tool: *Tool = undefined,
tile: ?*Bar.Tile = null,

/// For its documents about entities. Null in tests.
scene: ?*PluginScene,

/// How its tile is.
state: Ui.TileState = .{},

themes: Themes,
arena: std.heap.ArenaAllocator,

/// Beside it.
name: []const u8 = "",

/// Guards everything up to the thread's own fields.
lock: os.sync.Mutex = .{},

/// There's a `tool`.
ready: bool = false,

/// It's to have nothing more.
over: bool = false,

asks: std.ArrayList(Ask) = .empty,

/// Panels, each held until the tool's thread releases it.
holds: std.ArrayList(*DockPanel) = .empty,

/// `at`, for any thread.
mode_at: os.atomic.Value(u32) = .init(0),

theme: ?W.Theme = null,

// Its thread's

/// Its window's first, before its display's scale.
size: math.Size,

place: Places.Named,

/// What `details` gives.
added_details: ToolDetails,
saved: ?Layout = null,

/// What `saved` is in.
saved_in: std.heap.ArenaAllocator,

/// `saved` is only this game's.
in_game: bool = false,

/// `Places.resets` when `saved` was read.
resets: u32,

/// `signature` when it was last saved, and at the last frame. Null before its first.
signed: ?u64 = null,

last: u64 = 0,
signed_at: usize = 0,

/// Of its other windows, as its tile was last told.
listed: u64 = 0,

/// Its window's been moved, and its panels follow at the next frame.
moving: bool = false,

framed: Things.Callback(Frame),

/// What its plugin's told last.
seen: bool = false,

/// The requests being handled.
doing: std.ArrayList(Ask) = .empty,

/// The panels that aren't documents.
pages: std.ArrayList(*Dock.Page) = .empty,

modes: std.ArrayList(*Mode) = .empty,

/// It takes panels plugins add, which are here, and `Added.changes` when they were found.
takes_panels: bool = false,

taken: std.ArrayList(*ToolPanel) = .empty,
found: ?u32 = null,

/// Its documents about things, those still to be opened, and what's told of each. Null if it has none.
documents: std.ArrayList(*ToolDocument) = .empty,

opened: ?*Opened = null,

/// What's told of each of `taken`.
added_panel: ?*AddedPanel = null,

subjects: std.ArrayList(*Subject) = .empty,

/// The layout used if the plugin gives none.
plain: Mode,

at: usize = 0,
strips: std.EnumArray(Part, ?*Strip) = .initFill(null),

/// Paths being picked over it, the newest last. Each has a reference.
picks: std.ArrayList(*Picking) = .empty,

/// Held while it's drawn.
on: *Tool = undefined,

maximized: bool = false,

/// How lit its title bar is, from 0 to 1. Lit while focused.
lit: f32 = 0,

/// The viewport of panels whose window should close, or 0.
closing: c.ImGuiID = 0,

/// The areas that move the window, and the ones last sent to it.
grips: std.ArrayList(math.Rect) = .empty,

gripped: std.ArrayList(math.Rect) = .empty,

const Part = enum { bar, status, banner };

/// A part of its window that a plugin describes, each frame.
const Strip = struct {
    build: Things.Callback(Build),
    view: *kit.Panel,

    fn describe(s: *Strip, ui: Ui.View) void {
        s.build.invoke(.{ui});
    }

    fn run(s: *Strip) void {
        s.view.changed();
        s.view.run();
    }
};

/// Something to open a document about, with its text.
pub const Subject = struct {
    arena: std.heap.ArenaAllocator,
    what: W.Subject,

    fn of(a: std.mem.Allocator, what: W.Subject) error{OutOfMemory}!*Subject {
        const s = try a.create(Subject);
        errdefer a.destroy(s);
        s.* = .{ .arena = .init(a), .what = what };
        errdefer s.arena.deinit();
        const value = what.get() orelse return s;
        if (value == .named) {
            const text = s.arena.allocator();
            s.what = .of(.{ .named = .{
                .kind = .from(try text.dupe(u8, value.named.kind.slice())),
                .name = .from(try text.dupe(u8, value.named.name.slice())),
                .title = .from(try text.dupe(u8, value.named.title.slice())),
                .icon = .from(try text.dupe(u8, value.named.icon.slice())),
            } });
        }
        return s;
    }

    pub fn free(s: *Subject, a: std.mem.Allocator) void {
        s.arena.deinit();
        a.destroy(s);
    }
};

const Ask = union(enum) {
    /// Has a reference.
    focus: *DockPanel,

    /// Likewise.
    open: struct { panel: *DockPanel, open: bool },

    /// With a title of the tool's, likewise.
    title: struct { panel: *DockPanel, title: []const u8 },

    /// What its x does, likewise.
    closing: struct { panel: *DockPanel, run: *DockPanel.Closing },

    add_mode: *Mode,
    mode: usize,
    put_back,
    part: struct { which: Part, strip: *Strip },

    /// Has a reference.
    pick: *Picking,

    /// A `Dock.Out.id`.
    raise: u32,

    /// It takes panels, and has documents about things if there's one.
    takes: struct { opened: ?*Opened, added: ?*AddedPanel },

    subject: *Subject,

    /// Has a reference.
    close: *ToolDocument,

    /// A view of it by its id, to a document of its own, likewise. The mouse has it if it's `held`.
    move_out: struct { document: *ToolDocument, id: u64, held: bool },

    /// It isn't done.
    fn forget(one: Ask, x: *Docked) void {
        switch (one) {
            .focus => |p| p.thing.unref(),
            .open => |o| o.panel.thing.unref(),
            .title => |t| {
                x.a.free(t.title);
                t.panel.thing.unref();
            },
            .closing => |o| {
                DockPanel.letGoOf(x.a, o.run);
                o.panel.thing.unref();
            },
            .add_mode => |m| m.destroy(),
            .part => |p| x.letGoPart(p.strip),
            .pick => |p| p.leave(),
            .takes => |t| {
                if (t.opened) |s| x.letGoTold(s);
                if (t.added) |s| x.letGoTold(s);
            },
            .move_out => |m| m.document.thing.unref(),
            .subject => |s| s.free(x.a),
            .close => |d| d.thing.unref(),
            .mode, .put_back, .raise => {},
        }
    }
};

/// Null, with `framed` dropped, if Windows won't or its plugin's unloading.
pub fn create(things: *Things, scene: ?*PluginScene, options: W.ToolOptions, framed: Frame) ?*Docked {
    return tryCreate(things, scene, options, framed) catch |err| {
        if (err != error.Closing) log.warn("can't open {s}'s tool: {t}", .{ things.id, err });
        return null;
    };
}

fn tryCreate(things: *Things, scene: ?*PluginScene, options: W.ToolOptions, framed: Frame) !*Docked {
    const a = things.display.overlay.a;
    const x = make: {
        errdefer framed.drop();
        if (things.api.table == null) return error.Closing;
        const x = try a.create(Docked);
        errdefer a.destroy(x);
        // References for its holder, itself until it ends, and its window
        x.* = .{ .thing = .{ .things = things, .end = ends, .destroy = destroy, .refs = .init(3) }, .a = a, .scene = scene, .themes = undefined, .arena = .init(a), .framed = undefined, .plain = undefined, .size = options.size, .place = undefined, .added_details = .{ .things = things, .scene = scene, .arena = .init(a) }, .saved_in = .init(a), .resets = undefined };
        errdefer x.arena.deinit();
        errdefer x.saved_in.deinit();
        x.themes = try .read(x.arena.allocator());
        x.name = try x.arena.allocator().dupe(u8, options.title.slice());
        x.plain = .init(a, things);
        const places = &things.display.places;
        x.resets = places.resets.load(.acquire);
        x.place = try .copy(.{ .places = places, .chosen = things.settings.store.chosen, .plugin = things.id, .key = options.key.slice() }, x.arena.allocator());

        x.in_game = x.place.inGame();
        x.saved = x.place.read(x.saved_in.allocator(), Layout);
        try things.addProviding(&x.thing, .{ .kind = .tool, .name = options.key.slice() });
        break :make x;
    };
    x.framed = .init(things, framed);
    things.begin();
    const api = things.api;
    x.thing.ref();
    if (Bar.Tile.create(things, .{ .label = options.title, .icon = options.icon, .order = options.order, .whileOpen = options.whileOpen }, .owned(x, pressed, unref))) |tile| {
        x.tile = tile;
        tile.serve(x);
    } else |err| {
        x.thing.unref();
        log.warn("{s} has no tile on the bar: {t}", .{ x.name, err });
    }
    // It ends with this, on an error too
    const tool = Tool.open(a, things, .{
        .window = options,
        .at = x.whereSaved(),
        .theme = x.themes.of(api.theme()).*,
        .ctx = x,
        .places = .{ .ctx = x, .rebase = rebase, .moved = moved, .close = closeIn },
        .draw = draw,
        .changed = changedState,
        .end = ended,
    }) catch |err| {
        x.drop();
        return err;
    };
    const over = over: {
        x.lock.lock();
        defer x.lock.unlock();
        x.tool = tool;
        x.ready = !x.over;
        break :over x.over;
    };
    if (over) {
        tool.close();
        x.thing.unref();
        return error.Closing;
    }
    return x;
}

fn of(ctx: *anyopaque) *Docked {
    return @ptrCast(@alignCast(ctx));
}

fn unref(x: *Docked) void {
    x.thing.unref();
}

/// What tells one from a plugin's other things.
pub fn ends(t: *Things.Thing) void {
    const x = t.as(Docked);
    const ready, const tile = was: {
        x.lock.lock();
        defer x.lock.unlock();
        x.over = true;
        defer x.ready = false;
        defer x.tile = null;
        break :was .{ x.ready, x.tile };
    };
    if (tile) |t2| t2.drop();
    if (ready) x.tool.close();
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const x = t.as(Docked);
    x.added_details.deinit();
    x.arena.deinit();
    x.saved_in.deinit();
    x.a.destroy(x);
}

/// Its window's gone, or never was: nothing of its plugin's is called after.
fn ended(ctx: *anyopaque) void {
    const x = of(ctx);
    const things = x.thing.things;
    things.display.windows.front.say(x, false);
    things.display.added.left(x);
    x.lock.lock();
    x.over = true;
    std.mem.swap(std.ArrayList(Ask), &x.asks, &x.doing);
    var had = x.holds;
    x.holds = .empty;
    x.lock.unlock();
    for (x.doing.items) |one| one.forget(x);
    x.doing.deinit(x.a);
    x.asks.deinit(x.a);
    for (x.taken.items) |t| t.letGo();
    x.taken.deinit(x.a);
    for (x.subjects.items) |s| s.free(x.a);
    x.subjects.deinit(x.a);
    for (x.documents.items) |d| d.letGo();
    x.documents.deinit(x.a);
    if (x.opened) |s| x.letGoTold(s);
    if (x.added_panel) |s| x.letGoTold(s);
    for (x.modes.items) |m| m.destroy();
    x.modes.deinit(x.a);
    x.plain.deinit();
    for (had.items) |p| p.letGo();
    had.deinit(x.a);
    for (&x.strips.values) |one| if (one) |s| x.letGoPart(s);
    for (x.picks.items) |p| p.leave();
    x.picks.deinit(x.a);
    x.pages.deinit(x.a);
    x.grips.deinit(x.a);
    x.gripped.deinit(x.a);
    x.framed.end();
    x.thing.unref();
    things.finish();
}

fn letGoPart(x: *Docked, s: *Strip) void {
    s.view.destroy();
    s.build.end();
    x.a.destroy(s);
}

/// An `Opened` or an `AddedPanel`.
fn letGoTold(x: *Docked, s: anytype) void {
    s.end();
    x.a.destroy(s);
}

/// Its tile.
fn pressed(x: *Docked) void {
    x.focus();
}

/// Brings one of its other windows to the front, by its `Dock.Out.id`.
pub fn raise(x: *Docked, id: u32) void {
    if (!x.ask(.{ .raise = id })) return;
    x.lock.lock();
    defer x.lock.unlock();
    if (x.ready) x.tool.wake();
}

/// Done before its next frame. False, with nothing done, if it's over or there isn't the memory.
pub fn ask(x: *Docked, what: Ask) bool {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.over) return false;
    x.asks.append(x.a, what) catch return false;
    return true;
}

/// Holds a reference to `p` until its thread releases it.
pub fn keep(x: *Docked, p: *DockPanel) error{ OutOfMemory, Closing }!void {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.over) return error.Closing;
    try x.holds.append(x.a, p);
}

/// Out of where it is, though it's still there to show again.
pub fn hide(x: *Docked, p: *Dock.Page) void {
    x.forEachDock(p, Dock.remove);
}

// `Wraith.Tool`

pub fn drop(x: *Docked) void {
    x.thing.drop();
}

/// Rebuilds everything in it.
pub fn changed(x: *Docked) void {
    x.lock.lock();
    defer x.lock.unlock();
    for (x.holds.items) |p| if (p.view) |v| v.changed();
}

pub fn setTitle(x: *Docked, title: []const u8) void {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.ready) x.tool.thread.setTitle(title);
}

pub fn isOpen(x: *Docked) bool {
    x.lock.lock();
    defer x.lock.unlock();
    return x.ready and x.tool.thread.isOpen();
}

pub fn setOpen(x: *Docked, open: bool) void {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.ready) x.tool.thread.setOpen(open);
}

pub fn focus(x: *Docked) void {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.ready) x.tool.focus();
}

pub fn add(x: *Docked, options: W.DockPanelOptions, build: Build) W.DockPanel {
    return .from(DockPanel.create(x, options, build, .its_own) orelse return .none);
}

pub fn takes(x: *Docked, opened: OpenedFn, added: AddedFn) void {
    const one = x.told(Opened, opened) catch return added.drop();
    const what: Ask = .{ .takes = .{ .opened = one, .added = x.told(AddedPanel, added) catch {
        if (one) |s| x.letGoTold(s);
        return;
    } } };
    if (!x.ask(what)) return what.forget(x);
    if (one != null) x.thing.things.display.added.shows(x) catch log.err("Out of memory for documents in {s}", .{x.name});
}

/// Null for none. It's dropped on an error.
fn told(x: *Docked, comptime T: type, function: anytype) error{OutOfMemory}!?*T {
    if (function.table == null) return null;
    const s = x.a.create(T) catch |err| {
        function.drop();
        return err;
    };
    s.* = .init(x.thing.things, function);
    return s;
}

/// Whether it's asked to.
pub fn tryOpenDocument(x: *Docked, what: W.Subject) bool {
    const s = Subject.of(x.a, what) catch return false;
    if (!x.ask(.{ .subject = s })) {
        s.free(x.a);
        return false;
    }
    x.focus();
    return true;
}

pub fn openDocument(x: *Docked, what: W.Subject) void {
    _ = x.tryOpenDocument(what);
}

/// A document of `ToolDocument`'s.
pub fn addDocument(x: *Docked, options: W.DockPanelOptions, build: Build) W.DockPanel {
    return .from(DockPanel.create(x, options, build, .added) orelse return .none);
}

pub fn closeDocument(x: *Docked, d: *ToolDocument) void {
    d.thing.ref();
    if (!x.ask(.{ .close = d })) d.thing.unref();
}

/// It's been closed. One that has only a view that was moved to it gives that back.
pub fn forgetDocument(x: *Docked, d: *ToolDocument) void {
    _ = x.documents.orderedRemove(std.mem.findScalar(*ToolDocument, x.documents.items, d) orelse return);
    if (d.views.is_moved and d.views.all.items.len > 0) if (x.documentOf(d.what.what)) |to| {
        d.views.moveTo(d.views.all.items[0].id, to.views) catch {};
        to.panel.changed();
    };
    d.letGo();
}

/// The one with all its views that weren't moved. Its thread only, as the next three.
fn documentOf(x: *const Docked, what: W.Subject) ?*ToolDocument {
    for (x.documents.items) |d| if (!d.views.is_moved and d.isOf(what)) return d;
    return null;
}

/// Whether the view with `id` of what `d` is about is in a document of its own.
pub fn hasMoved(x: *const Docked, d: *const ToolDocument, id: u64) bool {
    for (x.documents.items) |one| if (one.views.is_moved and one.isOf(d.what.what) and one.views.titleOf(id) != null) return true;
    return false;
}

/// All that are about what `d` is.
pub fn rename(x: *Docked, d: *ToolDocument, name: []const u8, title: []const u8) void {
    const was = d.what.what;
    for (x.documents.items) |one| if (one.isOf(was)) one.rename(name, title);
}

/// Before its next frame. With `held`, it's dragged on from there.
pub fn moveOut(x: *Docked, d: *ToolDocument, id: u64, held: bool) void {
    d.thing.ref();
    if (!x.ask(.{ .move_out = .{ .document = d, .id = id, .held = held } })) d.thing.unref();
}

pub fn details(x: *Docked) W.ToolDetails {
    return .from(&x.added_details);
}

pub fn views(x: *Docked) W.ToolViews {
    return .from(ToolViews.create(x, x.scene) catch return .none);
}

pub fn mode(x: *Docked, label: []const u8, how: Arrange) void {
    defer how.drop();
    const m = Mode.create(x.a, x.thing.things, label) catch return log.err("Out of memory for a tool's mode", .{});
    m.arrange(how) catch {
        log.err("Out of memory for a tool's mode", .{});
        return m.destroy();
    };
    if (!x.ask(.{ .add_mode = m })) m.destroy();
}

pub fn setMode(x: *Docked, to: u32) void {
    _ = x.ask(.{ .mode = to });
}

pub fn currentMode(x: *Docked) u32 {
    return x.mode_at.load(.acquire);
}

pub fn putBack(x: *Docked) void {
    _ = x.ask(.put_back);
}

pub fn bar(x: *Docked, build: Build) void {
    x.setPart(.bar, build);
}

pub fn status(x: *Docked, build: Build) void {
    x.setPart(.status, build);
}

pub fn banner(x: *Docked, build: Build) void {
    x.setPart(.banner, build);
}

fn setPart(x: *Docked, which: Part, build: Build) void {
    const s = x.a.create(Strip) catch return build.drop();
    s.build = .init(x.thing.things, build);
    s.view = kit.Panel.create(.{ .a = x.a, .build = .init(s, Strip.describe), .wake = .{ .ctx = x, .func = DockPanel.woken }, .look = if (which == .bar) .header else .small, .docked = true }) catch {
        s.build.end();
        return x.a.destroy(s);
    };
    if (!x.ask(.{ .part = .{ .which = which, .strip = s } })) x.letGoPart(s);
}

pub fn commands(x: *Docked, menu: Ui.View) void {
    Relay.addCommands(menu, .{ .ctx = x, .func = commandsOfUsed }, .none);
}

pub fn setTheme(x: *Docked, theme: ?W.Theme) void {
    x.lock.lock();
    defer x.lock.unlock();
    x.theme = theme;
}

// Its thread

/// The current mode.
fn current(x: *Docked) *Mode {
    return if (x.modes.items.len == 0) &x.plain else x.modes.items[x.at];
}

fn dock(x: *Docked) *Dock {
    return &x.current().dock;
}

fn commandsOfUsed(ctx: *anyopaque, m: *kit.Menu) void {
    if (of(ctx).dock().used) |p| if (p.commands) |source| return source.func(source.ctx, m);
    _ = m.command(.{ .label = "Nothing to do", .enabled = false });
}

/// Adds a command for each of its panels.
pub fn panels(x: *Docked, menu: Ui.View) void {
    Relay.addCommands(menu, .{ .ctx = x, .func = commandsOfPanels }, .none);
}

fn commandsOfPanels(ctx: *anyopaque, m: *kit.Menu) void {
    const x = of(ctx);
    const its = x.current();
    const d = &its.dock;
    var picked: ?*Dock.Page = null;
    for ([_]bool{ true, false }) |here| {
        for (x.pages.items) |p| {
            const is_open = d.find(p) != null;
            if ((is_open or its.has(p)) != here) continue;
            if (m.command(.{ .label = p.title, .on = is_open })) picked = p;
        }
        m.line();
    }
    const p: *DockPanel = DockPanel.ofPage(picked orelse return);
    if (d.find(&p.page) != null) p.setOpen(false) else p.focus();
}

/// Finds the panels plugins have added since, and lets go of those that are over.
fn followTaken(x: *Docked) void {
    if (!x.takes_panels) return;
    const s = &x.thing.things.display.added;
    const now = s.changes.load(.acquire);
    if (x.found != now) {
        x.found = now;
        x.findTaken(s) catch log.err("Out of memory for panels in {s}", .{x.name});
    }
    for (x.taken.items) |t| t.follow();
}

fn findTaken(x: *Docked, s: *Added) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const kinds = try s.panels(arena.allocator(), x.place.key);
    defer for (kinds) |k| k.thing.unref();
    var i: usize = 0;
    while (i < x.taken.items.len) {
        const t = x.taken.items[i];
        if (std.mem.findScalar(*Added.Kind, kinds, t.kind) != null) {
            i += 1;
            continue;
        }
        _ = x.taken.orderedRemove(i);
        t.letGo();
    }
    for (kinds) |k| {
        const is_here = for (x.taken.items) |t| {
            if (t.kind == k) break true;
        } else false;
        if (is_here) continue;
        try x.taken.ensureUnusedCapacity(x.a, 1);
        const t = ToolPanel.create(x, k) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Closing => continue,
        };
        x.taken.appendAssumeCapacity(t);
        tellOf(x.added_panel, W.ToolPart, t);
    }
}

/// Opens the documents it's been asked for.
fn tellSubjects(x: *Docked) void {
    defer x.subjects.clearRetainingCapacity();
    for (x.subjects.items) |s| {
        const is_open = x.documentOf(s.what);
        if (is_open) |d| d.focus();
        if (is_open != null or x.opened == null) {
            s.free(x.a);
            continue;
        }
        _ = x.newDocument(s, null) catch |err| {
            s.free(x.a);
            if (err == error.OutOfMemory) log.err("Out of memory for a document in {s}", .{x.name});
        };
    }
}

/// Takes `s` if it opens.
fn newDocument(x: *Docked, s: *Subject, from: ?ToolDocument.Moved) error{ OutOfMemory, Closing }!*ToolDocument {
    try x.documents.ensureUnusedCapacity(x.a, 1);
    const d = try ToolDocument.create(x, s, from);
    x.documents.appendAssumeCapacity(d);
    tellOf(x.opened, W.ToolDocument, d);
    return d;
}

/// Gives `callback` `one`, with a reference, as a `T`.
fn tellOf(callback: anytype, comptime T: type, one: anytype) void {
    const s = callback orelse return one.drop();
    if (!s.enter()) return one.drop();
    defer s.leave();
    s.invoke(.{T.from(one)});
}

/// Beside the one it's from, or with the mouse.
fn takeOut(x: *Docked, from: *ToolDocument, id: u64, held: bool) error{ OutOfMemory, Closing }!void {
    if (from.isGone() or from.views.titleOf(id) == null) return;
    const s = try Subject.of(x.a, from.what.what);
    const d = x.newDocument(s, .{ .from = from, .id = id }) catch |err| {
        s.free(x.a);
        return err;
    };
    from.panel.changed();
    const p: *DockPanel = @ptrCast(@alignCast(d.panel.self.?));
    try x.show(p);
    if (held and c.ImGui_GetIO().*.MouseDown[0]) x.dock().grab(&p.page);
}

/// Handles requests since the last frame.
fn follow(x: *Docked) void {
    x.followTaken();
    for (x.documents.items) |d| d.follow();
    // What comes and goes by itself isn't the player's change
    var changes = false;
    var gone: ?*DockPanel = null;
    var fresh: ?*DockPanel = null;
    {
        x.lock.lock();
        defer x.lock.unlock();
        std.mem.swap(std.ArrayList(Ask), &x.asks, &x.doing);
        var i: usize = 0;
        while (i < x.holds.items.len) {
            const p = x.holds.items[i];
            if (p.build.isOver()) {
                p.next = gone;
                gone = p;
                _ = x.holds.orderedRemove(i);
                continue;
            }
            i += 1;
            p.tell();
            if (p.placed or p.page.document != null) continue;
            x.pages.ensureUnusedCapacity(x.a, 1 + count(fresh)) catch continue;
            p.placed = true;
            p.next = null;
            var last = &fresh;
            while (last.*) |one| last = &one.next;
            last.* = p;
        }
    }
    for (x.doing.items) |one| changes = changes or one == .add_mode;
    changes = x.signed != null and (changes or gone != null or fresh != null);
    if (changes and x.signature() != x.signed.?) x.save(null);
    defer x.doing.clearRetainingCapacity();
    while (gone) |p| {
        gone = p.next;
        x.hide(&p.page);
        if (std.mem.findScalar(*Dock.Page, x.pages.items, &p.page)) |i| _ = x.pages.orderedRemove(i);
        p.letGo();
    }
    var next = fresh;
    while (next) |p| : (next = p.next) x.pages.appendAssumeCapacity(&p.page);
    for (x.doing.items) |one| if (one == .add_mode) x.take(one.add_mode);
    if (fresh) |first| {
        if (x.modes.items.len == 0) x.settle(&x.plain, first) catch {};
        for (x.modes.items) |m| x.settle(m, first) catch {};
    }
    if (changes) x.sign();
    for (x.doing.items) |one| x.do(one);
}

fn count(first: ?*DockPanel) usize {
    var n: usize = 0;
    var next = first;
    while (next) |p| : (next = p.next) n += 1;
    return n;
}

/// Puts new panels where the player had them in `m`, or where it says.
fn settle(x: *Docked, m: *Mode, first: *DockPanel) !void {
    const saved = x.savedOf(m);
    var next: ?*DockPanel = first;
    if (saved) |s| while (next) |p| : (next = p.next) {
        if (m.dock.find(&p.page) == null and s.opens(p.page.id)) return x.layOut(m);
    };
    next = first;
    while (next) |p| : (next = p.next) {
        if (m.dock.find(&p.page) != null) continue;
        if (saved) |s| if (s.closes(p.page.id)) continue;
        if (m == &x.plain) try m.dock.open(&p.page) else try m.dock.add(&p.page);
    }
}

fn savedOf(x: *const Docked, m: *const Mode) ?*const Dock.Saved {
    return if (x.saved) |*s| s.modes.map.getPtr(m.label) else null;
}

/// Puts its panels as the player had them, or as it says.
fn layOut(x: *Docked, m: *Mode) error{OutOfMemory}!void {
    if (m.dock.documents == null) for (x.modes.items) |other| if (other.dock.documents != null) {
        try m.dock.giveDocuments(&other.dock);
        break;
    };
    try m.put(x.pages.items, x.savedOf(m));
    for (m.dock.outs.items) |o| o.at = x.on.fitted(o.at);
}

/// Changes as anything that's saved does.
fn signature(x: *Docked) u64 {
    const w = x.on.window;
    // It's nowhere
    if (w.isMinimized()) return x.signed orelse 0;
    var h: std.hash.Wyhash = .init(x.at);
    const maximized = w.isMaximized();
    h.update(&.{@intFromBool(maximized)});
    if (!maximized) h.update(std.mem.asBytes(&w.rect()));
    h.update(std.mem.asBytes(&x.plain.dock.signature()));
    for (x.modes.items) |m| h.update(std.mem.asBytes(&m.dock.signature()));
    return h.final();
}

fn sign(x: *Docked) void {
    x.signed = x.signature();
    x.signed_at = x.at;
    x.plain.signed = x.plain.dock.signature();
    for (x.modes.items) |m| m.signed = m.dock.signature();
}

/// Saves what the player changed, once it's let go.
fn watch(x: *Docked) void {
    if (x.moving) return;
    const was = x.signed orelse return x.sign();
    const now = x.signature();
    defer x.last = now;
    if (now == was or now != x.last) return;
    if (@as(u8, @bitCast(x.thing.things.api.windows().mouse().buttons)) == 0) x.save(null);
}

/// Without the changes in `except`.
fn save(x: *Docked, except: ?*const Mode) void {
    x.trySave(except) catch log.err("Out of memory to save where {s} is", .{x.name});
    x.sign();
}

fn trySave(x: *Docked, except: ?*const Mode) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const a = arena.allocator();
    var to = try x.window(a);
    if (x.modes.items.len == 0) try x.saveMode(a, &to, &x.plain, except);
    for (x.modes.items) |m| try x.saveMode(a, &to, m, except);
    x.place.save(to);
    x.reread();
}

/// `saved`, with its window as it is.
fn window(x: *Docked, a: std.mem.Allocator) error{OutOfMemory}!Layout {
    var to: Layout = x.saved orelse .{};
    to.modes.map = try to.modes.map.clone(a);
    const w = x.on.window;
    if (!w.isMinimized()) {
        to.maximized = w.isMaximized();
        if (!to.maximized) to.rect = w.rect();
    }
    // One that isn't here yet is still the one it was in
    if (x.at != x.signed_at) to.mode = x.current().label;
    return to;
}

fn saveMode(x: *Docked, a: std.mem.Allocator, to: *Layout, m: *const Mode, except: ?*const Mode) !void {
    if (m == except) {
        _ = to.modes.map.orderedRemove(m.label);
        return;
    }
    if (m.dock.signature() == m.signed) return;
    var now = try m.dock.save(a, x.pages.items);
    if (to.modes.map.getPtr(m.label)) |was| try now.addAbsent(a, was, x.pages.items);
    try to.modes.map.put(a, m.label, now);
}

fn reread(x: *Docked) void {
    var arena: std.heap.ArenaAllocator = .init(x.a);
    x.in_game = x.place.inGame();
    x.saved = x.place.read(arena.allocator(), Layout);
    x.saved_in.deinit();
    x.saved_in = arena;
}

/// Where its window goes.
fn whereSaved(x: *const Docked) ToolThread.At {
    const s = x.saved orelse return .{};
    return .{ .rect = s.rect, .maximized = s.maximized };
}

/// All of it as in `saved`, its panels at the next frame, once they're counted from where it is.
fn move(x: *Docked) void {
    x.on.thread.place(x.size, x.whereSaved());
    x.moving = true;
}

/// What's left of `move`, or all of it once every window's put back.
fn catchUp(x: *Docked) void {
    const resets = x.place.places.resets.load(.acquire);
    if (resets != x.resets) {
        x.resets = resets;
        x.reread();
        return x.move();
    }
    if (!x.moving) return;
    x.moving = false;
    if (x.modes.items.len == 0) x.layOut(&x.plain) catch {};
    for (x.modes.items) |m| x.layOut(m) catch {};
    const label = if (x.saved) |s| s.mode orelse "" else "";
    x.enterMode(for (x.modes.items, 0..) |m, i| {
        if (std.mem.eql(u8, m.label, label)) break i;
    } else 0);
    x.sign();
}

/// Between its layout being for every game and for this one.
fn flip(x: *Docked) void {
    if (x.signed != null and x.signature() != x.signed.?) x.save(null);
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const goes = x.place.flip(x.window(arena.allocator()) catch return);
    x.reread();
    if (goes) x.move();
}

fn forEachDock(x: *Docked, p: *Dock.Page, comptime f: fn (d: *Dock, p: *Dock.Page) void) void {
    f(&x.plain.dock, p);
    for (x.modes.items) |m| f(&m.dock, p);
}

/// Its panels go where it has them.
fn take(x: *Docked, m: *Mode) void {
    x.tryTake(m) catch {
        log.err("Out of memory for {s}", .{m.label});
        m.destroy();
    };
}

fn tryTake(x: *Docked, m: *Mode) !void {
    try x.modes.ensureUnusedCapacity(x.a, 1);
    m.of = x;
    try m.put(x.pages.items, x.savedOf(m));
    for (m.dock.outs.items) |o| o.at = x.on.fitted(o.at);
    if (x.modes.items.len == 0) {
        if (m.dock.documents != null) try x.plain.dock.giveDocuments(&m.dock);
        x.plain.dock.deinit();
        x.plain.dock = .init(x.a);
    }
    x.modes.appendAssumeCapacity(m);
    const label = if (x.saved) |s| s.mode orelse return else return;
    if (std.mem.eql(u8, m.label, label)) x.enterMode(x.modes.items.len - 1);
}

fn do(x: *Docked, one: Ask) void {
    switch (one) {
        .add_mode => return,
        .mode => |to| return x.enterMode(to),
        .put_back => {
            x.save(x.current());
            x.layOut(x.current()) catch log.err("Out of memory to reset a tool's layout", .{});
            return x.sign();
        },
        .part => |p| {
            const s = x.strips.getPtr(p.which);
            if (s.*) |old| x.letGoPart(old);
            s.* = p.strip;
            return;
        },
        .pick => |p| return x.picks.append(x.a, p) catch p.leave(),
        .focus => |p| if (!p.build.isOver()) x.show(p) catch {},
        .open => |o| if (!o.panel.build.isOver()) {
            if (!o.open) x.dock().remove(&o.panel.page) else if (x.dock().find(&o.panel.page) == null) x.show(o.panel) catch {};
        },
        .title => |t| return t.panel.take(.{ .title = t.title }),
        .closing => |o| return o.panel.take(.{ .closing = o.run }),
        .takes => |t| {
            x.takes_panels = true;
            if (x.opened) |old| x.letGoTold(old);
            if (x.added_panel) |old| x.letGoTold(old);
            x.opened = t.opened;
            x.added_panel = t.added;
            return;
        },
        .subject => |s| return x.subjects.append(x.a, s) catch s.free(x.a),
        .close => |d| x.forgetDocument(d),
        .move_out => |m| x.takeOut(m.document, m.id, m.held) catch |err| log.warn("can't move a view in {s}: {t}", .{ x.name, err }),
        .raise => |id| for (x.dock().outs.items) |o| if (o.id == id) if (x.on.windowOf(o.viewport)) |its| its.focus(),
    }
    one.forget(x);
}

/// Tells its tile of its other windows, as they change.
fn list(x: *Docked, a: std.mem.Allocator) error{OutOfMemory}!void {
    const outs = x.dock().outs.items;
    var now: u64 = outs.len;
    // In any order, as one that's raised moves
    for (outs) |o| now +%= std.hash.Wyhash.hash(o.id, o.page().title);
    if (now == x.listed) return;
    const all = try a.alloc(kit.Bar.Window, outs.len);
    for (all, outs) |*to, o| to.* = .{ .id = o.id, .title = o.page().title };
    std.mem.sort(kit.Bar.Window, all, {}, struct {
        fn before(_: void, one: kit.Bar.Window, other: kit.Bar.Window) bool {
            return one.id < other.id;
        }
    }.before);
    x.lock.lock();
    defer x.lock.unlock();
    if (x.tile) |tile| try tile.setWindows(all);
    x.listed = now;
}

/// Panels in their own windows stay as they are.
fn enterMode(x: *Docked, to: usize) void {
    if (x.at == to or to >= x.modes.items.len) return;
    x.dock().handOver(&x.modes.items[to].dock) catch return;
    x.at = to;
    x.mode_at.store(@intCast(to), .release);
}

/// Shows and focuses a panel in this mode, or a document where it is or fits.
fn show(x: *Docked, p: *DockPanel) !void {
    const page = &p.page;
    if (page.document != null and x.dock().find(page) == null) if (x.modeWith(page)) |i| x.enterMode(i);
    const d = x.dock();
    const size: math.Vec2f = .{ .x = @floatFromInt(p.size.width), .y = @floatFromInt(p.size.height) };
    if (size.x > 0 and size.y > 0 and d.find(page) == null and !x.current().has(page)) {
        const all = d.all;
        return d.openOut(page, .{ .x = @round(all.x + (all.w - size.x) / 2), .y = @round(all.y + (all.h - size.y) / 2), .w = size.x, .h = size.y });
    }
    try d.open(page);
}

fn modeWith(x: *const Docked, page: *const Dock.Page) ?usize {
    for (x.modes.items, 0..) |m, i| if (m.dock.find(page) != null) return i;
    if (x.modes.items.len == 0 or x.modes.items[x.at].dock.documents != null) return null;
    for (x.modes.items, 0..) |m, i| if (m.dock.documents != null) return i;
    return null;
}

/// Runs the plugin's, if it's still to be.
fn tell(x: *Docked, seen: bool) void {
    x.seen = seen;
    if (!seen) {
        x.lock.lock();
        defer x.lock.unlock();
        for (x.holds.items) |p| p.hid();
    }
    if (!x.framed.enter()) return;
    defer x.framed.leave();
    x.framed.invoke(.{seen});
}

pub fn notify(x: *Docked) void {
    x.lock.lock();
    defer x.lock.unlock();
    const tile = x.tile orelse return;
    if (x.state.focused) return;
    x.state.attention = true;
    tile.setState(x.state);
}

fn changedState(ctx: *anyopaque, state: Ui.TileState) void {
    const x = of(ctx);
    {
        // Its thread runs on for a moment after it ends, which drops the tile
        x.lock.lock();
        defer x.lock.unlock();
        x.state = .{ .open = state.open, .focused = state.focused, .attention = x.state.attention and !state.focused };
        if (x.tile) |tile| tile.setState(x.state);
    }
    x.thing.things.display.windows.front.say(x, state.open and state.focused);
    if (state.open and state.focused) x.thing.things.display.added.used(x);
    if (!state.open and x.seen) x.tell(false);
}

// Panels' own windows, for its tool

/// Includes modes that aren't shown.
fn rebase(ctx: *anyopaque, times: math.Vec2f, by: math.Vec2f) void {
    const x = of(ctx);
    x.plain.dock.rebase(times, by);
    for (x.modes.items) |m| m.dock.rebase(times, by);
}

fn moved(ctx: *anyopaque, viewport: c.ImGuiID, r: Rect) void {
    of(ctx).dock().moved(viewport, r);
}

fn closeIn(ctx: *anyopaque, viewport: c.ImGuiID) void {
    of(ctx).dock().closeIn(viewport);
}

/// The key for it's been pressed. A plugin that can't see Wraith's settings has none.
fn closesTab(x: *Docked, w: *kit.Widgets) bool {
    const settings = x.thing.things.settings;
    const key = settings.keyNamed("Wraith.OverlaySettings.closeTab") orelse return false;
    const keys = settings.store.keysOf(w.scratch(), key) catch return false;
    for (keys) |one| if (w.hears(&.{one.api()}, .{ .typing = c.ImGui_GetIO().*.WantTextInput })) return true;
    return false;
}

fn draw(ctx: *anyopaque, tool: *Tool, s: *kit.Surface) void {
    const x = of(ctx);
    const w = &s.ui;
    x.on = tool;
    x.catchUp();
    x.follow();
    x.tell(true);
    x.follow();
    x.tellSubjects();
    x.maximized = tool.window.isMaximized();
    tool.shown.?.opacity = x.thing.things.display.overlay.opacity.load(.monotonic);
    {
        x.lock.lock();
        defer x.lock.unlock();
        w.theme = x.themes.of(x.theme orelse x.thing.things.api.theme()).*;
    }
    const size = s.io.DisplaySize;
    c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(size, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin("Tool", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoBringToFrontOnFocus | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoScrollWithMouse);
    c.ImGui_PopStyleVarEx(2);
    defer c.ImGui_End();
    w.begin();
    const all: Rect = .{ .x = 0, .y = 0, .w = size.x, .h = size.y };
    w.ground(all, w.theme.colors.bg);
    const low: f32 = if (x.strips.get(.status) != null) status_h else 0;
    const inside: Rect = .{ .x = 0, .y = frame.high, .w = all.w, .h = @max(all.h - frame.high - low, 0) };
    x.lit = w.ease(x.lit, tool.window.isFocused());
    const d = x.dock();
    d.active = tool.isFocused();
    d.outside = .{ .window = all, .ctx = x, .bar = outBar };
    if (d.documents) |*documents| documents.top = .{ .high = x.bannerHeight(w, inside.w), .draw = drawBanner };
    x.list(w.scratch()) catch {};
    d.draw(w, inside.inset(Dock.gap));
    if (x.closing != 0) d.closeIn(x.closing);
    x.closing = 0;
    const asks = x.picks.items.len > 0;
    if (x.strips.get(.bar)) |b| if (!asks) b.view.hear(w);
    if (!asks) if (d.used) |p| if (p.document != null and !c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup) and x.closesTab(w)) d.close(p);
    x.drawBar(w, .{ .x = 0, .y = 0, .w = all.w, .h = frame.high });
    if (x.strips.get(.status)) |one| drawStatus(one, w, .{ .x = 0, .y = inside.bottom(), .w = all.w, .h = low });
    frame.finish(w, c.ImGui_GetMainViewport().?, all, .{ .lit = x.lit, .whole = x.maximized });
    x.watch();
    var i: usize = 0;
    while (i < x.picks.items.len) {
        const p = x.picks.items[i];
        if (p.draw(w, all)) i += 1 else {
            _ = x.picks.orderedRemove(i);
            p.leave();
        }
    }
    x.lock.lock();
    defer x.lock.unlock();
    for (x.holds.items) |p| p.drew(d);
}

fn drawBar(x: *Docked, w: *kit.Widgets, r: Rect) void {
    frame.banner(w, r, .{ .lit = x.lit });
    const in: Rect = .{ .x = r.x, .y = r.y + 2, .w = r.w, .h = r.h - 3 };
    w.mascot(.{ .x = in.x + 21, .y = in.y + 16 }, 30, .{ .look = .plain, .floats = false, .shadow = false });
    const all = [_]frame.Button{if (x.in_game) .this_game else .every_game} ++ bar_buttons;
    const hit, const buttons = frame.buttons(w, r, &all, x.maximized);
    const style = w.display(11, 1.2).in(w.theme.colors.text);
    const before = logo_w + @ceil(style.width(x.name)) + name_gap;
    w.p.textIn(style, .{ .x = in.x + logo_w, .y = in.y, .w = @max(@min(before, buttons - in.x) - logo_w, 1), .h = in.h }, .left, x.name);
    if (hit) |one| switch (one) {
        .minimize => {},
        .maximize => x.on.window.setMaximized(!x.maximized),
        .close => x.on.hide(),
        .every_game, .this_game => x.flip(),
    };
    x.grips.clearRetainingCapacity();
    const b = x.strips.get(.bar) orelse {
        x.grip(.{ .x = r.x, .y = r.y, .w = buttons - r.x, .h = r.h });
        return x.giveGrips();
    };
    b.run();
    b.view.show(w, .{ .x = in.x + before, .y = in.y, .w = @max(buttons - in.x - before, 1), .h = in.h });
    // Clicking it closes any open popup
    if (!c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) {
        var from = r.x;
        for (b.view.taken()) |one| {
            x.grip(.{ .x = from, .y = r.y, .w = @min(one.x, buttons) - from, .h = r.h });
            from = @max(from, one.right());
        }
        x.grip(.{ .x = from, .y = r.y, .w = buttons - from, .h = r.h });
    }
    x.giveGrips();
}

fn grip(x: *Docked, r: Rect) void {
    if (r.w >= 1) x.grips.append(x.a, frame.pixels(r)) catch {};
}

/// Told as they change.
fn giveGrips(x: *Docked) void {
    const now = x.grips.items;
    if (std.mem.eql(u8, std.mem.sliceAsBytes(now), std.mem.sliceAsBytes(x.gripped.items))) return;
    x.gripped.clearRetainingCapacity();
    x.gripped.appendSlice(x.a, now) catch return;
    x.on.window.setGrips(now);
}

/// That of panels' own window, and its edge.
fn outBar(ctx: *anyopaque, w: *kit.Widgets, o: *Dock.Out, r: Rect) void {
    const x = of(ctx);
    const on = x.on.windowOf(o.viewport);
    const maximized = on != null and on.?.isMaximized();
    const look: frame.Look = .{ .lit = if (on != null and on.?.isFocused()) 1 else 0, .whole = maximized };
    frame.banner(w, r, look);
    frame.finish(w, c.ImGui_GetWindowViewport().?, o.at, look);
    const hit, const buttons = frame.buttons(w, r, &bar_buttons, maximized);
    const title: Rect = .{ .x = r.x + 12, .y = r.y + 2, .w = @max(buttons - r.x - 20, 0), .h = r.h - 3 };
    w.p.textIn(w.strong(14).in(w.theme.colors.soft), title, .left, o.page().title);
    // It doesn't exist until its first frame is drawn
    const its = on orelse return;
    const free = [_]math.Rect{frame.pixels(.{ .x = 0, .y = 0, .w = buttons - r.x, .h = r.h })};
    its.setGrips(&free);
    if (hit) |one| switch (one) {
        .minimize => {},
        .maximize => its.setMaximized(!maximized),
        .close => x.closing = o.viewport,
        .every_game, .this_game => {},
    };
}

fn drawStatus(s: *Strip, w: *kit.Widgets, r: Rect) void {
    w.ground(r, w.theme.colors.side);
    w.p.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, w.theme.colors.line);
    const in: Rect = .{ .x = r.x + 12, .y = r.y + 1, .w = @max(r.w - 12 - corner, 1), .h = r.h - 1 };
    s.run();
    // In the middle
    s.view.padding.y = @max(@floor((in.h - s.view.height(w, in.w)) / 2), 0);
    s.view.show(w, in);
}

/// Includes its edge. 0 if it's empty.
fn bannerHeight(x: *Docked, w: *kit.Widgets, wide: f32) f32 {
    const s = x.strips.get(.banner) orelse return 0;
    s.run();
    const high = s.view.height(w, wide - 2);
    return if (high > 0) @ceil(high) + 2 else 0;
}

/// `ctx` is the mode's.
fn drawBanner(ctx: *anyopaque, w: *kit.Widgets, r: Rect) void {
    const m: *Mode = @ptrCast(@alignCast(ctx));
    const s = (m.of orelse return).strips.get(.banner) orelse return;
    w.ground(r, w.theme.colors.panel);
    w.p.outline(.rect(r), w.theme.colors.line, 1);
    s.view.show(w, r.inset(1));
}
