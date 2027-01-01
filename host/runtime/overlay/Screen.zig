//! Draws the bar, windows and toasts on each frame. On the render thread.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const usage = @import("lib_usage");
const Bar = @import("Bar.zig");
const Devices = @import("Devices.zig");
const HistoryKeys = @import("../history/Keys.zig");
const Input = @import("Input.zig");
const Overlay = @import("Overlay.zig");
const Router = @import("../input/Input.zig");
const PanelWindows = @import("PanelWindows.zig");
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

/// A dialog's up, which hides the bar.
modal: os.atomic.Value(bool) = .init(false),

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

/// For `look` and `game_mouse`.
lock: os.sync.Mutex = .{},

/// The player's settings.
look: W.OverlaySettings,

/// How they say the game uses the mouse.
game_mouse: W.GameMouseSaid,

/// Its scale, but not while something's dragged, like what sets it.
scale: f32,

/// The tiles on the bar, made each frame.
all: Tiles = .{},

/// When its last frame was, in nanoseconds, or 0 if there was nothing to draw.
last: u64 = 0,

/// Its trouble drawing has been logged.
complained: bool = false,

/// The bar or a dialog was up in the last frame.
was_up: bool = false,

/// Plugins' panels' tiles are this and their ids.
const panel_tiles = 1 << 31;

/// By order, then as they came, and those that are only there while they're open after the rest.
const Tiles = struct {
    all: std.ArrayList(kit.Bar.Tile) = .empty,
    orders: std.ArrayList(i64) = .empty,

    fn deinit(t: *Tiles, a: std.mem.Allocator) void {
        t.all.deinit(a);
        t.orders.deinit(a);
    }

    fn clear(t: *Tiles) void {
        t.all.clearRetainingCapacity();
        t.orders.clearRetainingCapacity();
    }

    fn put(t: *Tiles, a: std.mem.Allocator, tile: kit.Bar.Tile, order_: i32, while_open: bool) !void {
        const order = @as(i64, order_) + if (while_open) @as(i64, 1) << 32 else 0;
        try t.all.ensureUnusedCapacity(a, 1);
        try t.orders.ensureUnusedCapacity(a, 1);
        var i = t.orders.items.len;
        while (i > 0 and t.orders.items[i - 1] > order) i -= 1;
        t.all.insertAssumeCapacity(i, tile);
        t.orders.insertAssumeCapacity(i, order);
        t.all.items[i].group = if (while_open) 2 else @intFromBool(order > 0);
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
    o.all.deinit(o.a);
    o.arena.deinit();
    o.fonts.close(io);
    o.a.destroy(o);
}

fn begin(o: *Screen) !void {
    const api = o.api;
    o.viewports.start();
    try o.input.open(api, o.router(), &o.viewports, &o.windows, &o.picker);
    o.looks = api.settings().of(W.OverlaySettings).changed(.init(o, lookChanged));
    o.mice = api.settings().of(W.InputSettings).changed(.init(o, inputChanged));
    showButtons(api.settings().of(W.InputSettings).get());
    if (o.looks.table == null or o.mice.table == null) return error.Closing;
    o.keys = api.input().context(true);
    if (o.keys.table == null) return error.Closing;
    _ = try o.keys.bindKey(W.OverlaySettings, "bar", .{}, .init(o, pressed));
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
    if (o.modal.load(.monotonic)) return;
    if (e.what.get()) |what| if (what == .press) o.over.toggleBar();
}

// `W.Renderer`

pub fn attach(_: *Screen, _: W.Frame) void {}

pub fn resizing(o: *Screen) void {
    if (o.devices.game) |*on| on.letGo();
}

pub fn detach(o: *Screen) void {
    o.router().built = null;
    const on = if (o.devices.game) |*on| on else return;
    o.surface.release(&o.devices);
    on.deinit();
    o.devices.game = null;
}

pub fn drop(o: *Screen) void {
    o.router().built = null;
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
    const bar = &o.over.bar;
    const was = bar.shown.load(.monotonic);
    if (was == .none) o.over.panels.barClosed();
    o.over.panels.follow(&o.windows);
    o.over.panels.bringBar(&o.windows, bar, was);
    const hidden = o.over.hides.any();
    const opened = bar.shown.load(.monotonic) != .none and !hidden;
    const modal = !hidden and o.over.panels.anyOpen(.dialog);
    o.modal.store(modal, .monotonic);
    if ((opened or modal) and !o.was_up) o.router().raise();
    o.was_up = opened or modal;
    o.router().built = null;
    o.picker.step();
    o.history_keys.follow();
    // A closed window is freed after a few more frames
    const is_empty = hidden or (!opened and o.over.layers.isEmpty() and o.bar.base.isGone() and o.over.toasts.drawn.isEmpty() and !o.windows.anyStays() and o.peek == null and !o.over.panels.anyOpen(.strip) and !modal);
    if (is_empty and o.viewports.living == 0) {
        if (o.last == 0) return;
        o.last = 0;
        return o.input.rest();
    }
    var f = o.api.graphics().frame() orelse return;
    f.dpiScale *= o.scale;
    if (f.size.width == 0 or f.size.height == 0) return;
    o.draw(&f, opened) catch |err| {
        o.failed(err);
        // The mouse and keyboard aren't taken for what can't be seen
        o.input.rest();
        return;
    };
    o.complained = false;
}

fn failed(o: *Screen, err: anyerror) void {
    // A lost device is the game's to make again, and then we're told
    if (err != error.DeviceLost and !o.complained) log.err("can't draw over the game: {t}", .{err});
    o.complained = true;
}

fn router(o: *const Screen) *Router {
    return &o.over.place.?.lifetime.things.display.input;
}

/// The last frame, at another UI's turn. Under the render lock.
fn drawBuilt(ctx: *anyopaque) void {
    const o: *Screen = @ptrCast(@alignCast(ctx));
    const f = o.api.graphics().frame() orelse return;
    const device = f.device.get() orelse return;
    if (o.devices.game == null) return;
    const rendering = o.enter(.rendering);
    defer o.leave(.rendering, rendering);
    o.drawOn(device) catch |err| o.failed(err);
}

fn drawOn(o: *Screen, device: anytype) !void {
    try o.surface.drawUploaded(&o.devices, .{ .on = device, .waits = o.api.graphics().chain(0) orelse &.{} });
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
    const modal = o.modal.load(.monotonic);
    o.input.before(f, opened, modal, says);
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
    o.router().built = .{ .ctx = o, .draw = drawBuilt };
    const uploaded = s.upload(&o.devices);
    const drawn = if (uploaded) |_| (if (o.router().drawsNow()) o.drawOn(device) else {}) else |err| err;
    o.viewports.after();
    o.leave(.rendering, rendering);
    // Once nothing of theirs is held
    if (hit) |x| {
        if (x.tile >= panel_tiles) o.over.panels.press(&o.windows, x.tile - panel_tiles) else {
            o.over.bar.change(.window, .player);
            if (x.window) |id| o.over.bar.raise(x.tile, id) else o.over.bar.press(x.tile);
        }
    }
    return drawn;
}

fn enter(o: *const Screen, what: Scope) W.Entered {
    return o.scopes.get(what).enter();
}

fn leave(o: *const Screen, what: Scope, entered: W.Entered) void {
    o.scopes.get(what).leave(entered);
}

/// Returns what was pressed on the bar.
fn paint(o: *Screen, opened: bool) ?kit.Bar.Pressed {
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
    if (o.windows.draw(w, r, opened)) o.over.toggleBar();
    o.leave(.windows, windows);
    const bar = o.enter(.bar);
    const hit = o.paintBar(w, r, opened and !o.modal.load(.monotonic), look.place) catch null;
    o.leave(.bar, bar);
    o.drawStrips(w, r);
    const toasts = o.enter(.toasts);
    var room = r;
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

/// Clear of the bar.
fn drawStrips(o: *Screen, w: *kit.Widgets, all: Rect) void {
    const entered = o.enter(.windows);
    defer o.leave(.windows, entered);
    var r = all;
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

fn paintBar(o: *Screen, w: *kit.Widgets, r: Rect, opened: bool, place: Ui.BarPlace) !?kit.Bar.Pressed {
    const b = &o.over.bar;
    const panels = o.over.panels.all.items;
    // Their labels are the tiles' own
    b.lock.lock();
    defer b.lock.unlock();
    o.all.clear();
    for (b.tiles.items) |t| if (!t.tile.whileOpen or t.state.open) {
        var shown = shownAs(t);
        if (t.tool) |tool| if (try tool.withheld(w.scratch())) |found| {
            shown.why_off = found.why orelse continue;
        }
        try o.all.put(o.a, shown, t.tile.order, t.tile.whileOpen);
    }
    for (panels) |x| if (x.page) |page| if (!x.while_open or page.frame != null) try o.all.put(o.a, o.tileOf(x, page), x.order, x.while_open);
    return o.bar.draw(w, r, .{ .tiles = o.all.all.items, .show = opened, .place = place });
}

fn shownAs(t: *const Bar.Tile) kit.Bar.Tile {
    return .{ .id = t.id, .label = t.tile.label.slice(), .icon = t.drawnIcon(), .state = t.state, .windows = if (t.state.open) t.windows else &.{} };
}

fn tileOf(o: *const Screen, x: *PanelWindows.Window, page: *kit.Windows.Page) kit.Bar.Tile {
    const focused = o.windows.inUse(page);
    if (focused) x.notifies.store(false, .release);
    return .{ .id = panel_tiles + x.id, .label = page.title, .icon = page.of.icon, .picture = page.of.picture, .state = .{ .open = page.frame != null, .focused = focused, .attention = x.notifies.load(.acquire) } };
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
