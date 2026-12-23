//! A `Wraith.Tool`: a window with docked panels. Any thread can call it, and changes apply on its own thread before the next frame.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const c = @import("lib_imgui").c;
const kit = @import("lib_ui");
const resources = @import("shared_resources");
const Themes = @import("shared_themes");
const Tool = @import("Tool.zig");
const wraith = @import("wraith");
const Image = @import("lib_gpu").Image;
const Things = @import("../Things.zig");
const DockPanel = @import("DockPanel.zig");
const Mode = @import("DockMode.zig");
const Build = @import("Panels.zig").Build;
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

const status_h = 23;

/// Clear of the window's cut corner.
const corner = 36;

/// Before its title bar's first thing.
const logo_w = 39;

const name_gap = 10;
const bar_buttons = [_]frame.Button{ .maximize, .close };

thing: Things.Thing,
a: std.mem.Allocator,
tool: *Tool = undefined,
tile: W.Tile = .none,
themes: Themes,
arena: std.heap.ArenaAllocator,
logo: *Image,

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
opacity: f32 = 1,

// Its thread's

framed: Things.Callback(Frame),

/// What its plugin's told last.
seen: bool = false,

/// The requests being handled.
doing: std.ArrayList(Ask) = .empty,

/// The panels that aren't documents.
pages: std.ArrayList(*Dock.Page) = .empty,

modes: std.ArrayList(*Mode) = .empty,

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
            .mode, .put_back => {},
        }
    }
};

/// Null, with `framed` dropped, if Windows won't or its plugin's unloading.
pub fn create(things: *Things, options: W.ToolOptions, framed: Frame) ?*Docked {
    return tryCreate(things, options, framed) catch |err| {
        if (err != error.Closing) log.warn("can't open {s}'s tool: {t}", .{ things.id, err });
        return null;
    };
}

fn tryCreate(things: *Things, options: W.ToolOptions, framed: Frame) !*Docked {
    const a = things.display.overlay.a;
    const x = make: {
        errdefer framed.drop();
        if (things.api.table == null) return error.Closing;
        const x = try a.create(Docked);
        errdefer a.destroy(x);
        // Drawn at twice the size, for places that scale it up
        const logo: *Image = try .read(a, resources.logo_png, .{ .width = 48, .height = 48 });
        errdefer logo.release();
        // References for its holder, itself until it ends, and its window
        x.* = .{ .thing = .{ .things = things, .end = ends, .destroy = destroy, .refs = .init(3) }, .a = a, .themes = undefined, .arena = .init(a), .logo = logo, .framed = undefined, .plain = undefined };
        errdefer x.arena.deinit();
        x.themes = try .read(x.arena.allocator());
        x.name = try x.arena.allocator().dupe(u8, options.title.slice());
        x.plain = .init(a, things);
        try things.addProviding(&x.thing, .{ .kind = .tool, .name = options.key.slice() });
        break :make x;
    };
    x.framed = .init(things, framed);
    things.begin();
    const api = things.api;
    x.thing.ref();
    x.tile = api.bar().add(.{ .label = options.title, .icon = options.icon, .order = options.order, .developer = options.developer }, .owned(x, pressed, unref));
    // It ends with this, on an error too
    const tool = Tool.open(a, things, .{
        .window = options,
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

pub fn ofThing(t: *Things.Thing) *Docked {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn unref(x: *Docked) void {
    x.thing.unref();
}

/// What tells one from a plugin's other things.
pub fn ends(t: *Things.Thing) void {
    const x = ofThing(t);
    const ready, const tile = was: {
        x.lock.lock();
        defer x.lock.unlock();
        x.over = true;
        defer x.ready = false;
        defer x.tile = .none;
        break :was .{ x.ready, x.tile };
    };
    if (tile.table != null) tile.drop();
    if (ready) x.tool.close();
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const x = ofThing(t);
    x.logo.release();
    x.arena.deinit();
    x.a.destroy(x);
}

/// Its window's gone, or never was: nothing of its plugin's is called any more.
fn ended(ctx: *anyopaque) void {
    const x = of(ctx);
    const things = x.thing.things;
    things.display.windows.front.say(x, false);
    x.lock.lock();
    x.over = true;
    std.mem.swap(std.ArrayList(Ask), &x.asks, &x.doing);
    var had = x.holds;
    x.holds = .empty;
    x.lock.unlock();
    for (x.doing.items) |one| one.forget(x);
    x.doing.deinit(x.a);
    x.asks.deinit(x.a);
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

/// Its tile.
fn pressed(x: *Docked) void {
    x.focus();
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
    return .from(DockPanel.create(x, options, build) orelse return .none);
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
    kit.Panel.addCommands(menu, .{ .ctx = x, .func = commandsOfUsed }, .none);
}

pub fn setLook(x: *Docked, theme: ?W.Theme, opacity: f32) void {
    x.lock.lock();
    defer x.lock.unlock();
    x.theme = theme;
    x.opacity = std.math.clamp(opacity, 0, 1);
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
    kit.Panel.addCommands(menu, .{ .ctx = x, .func = commandsOfPanels }, .none);
}

fn commandsOfPanels(ctx: *anyopaque, m: *kit.Menu) void {
    const x = of(ctx);
    const its = x.current();
    const d = &its.dock;
    var picked: ?*Dock.Page = null;
    for ([_]bool{ true, false }) |here| {
        for (x.pages.items) |p| {
            const is_open = d.find(p) != null;
            if ((is_open or its.has(p.id)) != here) continue;
            if (m.command(.{ .label = p.title, .on = is_open })) picked = p;
        }
        m.line();
    }
    const p: *DockPanel = DockPanel.ofPage(picked orelse return);
    if (d.find(&p.page) != null) p.setOpen(false) else p.focus();
}

/// Handles requests since the last frame.
fn follow(x: *Docked) void {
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
            p.placed = true;
            x.pages.append(x.a, &p.page) catch {
                p.placed = false;
                continue;
            };
            p.next = null;
            var last = &fresh;
            while (last.*) |one| last = &one.next;
            last.* = p;
        }
    }
    while (gone) |p| {
        gone = p.next;
        x.hide(&p.page);
        if (std.mem.findScalar(*Dock.Page, x.pages.items, &p.page)) |i| _ = x.pages.orderedRemove(i);
        p.letGo();
    }
    for (x.doing.items) |one| if (one == .add_mode) x.take(one.add_mode);
    while (fresh) |p| {
        fresh = p.next;
        if (x.modes.items.len == 0) x.plain.dock.open(&p.page) catch {};
        for (x.modes.items) |m| m.dock.add(&p.page) catch {};
    }
    for (x.doing.items) |one| x.do(one);
    x.doing.clearRetainingCapacity();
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
    try m.put(x.pages.items);
    if (x.modes.items.len == 0) {
        if (m.dock.documents != null) try x.plain.dock.giveDocuments(&m.dock);
        x.plain.dock.deinit();
        x.plain.dock = .init(x.a);
    }
    x.modes.appendAssumeCapacity(m);
}

fn do(x: *Docked, one: Ask) void {
    switch (one) {
        .add_mode => return,
        .mode => |to| return x.enterMode(to),
        .put_back => return x.arrange() catch log.err("Out of memory to reset a tool's layout", .{}),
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
    }
    one.forget(x);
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
    if (size.x > 0 and size.y > 0 and d.find(page) == null and !x.current().has(page.id)) {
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

fn arrange(x: *Docked) !void {
    const m = x.current();
    if (m.dock.documents == null) for (x.modes.items) |other| if (other.dock.documents != null) {
        try m.dock.giveDocuments(&other.dock);
        break;
    };
    try m.put(x.pages.items);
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

fn changedState(ctx: *anyopaque, state: Ui.TileState) void {
    const x = of(ctx);
    {
        // Its thread runs on for a moment after it ends, which drops the tile
        x.lock.lock();
        defer x.lock.unlock();
        if (x.tile.table != null) x.tile.setState(state);
    }
    x.thing.things.display.windows.front.say(x, state.open and state.focused);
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
    x.follow();
    x.tell(true);
    x.follow();
    x.maximized = tool.window.isMaximized();
    {
        x.lock.lock();
        defer x.lock.unlock();
        tool.shown.?.opacity = x.opacity;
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
    d.draw(w, inside.inset(Dock.gap));
    if (x.closing != 0) d.closeIn(x.closing);
    x.closing = 0;
    const asks = x.picks.items.len > 0;
    if (x.strips.get(.bar)) |b| if (!asks) b.view.hear(w);
    if (!asks) if (d.used) |p| if (p.document != null and !c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup) and x.closesTab(w)) d.close(p);
    x.drawBar(w, .{ .x = 0, .y = 0, .w = all.w, .h = frame.high });
    if (x.strips.get(.status)) |one| drawStatus(one, w, .{ .x = 0, .y = inside.bottom(), .w = all.w, .h = low });
    frame.finish(w, c.ImGui_GetMainViewport().?, all, .{ .lit = x.lit, .whole = x.maximized });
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
    const logo: Rect = .{ .x = in.x + 9, .y = in.y + 4, .w = 24, .h = 24 };
    w.picture(w.p, .{ .image = x.logo }, kit.paint.Shape.rect(logo).slice(), logo, 0xFFFFFFFF, false);
    const hit, const buttons = frame.buttons(w, r, &bar_buttons, x.maximized);
    const style = w.display(11, 1.2).in(w.theme.colors.text);
    const before = logo_w + @ceil(style.width(x.name)) + name_gap;
    w.p.textIn(style, .{ .x = in.x + logo_w, .y = in.y, .w = @max(@min(before, buttons - in.x) - logo_w, 1), .h = in.h }, .left, x.name);
    if (hit) |one| switch (one) {
        .minimize => {},
        .maximize => x.on.window.setMaximized(!x.maximized),
        .close => x.on.hide(),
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
