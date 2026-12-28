//! ImGui viewports: windows for panels dragged out of the main one, each a `W.Window`. Positions are from the main window's top left. On its own thread.

const std = @import("std");
const d3d11 = @import("lib_gpu").d3d11.drawing;
const imgui = @import("lib_imgui");
const kit = @import("lib_ui");
const math = @import("lib_math");
const os = @import("lib_os");
const usage = @import("lib_usage");
const W = @import("wraith").Wraith;
const c = imgui.c;
const Rect = kit.paint.Rect;
const Vec2f = math.Vec2f;

const Viewports = @This();

const log = std.log.scoped(.viewports);

const backend = c.ImGuiBackendFlags_PlatformHasViewports | c.ImGuiBackendFlags_RendererHasViewports | c.ImGuiBackendFlags_HasMouseHoveredViewport | c.ImGuiBackendFlags_HasParentViewport;

/// Whose the surface is.
pub const Owner = struct {
    ctx: *anyopaque,

    /// Creates a hidden window.
    create: *const fn (ctx: *anyopaque, shape: W.WindowShape) W.Window,

    /// The current drawing device. `error.DeviceLost` while it's being remade.
    drawing: *const fn (ctx: *anyopaque) anyerror!Drawing,

    /// Drawing failed, and nothing here uses the device after.
    failed: *const fn (ctx: *anyopaque) void,

    places: ?Places,

    /// Presents on a thread apart, so the game never waits for a display. Its device needs `Device.share`.
    apart: bool = false,
};

/// Whoever says where the windows in them are.
pub const Places = struct {
    ctx: *anyopaque,

    /// The main window moved or changed scale. Old positions are multiplied by `times` and moved by `by`.
    rebase: *const fn (ctx: *anyopaque, times: Vec2f, by: Vec2f) void,

    /// The player or the system put one there.
    moved: *const fn (ctx: *anyopaque, viewport: c.ImGuiID, r: Rect) void,

    /// The player closes one, which is up to this.
    close: *const fn (ctx: *anyopaque, viewport: c.ImGuiID) void,
};

pub const Drawing = struct {
    device: d3d11.On,
    drawer: *d3d11.Drawer,

    /// Maps its textures to `Surface.draw`'s, if those are from another device.
    names: ?*const kit.Surface.Names = null,
};

/// The window the surface is on, as of a frame.
pub const Main = struct {
    handle: usize,

    /// Screen pixels per ImGui unit. `one` is for our own windows.
    each: Vec2f,

    one: f32,

    /// There can be others.
    on: bool = true,
};

/// A viewport's ImGui `PlatformUserData`. The main window has none.
pub fn cursorOf(cursor: c.ImGuiMouseCursor) W.CursorShape {
    return switch (cursor) {
        c.ImGuiMouseCursor_None => .none,
        c.ImGuiMouseCursor_TextInput => .text,
        c.ImGuiMouseCursor_ResizeAll => .resizeAll,
        c.ImGuiMouseCursor_ResizeNS => .resizeNs,
        c.ImGuiMouseCursor_ResizeEW => .resizeEw,
        c.ImGuiMouseCursor_ResizeNESW => .resizeNesw,
        c.ImGuiMouseCursor_ResizeNWSE => .resizeNwse,
        c.ImGuiMouseCursor_Hand => .hand,
        c.ImGuiMouseCursor_Wait => .wait,
        c.ImGuiMouseCursor_Progress => .progress,
        c.ImGuiMouseCursor_NotAllowed => .notAllowed,
        else => .arrow,
    };
}

const Data = struct {
    window: W.Window,

    /// As last set, or moved by the player.
    shape: W.WindowShape,

    screen: ?d3d11.Screen = null,

    /// Shown after its first frame, with `showWindow`'s settings.
    appearing: ?struct { activate: bool } = null,

    /// A frame's been presented. Set by the presenter, read while it's idle.
    presented: bool = false,

    /// The text box state last sent to it.
    typing: W.TextBox = .none,
};

a: std.mem.Allocator,
windows: W.Windows,
surface: *kit.Surface,
owner: Owner,

main: Main = .{ .handle = 0, .each = .{ .x = 1, .y = 1 }, .one = 1 },

/// Its top left on the screen.
origin: math.Point = .{ .x = 0, .y = 0 },

/// There's been a frame to know them from.
placed: bool = false,

/// Extra windows are supported and can be drawn.
on: bool = false,

broken: bool = false,

/// Timing for drawing its windows, found as first used.
drawing: ?*usage.timing.Record = null,

presenter: Presenter = .{},

/// How many extra windows exist.
living: u32 = 0,

/// The monitors, less their taskbars.
screens: std.ArrayList(kit.Windows.Screen) = .empty,

/// Buttons ImGui holds that were seen really down, by bit.
seen: u5 = 0,

/// One of our windows had the mouse since the last frame.
heard: bool = false,

/// Don't move it after this, as ImGui's callbacks point at it.
pub fn start(v: *Viewports) void {
    c.ImGui_SetCurrentContext(v.surface.context);
    const io = v.surface.io;
    io.BackendPlatformUserData = v;
    io.BackendFlags |= backend;
    const p = c.ImGui_GetPlatformIO();
    p.*.Platform_CreateWindow = createWindow;
    p.*.Platform_DestroyWindow = destroyWindow;
    p.*.Platform_ShowWindow = showWindow;
    p.*.Platform_SetWindowPos = setWindowPos;
    c.ImGuiPlatformIO_SetPlatform_GetWindowPos(getWindowPos);
    p.*.Platform_SetWindowSize = setWindowSize;
    c.ImGuiPlatformIO_SetPlatform_GetWindowSize(getWindowSize);
    p.*.Platform_SetWindowFocus = setWindowFocus;
    p.*.Platform_GetWindowFocus = getWindowFocus;
    p.*.Platform_GetWindowMinimized = getWindowMinimized;
    p.*.Platform_SetWindowTitle = setWindowTitle;
    p.*.Platform_SetWindowAlpha = setWindowAlpha;
    p.*.Platform_UpdateWindow = updateWindow;
}

/// Its windows go, before its surface does.
pub fn stop(v: *Viewports) void {
    c.ImGui_SetCurrentContext(v.surface.context);
    c.ImGui_DestroyPlatformWindows();
    v.presenter.stop(v.a);
    // The bindings' data for these is freed too
    c.ImGuiPlatformIO_SetPlatform_GetWindowPos(null);
    c.ImGuiPlatformIO_SetPlatform_GetWindowSize(null);
    const io = v.surface.io;
    io.BackendPlatformUserData = null;
    io.BackendFlags &= ~@as(c.ImGuiBackendFlags, backend);
    io.ConfigFlags &= ~@as(c.ImGuiConfigFlags, c.ImGuiConfigFlags_ViewportsEnable);
    v.screens.deinit(v.a);
    v.screens = .empty;
}

/// ImGui's callbacks have nothing else to find it by.
fn current() *Viewports {
    return @ptrCast(@alignCast(c.ImGui_GetIO().*.BackendPlatformUserData.?));
}

// Each frame

/// Before `Surface.begin`.
pub fn before(v: *Viewports, now: Main) void {
    c.ImGui_SetCurrentContext(v.surface.context);
    v.place(now);
    v.on = now.on and !v.broken;
    const io = v.surface.io;
    if (v.on) io.ConfigFlags |= c.ImGuiConfigFlags_ViewportsEnable else io.ConfigFlags &= ~@as(c.ImGuiConfigFlags, c.ImGuiConfigFlags_ViewportsEnable);
    const main = c.ImGui_GetMainViewport();
    main.*.PlatformHandle = @ptrFromInt(now.handle);
    main.*.PlatformHandleRaw = @ptrFromInt(now.handle);
    v.monitors() catch {
        v.screens.clearRetainingCapacity();
    };
    // Ask what's under the cursor, as the game's window can't say while it has the mouse captured
    if (!v.heard) c.ImGuiIO_AddMouseViewportEvent(io, viewportOf(v.windows.underCursor()));
    v.heard = false;
    if (v.on) v.follow();
    v.takeChanges();
}

/// Others stay where they are as the main window moves.
fn place(v: *Viewports, now: Main) void {
    const r = v.windows.clientRect(now.handle);
    // Minimized, so it's nowhere
    if (r.width == 0 or r.height == 0) return;
    const origin: math.Point = .{ .x = r.x, .y = r.y };
    const was = v.main.each;
    const from = v.origin;
    const each = now.each;
    const placed = v.placed;
    v.origin = origin;
    v.main = now;
    v.placed = true;
    if (!placed or (std.meta.eql(origin, from) and std.meta.eql(each, was))) return;
    const of = v.owner.places orelse return;
    of.rebase(of.ctx, .{ .x = was.x / each.x, .y = was.y / each.y }, .{
        .x = @as(f32, @floatFromInt(from.x - origin.x)) / each.x,
        .y = @as(f32, @floatFromInt(from.y - origin.y)) / each.y,
    });
}

/// Handles what the player did to our windows.
fn takeChanges(v: *Viewports) void {
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| {
        const d = dataOf(vp) orelse continue;
        const changes = d.window.changes();
        const moved = (changes.moved or changes.resized) and !d.window.isMinimized();
        if (moved) d.shape.rect = d.window.rect();
        const of = v.owner.places orelse continue;
        if (changes.close) of.close(of.ctx, vp.*.ID);
        if (moved) of.moved(of.ctx, vp.*.ID, v.unitsOf(d.shape.rect, v.main.one));
    }
}

/// Tracks the cursor while a button is held outside our windows, and fixes missed releases. Ignores fake presses from tests.
fn follow(v: *Viewports) void {
    const io = v.surface.io;
    if (!v.holds()) {
        v.seen = 0;
        return;
    }
    const m = v.windows.mouse();
    var following = false;
    for ([_]bool{ m.buttons.left, m.buttons.right, m.buttons.middle, m.buttons.x1, m.buttons.x2 }, 0..) |down, i| {
        const bit = @as(u5, 1) << @intCast(i);
        if (!io.MouseDown[i]) {
            v.seen &= ~bit;
        } else if (down) {
            v.seen |= bit;
            following = true;
        } else if (v.seen & bit != 0) {
            v.seen &= ~bit;
            c.ImGuiIO_AddMouseButtonEvent(io, @intCast(i), false);
        }
    }
    if (following) v.mouseAt(m.at);
}

/// ImGui has a button down.
pub fn holds(v: *const Viewports) bool {
    return for (v.surface.io.MouseDown[0..5]) |down| {
        if (down) break true;
    } else false;
}

/// The mouse is at `at` on the screen.
pub fn mouseAt(v: *Viewports, at: math.Point) void {
    const scale = v.surface.scale;
    v.surface.mouse(.{
        .x = @as(f32, @floatFromInt(at.x - v.origin.x)) / v.main.each.x * scale,
        .y = @as(f32, @floatFromInt(at.y - v.origin.y)) / v.main.each.y * scale,
    });
}

/// Call after each frame is drawn on the main window. Creates, updates and draws the others.
pub fn after(v: *Viewports) void {
    if (!v.on) return;
    c.ImGui_SetCurrentContext(v.surface.context);
    c.ImGui_UpdatePlatformWindows();
    if (v.living == 0) return;
    const p = &v.presenter;
    // While their last frames are still going out, they skip this one
    const idle = !p.busy.load(.acquire);
    if (idle) {
        if (p.failed) |err| {
            p.failed = null;
            return v.fail(err);
        }
        p.queue.clearRetainingCapacity();
    }
    const cursor = cursorOf(c.ImGui_GetMouseCursor());
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| {
        const d = dataOf(vp) orelse continue;
        d.window.setCursor(cursor);
        if (!idle) continue;
        if (d.presented) if (d.appearing) |as| {
            d.window.show(as.activate);
            d.appearing = null;
        };
        if (vp.*.Flags & c.ImGuiViewportFlags_IsMinimized != 0 or vp.*.DrawData == null) continue;
        p.queue.ensureUnusedCapacity(v.a, 1) catch continue;
        if (v.draw(d, vp.*.DrawData) catch |err| return v.fail(err)) p.queue.appendAssumeCapacity(d);
    }
    if (!idle or p.queue.items.len == 0) return;
    // The device is also the main window's, and only one thread can use it at a time
    if (!v.owner.apart) return p.present();
    p.start() catch |err| {
        log.err("can't show windows outside the main one: {t}", .{err});
        v.broken = true;
    };
}

fn fail(v: *Viewports, err: anyerror) void {
    v.letGo();
    // A lost device is remade next frame
    if (err == error.DeviceLost) return;
    log.err("can't draw windows outside the main one: {t}", .{err});
    v.broken = true;
}

/// False if the display hasn't taken its last frame yet.
fn draw(v: *Viewports, d: *Data, data: *c.ImDrawData) !bool {
    const with = try v.owner.drawing(v.owner.ctx);
    const size = d.shape.rect;
    // Its device has been remade since
    if (d.screen) |*s| if (s.on.device != with.device.device) {
        s.deinit();
        d.screen = null;
    };
    if (d.screen == null) d.screen = try .init(with.device, @fromBackingInt(@bitCast(d.window.handle())), .{ .width = size.width, .height = size.height, .clear = d.shape.clear });
    const screen = &d.screen.?;
    if (!screen.ready(0)) return false;
    try screen.resize(size.width, size.height);
    const target = try screen.target();
    var f = try v.surface.frameOf(data, with.names);
    f.scale = v.main.one;
    f.width = screen.width;
    f.height = screen.height;
    if (v.drawing == null) v.drawing = usage.timing.find("", .scope, "Window drawing") catch null;
    const span = usage.timing.begin(v.drawing);
    defer _ = span.end();
    with.drawer.clear(target, .{ 0, 0, 0, if (d.shape.clear) 0 else 1 });
    try with.drawer.draw(target, f);
    return true;
}

/// Presents its windows, on a thread apart if the owner wants.
const Presenter = struct {
    thread: ?os.thread.Thread = null,
    go: os.sync.Signal = .{},
    done: os.sync.Signal = .{},
    busy: os.atomic.Value(bool) = .init(false),
    over: bool = false,

    /// What it presents next. Only changed while it's idle.
    queue: std.ArrayList(*Data) = .empty,

    failed: ?anyerror = null,

    /// Presents what's queued.
    fn start(p: *Presenter) error{SystemResources}!void {
        if (p.thread == null) p.thread = try os.thread.spawn("Presenting windows", p, run);
        p.busy.store(true, .release);
        p.go.set();
    }

    /// Call before what it presents is changed or freed.
    fn wait(p: *Presenter) void {
        while (p.busy.load(.acquire)) _ = p.done.wait(null);
    }

    fn stop(p: *Presenter, a: std.mem.Allocator) void {
        p.wait();
        if (p.thread) |t| {
            p.over = true;
            p.go.set();
            t.join();
        }
        p.thread = null;
        p.over = false;
        p.queue.deinit(a);
        p.queue = .empty;
    }

    fn present(p: *Presenter) void {
        for (p.queue.items) |d| {
            _ = d.screen.?.present(false) catch |err| {
                p.failed = err;
                return;
            };
            d.presented = true;
        }
    }

    fn run(p: *Presenter) void {
        while (true) {
            _ = p.go.wait(null);
            if (p.over) return;
            p.present();
            p.busy.store(false, .release);
            p.done.set();
        }
    }
};

/// Frees everything drawn with its device.
fn letGo(v: *Viewports) void {
    v.presenter.wait();
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| {
        const d = dataOf(vp) orelse continue;
        if (d.screen) |*s| s.deinit();
        d.screen = null;
    }
    v.owner.failed(v.owner.ctx);
}

// For input

/// Call before a mouse event in one of our windows. Says which viewport it's over, in order with the event.
pub fn heardFrom(v: *Viewports, handle: usize) void {
    if (!v.on) return;
    v.heard = true;
    c.ImGuiIO_AddMouseViewportEvent(v.surface.io, viewportOf(handle));
}

/// One of these, not the main one nor another plugin's.
pub fn isOurs(v: *Viewports, handle: usize) bool {
    if (v.living == 0 or handle == 0) return false;
    c.ImGui_SetCurrentContext(v.surface.context);
    const vp = c.ImGui_FindViewportByPlatformHandle(@ptrFromInt(handle));
    return vp != null and dataOf(vp) != null;
}

pub fn underCursor(v: *Viewports) bool {
    return v.living > 0 and v.isOurs(v.windows.underCursor());
}

/// The state of the focused text box, if any.
pub fn boxOf(s: *const kit.Surface) W.TextBox {
    return if (s.typing == null) .none else if (s.undoes) .undoes else .typing;
}

/// Says the text box in viewport `id` has the keyboard. False if it isn't ours.
pub fn typeIn(v: *Viewports, id: ?c.ImGuiID, box: W.TextBox) bool {
    if (v.living == 0) return false;
    c.ImGui_SetCurrentContext(v.surface.context);
    var found = false;
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| {
        const d = dataOf(vp) orelse continue;
        const typing: W.TextBox = if (vp.*.ID == id) box else .none;
        if (typing != d.typing) d.window.setTyping(typing);
        d.typing = typing;
        found = found or vp.*.ID == id;
    }
    return found;
}

/// One of these has the focus.
pub fn isFocused(v: *Viewports) bool {
    if (v.living == 0) return false;
    c.ImGui_SetCurrentContext(v.surface.context);
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| if (dataOf(vp)) |d| if (d.window.isFocused()) return true;
    return false;
}

pub fn windowOf(v: *Viewports, id: c.ImGuiID) ?W.Window {
    c.ImGui_SetCurrentContext(v.surface.context);
    const d = dataOf(c.ImGui_FindViewportByID(id)) orelse return null;
    return d.window;
}

/// The ImGui viewport for the main window or one of ours, or 0.
fn viewportOf(handle: usize) c.ImGuiID {
    if (handle == 0) return 0;
    const vp = c.ImGui_FindViewportByPlatformHandle(@ptrFromInt(handle));
    return if (vp == null) 0 else vp.*.ID;
}

// Places

/// For ImGui too, in its own memory, which it frees with its context.
fn monitors(v: *Viewports) !void {
    const all = v.windows.monitors();
    if (all.len == 0) return;
    v.screens.clearRetainingCapacity();
    try v.screens.ensureTotalCapacity(v.a, all.len);
    const to = &c.ImGui_GetPlatformIO().*.Monitors;
    if (to.Capacity < all.len) {
        const fresh: [*]c.ImGuiPlatformMonitor = @ptrCast(@alignCast(c.ImGui_MemAlloc(all.len * @sizeOf(c.ImGuiPlatformMonitor)) orelse return error.OutOfMemory));
        if (to.Data) |old| c.ImGui_MemFree(old);
        to.Data = fresh;
        to.Capacity = @intCast(all.len);
    }
    for (all, 0..) |m, i| {
        const area = v.placeOf(m.area);
        const work = v.placeOf(m.work);
        v.screens.appendAssumeCapacity(.{ .area = work, .linear = m.hdr });
        to.Data[i] = .{
            .MainPos = .{ .x = area.x, .y = area.y },
            .MainSize = .{ .x = area.w, .y = area.h },
            .WorkPos = .{ .x = work.x, .y = work.y },
            .WorkSize = .{ .x = work.w, .y = work.h },
            // Its units are the same size on them all
            .DpiScale = 1,
            .PlatformHandle = @ptrFromInt(m.handle),
        };
    }
    to.Size = @intCast(all.len);
}

/// Whole units, inside `r`.
fn placeOf(v: *const Viewports, r: math.Rect) Rect {
    const out = v.unitsOf(r, null);
    const x, const y = .{ @ceil(out.x), @ceil(out.y) };
    return .{ .x = x, .y = y, .w = @floor(out.right()) - x, .h = @floor(out.bottom()) - y };
}

/// Converts from screen pixels. `size` is used for sizes if they scale differently.
pub fn unitsOf(v: *const Viewports, r: math.Rect, size: ?f32) Rect {
    return .{
        .x = @as(f32, @floatFromInt(r.x - v.origin.x)) / v.main.each.x,
        .y = @as(f32, @floatFromInt(r.y - v.origin.y)) / v.main.each.y,
        .w = @as(f32, @floatFromInt(r.width)) / (size orelse v.main.each.x),
        .h = @as(f32, @floatFromInt(r.height)) / (size orelse v.main.each.y),
    };
}

/// In screen pixels.
pub fn screenRect(v: *const Viewports, r: Rect) math.Rect {
    return .{
        .x = v.origin.x + @as(i32, @intFromFloat(@round(r.x * v.main.each.x))),
        .y = v.origin.y + @as(i32, @intFromFloat(@round(r.y * v.main.each.y))),
        .width = @intFromFloat(@max(@round(r.w * v.main.one), 1)),
        .height = @intFromFloat(@max(@round(r.h * v.main.one), 1)),
    };
}

/// Its place on the screen. Ignores changes under a unit, as ImGui uses whole numbers.
fn rectOf(v: *const Viewports, vp: *const c.ImGuiViewport, is: ?math.Rect) math.Rect {
    var out = v.screenRect(.{ .x = vp.Pos.x, .y = vp.Pos.y, .w = vp.Size.x, .h = vp.Size.y });
    const r = is orelse return out;
    if (near(out.x, r.x, v.main.each.x) and near(out.y, r.y, v.main.each.y)) {
        out.x = r.x;
        out.y = r.y;
    }
    if (near(out.width, r.width, v.main.one) and near(out.height, r.height, v.main.one)) {
        out.width = r.width;
        out.height = r.height;
    }
    return out;
}

fn near(a: anytype, b: @TypeOf(a), unit: f32) bool {
    return @abs(@as(f32, @floatFromInt(a)) - @as(f32, @floatFromInt(b))) < unit;
}

// ImGui's platform callbacks

fn dataOf(viewport: ?*c.ImGuiViewport) ?*Data {
    const vp = viewport orelse return null;
    return @ptrCast(@alignCast(vp.PlatformUserData orelse return null));
}

fn shapeOf(v: *const Viewports, vp: *c.ImGuiViewport, is: ?math.Rect) W.WindowShape {
    const flags = vp.Flags;
    const decorated = flags & c.ImGuiViewportFlags_NoDecoration == 0;
    return .{
        .rect = v.rectOf(vp, is),
        .decorated = decorated,
        .drawnFrame = decorated,
        .taskbar = flags & c.ImGuiViewportFlags_NoTaskBarIcon == 0,
        .topmost = flags & c.ImGuiViewportFlags_TopMost != 0,
        .owner = if (dataOf(vp.ParentViewport)) |d| d.window.handle() else 0,
        .noActivate = flags & c.ImGuiViewportFlags_NoFocusOnClick != 0,
        .clickThrough = flags & c.ImGuiViewportFlags_NoInputs != 0,
        .clear = true,
    };
}

fn createWindow(viewport: ?*c.ImGuiViewport) callconv(.c) void {
    const v = current();
    const vp = viewport.?;
    const shape = v.shapeOf(vp, null);
    const window = v.owner.create(v.owner.ctx, shape);
    if (window.table == null) return;
    const d = v.a.create(Data) catch return window.drop();
    d.* = .{ .window = window, .shape = shape };
    v.living += 1;
    vp.PlatformUserData = d;
    vp.PlatformHandle = @ptrFromInt(window.handle());
    vp.PlatformHandleRaw = vp.PlatformHandle;
}

fn destroyWindow(viewport: ?*c.ImGuiViewport) callconv(.c) void {
    const vp = viewport.?;
    if (dataOf(vp)) |d| {
        const v = current();
        v.presenter.wait();
        if (d.screen) |*s| s.deinit();
        d.window.drop();
        v.a.destroy(d);
        v.living -= 1;
    }
    vp.PlatformUserData = null;
    vp.PlatformHandle = null;
    vp.PlatformHandleRaw = null;
}

fn showWindow(viewport: ?*c.ImGuiViewport) callconv(.c) void {
    const d = dataOf(viewport) orelse return;
    d.appearing = .{ .activate = viewport.?.Flags & c.ImGuiViewportFlags_NoFocusOnAppearing == 0 };
}

/// Every frame, after the two below would be.
fn updateWindow(viewport: ?*c.ImGuiViewport) callconv(.c) void {
    const d = dataOf(viewport) orelse return;
    const shape = current().shapeOf(viewport.?, d.shape.rect);
    if (std.meta.eql(shape, d.shape)) return;
    d.shape = shape;
    d.window.setShape(shape);
}

/// `updateWindow` does.
fn setWindowPos(_: ?*c.ImGuiViewport, _: c.ImVec2) callconv(.c) void {}

/// `updateWindow` does.
fn setWindowSize(_: ?*c.ImGuiViewport, _: c.ImVec2) callconv(.c) void {}

/// The main one is where it's all counted from.
fn getWindowPos(viewport: ?*c.ImGuiViewport, out: ?*c.ImVec2) callconv(.c) void {
    out.?.* = if (dataOf(viewport) != null) viewport.?.Pos else .{ .x = 0, .y = 0 };
}

fn getWindowSize(viewport: ?*c.ImGuiViewport, out: ?*c.ImVec2) callconv(.c) void {
    out.?.* = viewport.?.Size;
}

/// Never the game's, as that isn't ours to do.
fn setWindowFocus(viewport: ?*c.ImGuiViewport) callconv(.c) void {
    if (dataOf(viewport)) |d| d.window.focus();
}

/// The main window counts as focused unless another of ours is.
fn getWindowFocus(viewport: ?*c.ImGuiViewport) callconv(.c) bool {
    if (dataOf(viewport)) |d| return d.window.isFocused();
    for (imgui.items(c.ImGui_GetPlatformIO().*.Viewports)) |vp| if (dataOf(vp)) |d| if (d.window.isFocused()) return false;
    return true;
}

fn getWindowMinimized(viewport: ?*c.ImGuiViewport) callconv(.c) bool {
    return if (dataOf(viewport)) |d| d.window.isMinimized() else false;
}

fn setWindowTitle(viewport: ?*c.ImGuiViewport, title: [*c]const u8) callconv(.c) void {
    const d = dataOf(viewport) orelse return;
    d.window.setTitle(std.mem.span(@as([*:0]const u8, title)));
}

fn setWindowAlpha(viewport: ?*c.ImGuiViewport, alpha: f32) callconv(.c) void {
    if (dataOf(viewport)) |d| d.window.setAlpha(alpha);
}
