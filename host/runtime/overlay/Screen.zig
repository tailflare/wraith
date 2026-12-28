//! Draws the bar, windows and toasts on each frame. On the render thread.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const usage = @import("lib_usage");
const Bar = @import("Bar.zig");
const DevBar = @import("DevBar.zig");
const Devices = @import("Devices.zig");
const HistoryKeys = @import("../history/Keys.zig");
const Input = @import("Input.zig");
const Overlay = @import("Overlay.zig");
const Picker = @import("../ui/Picker.zig");
const Viewports = @import("../ui/Viewports.zig");
const Themes = @import("shared_themes");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Rect = kit.paint.Rect;
const Vec2f = @import("lib_math").Vec2f;

const Screen = @This();

const log = std.log.scoped(.overlay);

/// For the system's fonts, read once.
const io = std.Io.Threaded.global_single_threaded.io();

/// What a frame of it is spent on.
const Scope = enum { windows, bar, toasts, rendering };

/// What it shows.
over: *Overlay,

a: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
api: W.Api,
scopes: std.EnumArray(Scope, W.Scope),
fonts: kit.fonts.System,
themes: Themes,
surface: kit.Surface,
windows: kit.Windows,
bar: kit.Bar,
dev_bar: DevBar,

/// The first time in a game.
peek: ?kit.Peek = null,

devices: Devices,
viewports: Viewports,
input: Input = .{},

/// For what picks keys in its windows.
picker: Picker,

// Inputs
keys: W.InputContext = .none,
history_keys: HistoryKeys,
frames: Skry.Owned = .none,
drawing: Skry.Owned = .none,
looks: Skry.Owned = .none,
mice: Skry.Owned = .none,

/// Includes the developer bar, or did when it closed, so what fills the screen doesn't jump.
with_developer: bool = false,

/// For `look` and `game_mouse`.
lock: os.sync.Mutex = .{},

/// The player's settings.
look: W.OverlaySettings,

/// How they say the game uses the mouse.
game_mouse: W.GameMouseSaid,

/// Its scale, but not while something's dragged, like what sets it.
scale: f32,

/// The tiles on the bar and the developer bar, made each frame.
all: Tiles = .{},
tools: Tiles = .{},

/// When its last frame was, in nanoseconds, or 0 if there was nothing to draw.
last: u64 = 0,

/// Its trouble drawing has been logged.
complained: bool = false,

/// Plugins' panels' tiles are this and their ids.
const panel_tiles = 1 << 31;

/// A bar's, by order, then as they came.
const Tiles = struct {
    all: std.ArrayList(kit.Bar.Tile) = .empty,
    orders: std.ArrayList(i32) = .empty,

    fn deinit(t: *Tiles, a: std.mem.Allocator) void {
        t.all.deinit(a);
        t.orders.deinit(a);
    }

    fn clear(t: *Tiles) void {
        t.all.clearRetainingCapacity();
        t.orders.clearRetainingCapacity();
    }

    fn put(t: *Tiles, a: std.mem.Allocator, tile: kit.Bar.Tile, order: i32) !void {
        try t.all.ensureUnusedCapacity(a, 1);
        try t.orders.ensureUnusedCapacity(a, 1);
        var i = t.orders.items.len;
        while (i > 0 and t.orders.items[i - 1] > order) i -= 1;
        t.all.insertAssumeCapacity(i, tile);
        t.orders.insertAssumeCapacity(i, order);
        t.all.items[i].group = @intFromBool(order > 0);
    }
};

/// Runs in a task of Wraith's own plugin entry, with its `api`. Don't move `over` after this.
pub fn open(over: *Overlay, api: W.Api) !*Screen {
    var making: Making = .{ .over = over, .api = api };
    api.tasks().blocking(.init(&making, Making.run));
    const o = try making.result;
    // From here it's the render thread's, which frees it
    o.drawing = api.graphics().render(.from(o));
    if (o.drawing.table == null) return error.Closing;
    o.begin() catch |err| {
        o.close();
        return err;
    };
    return o;
}

/// On a thread that may block, as it reads the system's fonts.
const Making = struct {
    over: *Overlay,
    api: W.Api,
    result: anyerror!*Screen = error.Failed,

    fn run(m: *Making) void {
        m.result = make(m.over, m.api);
    }
};

fn make(over: *Overlay, api: W.Api) !*Screen {
    const a = over.a;
    const drawing = (try usage.heap.find("", "overlay drawing")).allocator();
    const look = api.settings().of(W.OverlaySettings).get();
    const o = try a.create(Screen);
    o.* = .{
        .over = over,
        .a = a,
        .arena = .init(a),
        .api = api,
        .scopes = undefined,
        .fonts = .open(io),
        .themes = undefined,
        .surface = undefined,
        .windows = .init(a),
        .bar = .init(a),
        .dev_bar = .{ .a = a, .api = api, .pages = &o.windows, .viewports = &o.viewports },
        .picker = .{ .input = api.input() },
        .history_keys = .{ .api = api },
        .look = look,
        .game_mouse = api.settings().of(W.InputSettings).get().gameMouse,
        .scale = look.scale,
        .devices = .{ .a = drawing },
        .viewports = .{ .a = a, .windows = api.windows(), .surface = &o.surface, .owner = .{
            .ctx = o,
            .create = createWindow,
            .apart = true,
            .drawing = drawingOurs,
            .failed = closeOurs,
            .places = .{ .ctx = o, .rebase = rebase, .moved = moved, .close = closeIn },
        } },
    };
    errdefer o.free();
    for (std.enums.values(Scope)) |x| o.scopes.set(x, api.scope(@tagName(x)));
    o.themes = try .read(o.arena.allocator());
    o.surface = try .init(drawing, .{ .system = &o.fonts, .theme = o.themes.of(look.theme.get() orelse api.theme()).*, .clipboard = @import("../ui/clipboard.zig").of(&o.api) });
    o.surface.ui.chords = o.picker.chords();
    over.opacity.store(opacityIn(look), .monotonic);
    return o;
}

/// All but its surface.
fn free(o: *Screen) void {
    o.windows.deinit();
    o.bar.deinit();
    o.dev_bar.deinit();
    o.all.deinit(o.a);
    o.tools.deinit(o.a);
    o.arena.deinit();
    o.fonts.close(io);
    o.a.destroy(o);
}

fn begin(o: *Screen) !void {
    const api = o.api;
    o.viewports.start();
    try o.input.open(api, &o.viewports, &o.windows, &o.picker);
    o.looks = api.settings().of(W.OverlaySettings).changed(.init(o, lookChanged));
    o.mice = api.settings().of(W.InputSettings).changed(.init(o, inputChanged));
    showButtons(api.settings().of(W.InputSettings).get());
    if (o.looks.table == null or o.mice.table == null) return error.Closing;
    o.keys = api.input().context(true);
    if (o.keys.table == null) return error.Closing;
    _ = try o.keys.bindKey(W.OverlaySettings, "bar", .{}, .init(o, pressed));
    _ = try o.keys.bindKey(W.OverlaySettings, "developerBar", .{ .inTools = false }, .init(o, developerPressed));
    o.keys.enable(true);
    try o.history_keys.start();
    const title = "Wraith is attached";
    const look = api.settings().of(W.OverlaySettings).get();
    const opens = look.bar.slice();
    const text = if (opens.len > 0) try std.fmt.allocPrint(o.arena.allocator(), "Press {s} to open it.", .{api.input().chordMark(opens[0])}) else "No key is set to open the bar.";
    const greeted = api.settings().of(W.Greeted);
    if (greeted.get().attached) {
        _ = api.toasts().push(.{ .kind = .success, .title = .from(title), .text = .from(text), .marked = true, .mascot = true });
    } else {
        o.peek = .{ .title = title, .text = text, .is_left = look.toasts == .bottomLeft or look.toasts == .topLeft };
        greeted.set(.{ .attached = true });
    }
    o.frames = api.phases().on(W.DrawUi, .init(o, frame));
    if (o.frames.table == null) return error.Closing;
}

fn opacityIn(look: W.OverlaySettings) f32 {
    return std.math.clamp(look.opacity, 0, 1);
}

fn lookChanged(o: *Screen, look: W.OverlaySettings) void {
    o.over.opacity.store(opacityIn(look), .monotonic);
    o.lock.lock();
    defer o.lock.unlock();
    o.look = look;
}

fn showButtons(set: W.InputSettings) void {
    kit.prompts.show(switch (set.controllerButtons) {
        .playStation => .playstation,
        else => .xbox,
    });
}

fn inputChanged(o: *Screen, to: W.InputSettings) void {
    o.lock.lock();
    defer o.lock.unlock();
    o.game_mouse = to.gameMouse;
    showButtons(to);
}

/// In a task. Its end is `drop`, between frames.
pub fn close(o: *Screen) void {
    o.looks.drop();
    o.mice.drop();
    o.drawing.drop();
}

fn pressed(o: *Screen, e: W.InputEvent) void {
    if (e.what.get()) |what| if (what == .press) o.over.toggleBar();
}

fn developerPressed(o: *Screen, e: W.InputEvent) void {
    if (e.what.get()) |what| if (what == .press) o.over.toggleDeveloperBar();
}

// `W.Renderer`

pub fn attach(_: *Screen, _: W.Frame) void {}

pub fn resizing(o: *Screen) void {
    if (o.devices.game) |*on| on.letGo();
}

pub fn detach(o: *Screen) void {
    const on = if (o.devices.game) |*on| on else return;
    o.surface.release(&o.devices);
    on.deinit();
    o.devices.game = null;
}

pub fn drop(o: *Screen) void {
    inline for (.{ o.frames, o.keys }) |held| held.drop();
    o.history_keys.stop();
    o.input.close();
    o.viewports.stop();
    o.windows.screens = &.{};
    o.devices.closeOurs();
    o.surface.deinit();
    o.free();
}

// Its frames

/// In `Phase.ui`.
fn frame(o: *Screen) void {
    const now = o.over.bar.shown.load(.monotonic);
    const hidden = o.over.hides.any();
    const opened = now != .none and !hidden;
    o.over.panels.follow(&o.windows);
    if (opened) o.with_developer = now == .both;
    o.picker.step();
    o.history_keys.follow();
    // A closed window is freed after a few more frames
    const is_empty = hidden or (!opened and o.over.layers.isEmpty() and o.bar.base.isGone() and o.dev_bar.bar.base.isGone() and o.over.toasts.drawn.isEmpty() and !o.windows.anyStays() and o.peek == null and !o.over.panels.anyOpen(.strip) and !o.over.panels.anyOpen(.dialog));
    if (is_empty and o.viewports.living == 0) {
        if (o.last == 0) return;
        o.last = 0;
        return o.input.rest();
    }
    var f = o.api.graphics().frame() orelse return;
    f.dpiScale *= o.scale;
    if (f.size.width == 0 or f.size.height == 0) return;
    o.draw(&f, opened) catch |err| {
        // A lost device is the game's to make again, and then we're told
        if (err != error.DeviceLost and !o.complained) log.err("can't draw over the game: {t}", .{err});
        o.complained = true;
        // The mouse and keyboard aren't taken for what can't be seen
        o.input.rest();
        return;
    };
    o.complained = false;
}

fn draw(o: *Screen, f: *const W.Frame, opened: bool) !void {
    const device = f.device.get() orelse return error.UnknownGraphics;
    if (o.devices.game == null) o.devices.game = try .init(o.devices.a, device);
    const now = os.time.nanos();
    const step: f32 = if (o.last == 0) 1.0 / 60.0 else @as(f32, @floatFromInt(now -| o.last)) / std.time.ns_per_s;
    o.last = now;
    const says = says: {
        o.lock.lock();
        defer o.lock.unlock();
        break :says o.game_mouse;
    };
    o.input.before(f, opened, !o.over.hides.any() and o.over.panels.anyOpen(.dialog), says);
    const s = &o.surface;
    s.begin(f.size.width, f.size.height, f.dpiScale, step);
    if (o.input.lost) {
        o.input.lost = false;
        c.ImGui_SetWindowFocusStr(null);
        o.windows.used = null;
    }
    const hit = o.paint(opened);
    s.end();
    o.input.after();

    s.output = switch (f.colorSpace) {
        .scrgb => .scRgb,
        .hdr10 => .hdr10,
        else => .srgb,
    };
    s.white = f.sdrWhite;
    const rendering = o.enter(.rendering);
    const drawn = s.draw(&o.devices, .{ .on = device, .waits = o.api.graphics().chain(0) orelse &.{} });
    o.viewports.after();
    o.leave(.rendering, rendering);
    // Once nothing of theirs is held
    if (hit) |what| switch (what) {
        .tile => |id| if (id >= panel_tiles) {
            if (o.over.panels.find(id - panel_tiles)) |page| o.windows.toggle(page) catch {};
        } else o.over.bar.press(id),
        .window => |x| o.dev_bar.act(x.target, x.what),
    };
    return drawn;
}

fn enter(o: *const Screen, what: Scope) W.Entered {
    return o.scopes.get(what).enter();
}

fn leave(o: *const Screen, what: Scope, entered: W.Entered) void {
    o.scopes.get(what).leave(entered);
}

/// Returns what was pressed on either bar.
fn paint(o: *Screen, opened: bool) ?DevBar.Pressed {
    const w = &o.surface.ui;
    const look = o.looksNow();
    w.theme = o.themes.of(look.theme.get() orelse o.api.theme()).*;
    const size = o.surface.io.DisplaySize;
    const r: Rect = .{ .x = 0, .y = 0, .w = size.x, .h = size.y };
    // Drawings without their own window, which the mouse goes through
    c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(size, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
    _ = c.ImGui_Begin("Back", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoBringToFrontOnFocus | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoInputs);
    w.begin();
    const hidden = o.over.hides.any();
    if (!hidden) {
        o.paintOver(w, r, .under);
        const dialogs = o.enter(.windows);
        o.over.panels.drawDialogs(w);
        o.leave(.windows, dialogs);
    }
    c.ImGui_End();
    // Windows outside the game close when they aren't drawn
    if (hidden) return null;
    o.windows.opacity = o.over.opacity.load(.monotonic);
    const windows = o.enter(.windows);
    const rest = if (o.with_developer) o.dev_bar.bar.rest(r, look.developer) else r;
    if (o.windows.draw(w, rest, opened)) o.over.toggleBar();
    o.leave(.windows, windows);
    const bar = o.enter(.bar);
    const hit = o.paintBars(w, r, rest, opened, &look) catch null;
    o.leave(.bar, bar);
    o.drawStrips(w, r, rest);
    const toasts = o.enter(.toasts);
    var room = if (o.dev_bar.bar.base.rect == null) r else rest;
    if (o.peek) |*p| {
        // They've found it
        if (opened) p.leave();
        p.draw(w, room);
        if (look.toasts == if (p.is_left) Ui.ToastPlace.bottomLeft else .bottomRight) room.h -= kit.Peek.high;
        if (p.isGone()) o.peek = null;
    }
    o.over.toasts.drawn.draw(w, room, look.toasts, o.bar.base.rect);
    o.leave(.toasts, toasts);
    o.paintOver(w, r, .over);
    // Before it's clicked, so the game isn't told
    const grabs = &w.canvases.grabs;
    if (grabs.hovered != null or grabs.held != null) c.ImGui_SetNextFrameWantCaptureMouse(true);
    return hit;
}

/// Clear of both bars.
fn drawStrips(o: *Screen, w: *kit.Widgets, all: Rect, rest: Rect) void {
    const entered = o.enter(.windows);
    defer o.leave(.windows, entered);
    var r = if (o.dev_bar.bar.base.rect == null) all else rest;
    if (o.bar.base.rect) |b| {
        const is_flat = b.w > b.h;
        if (is_flat and b.y < r.y + r.h / 2) {
            r.h = r.bottom() - b.bottom();
            r.y = b.bottom();
        } else if (is_flat) r.h = b.y - r.y;
    }
    o.over.panels.drawStrips(w, r, o.input.on);
}

/// Draws plugins' overlays over the whole game. They get the mouse where none of our windows are.
fn paintOver(o: *Screen, w: *kit.Widgets, r: Rect, layer: W.OverlayLayer) void {
    const ids = o.over.layers.in(w.scratch(), layer) catch return;
    if (ids.len == 0) return;
    const was = w.p;
    defer w.p = was;
    if (layer == .over) w.p = w.painter(c.ImGui_GetForegroundDrawListEx(c.ImGui_GetMainViewport()).?);
    const mouse = o.input.on and !c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AnyWindow | c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem);
    for (ids) |id| {
        c.ImGui_PushIDInt(@bitCast(id));
        defer c.ImGui_PopID();
        var canvas = w.canvas("over", r, .{ .within = mouse });
        defer canvas.close();
        o.over.layers.draw(id, canvas.draw(), .{ .x = r.w, .y = r.h });
    }
}

fn looksNow(o: *Screen) W.OverlaySettings {
    o.lock.lock();
    defer o.lock.unlock();
    if (!o.input.viewports.holds()) o.scale = std.math.clamp(o.look.scale, 0.5, 4);
    return o.look;
}

/// The developer's along an edge of `r`, and the other in the `rest` of it.
fn paintBars(o: *Screen, w: *kit.Widgets, r: Rect, rest: Rect, opened: bool, look: *const W.OverlaySettings) !?DevBar.Pressed {
    const b = &o.over.bar;
    const panels = o.over.panels.all.items;
    // Their labels are the tiles' own
    b.lock.lock();
    defer b.lock.unlock();
    o.all.clear();
    o.tools.clear();
    for (b.tiles.items) |t| try (if (t.tile.developer) &o.tools else &o.all).put(o.a, shownAs(t), t.tile.order);
    for (panels) |x| if (x.page) |page| if (x.tile) try (if (x.developer) &o.tools else &o.all).put(o.a, o.tileOf(panel_tiles + x.id, page), x.order);
    const hit = try o.dev_bar.draw(w, r, o.tools.all.items, b, look.developer, opened and o.with_developer);
    const id = o.bar.draw(w, rest, .{ .tiles = o.all.all.items, .show = opened, .place = look.place }) orelse return hit;
    return .{ .tile = id };
}

fn shownAs(t: *const Bar.Tile) kit.Bar.Tile {
    return .{ .id = t.id, .label = t.tile.label.slice(), .icon = t.drawnIcon(), .state = t.state };
}

fn tileOf(o: *const Screen, id: u32, page: *kit.Windows.Page) kit.Bar.Tile {
    return .{ .id = id, .label = page.title, .icon = page.of.icon, .state = .{ .open = page.frame != null, .focused = o.windows.inUse(page) } };
}

// Its windows off the game, for `viewports`

fn of(ctx: *anyopaque) *Screen {
    return @ptrCast(@alignCast(ctx));
}

fn createWindow(ctx: *anyopaque, shape: W.WindowShape) W.Window {
    return of(ctx).api.windows().create(shape);
}

fn drawingOurs(ctx: *anyopaque) !Viewports.Drawing {
    const o = of(ctx);
    const ours = try o.devices.open(&o.surface);
    return .{ .device = ours.device, .drawer = &ours.drawer, .names = &ours.names };
}

fn closeOurs(ctx: *anyopaque) void {
    of(ctx).devices.closeOurs();
}

fn rebase(ctx: *anyopaque, times: Vec2f, by: Vec2f) void {
    of(ctx).windows.rebase(times, by);
}

fn moved(ctx: *anyopaque, viewport: c.ImGuiID, r: Rect) void {
    of(ctx).windows.moved(viewport, r);
}

fn closeIn(ctx: *anyopaque, viewport: c.ImGuiID) void {
    of(ctx).windows.closeIn(viewport);
}
