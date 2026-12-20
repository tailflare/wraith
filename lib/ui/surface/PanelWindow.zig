//! A panel in a window of its own, for programs, as the overlay has panels in its windows. Built and drawn on the
//! window's thread.

const std = @import("std");
const c = @import("lib_imgui").c;
const native = @import("lib_window");
const os = @import("lib_os");
const Vec2f = @import("lib_math").Vec2f;
const Panel = @import("../panel/Panel.zig");
const Tree = @import("../panel/Tree.zig");
const Surface = @import("Surface.zig");
const Window = @import("Window.zig");

const PanelWindow = @This();

pub const Options = struct {
    title: []const u8,

    /// Before the display's scale.
    width: u32,
    height: u32,
    icon: native.Icon = .{},
    surface: Surface.Options,

    /// Describes it. Dropped with the window.
    build: Tree.Build,
};

a: std.mem.Allocator,
window: *Window = undefined,
panel: *Panel = undefined,

/// The window's there, so a change can wake it.
up: os.atomic.Value(bool) = .init(false),

/// Shown and taking the keyboard. `options`' words outlive it.
pub fn open(a: std.mem.Allocator, options: Options) !*PanelWindow {
    const p = try a.create(PanelWindow);
    errdefer a.destroy(p);
    p.* = .{ .a = a };
    p.panel = try .create(.{ .a = a, .build = options.build, .wake = .{ .ctx = p, .func = wake }, .padding = .{ .x = 16, .y = 16 } });
    errdefer p.panel.destroy();
    p.window = try .open(a, .{
        .title = options.title,
        .width = options.width,
        .height = options.height,
        .icon = options.icon,
        .surface = options.surface,
        .draw = .{ .ctx = p, .func = draw },
        .visible = false,
    });
    errdefer p.window.close();
    p.up.store(true, .release);
    try p.window.prepare();
    p.window.on.show(true);
    return p;
}

/// On any thread but its own.
pub fn close(p: *PanelWindow) void {
    p.up.store(false, .release);
    p.window.close();
    p.panel.destroy();
    p.a.destroy(p);
}

/// Whether the player's closed it, which hides it.
pub fn closed(p: *PanelWindow) bool {
    return p.window.closed.wait(0);
}

/// Above the rest, as it's asked for again.
pub fn raise(p: *PanelWindow) void {
    p.window.on.show(true);
    native.toTop(p.window.on.handle);
}

fn wake(ctx: *anyopaque) void {
    const p: *PanelWindow = @ptrCast(@alignCast(ctx));
    if (p.up.load(.acquire)) p.window.thread.post(p, woken) catch {};
}

/// Its next frame builds it again.
fn woken(_: *PanelWindow) void {}

fn draw(ctx: *anyopaque, s: *Surface) void {
    const p: *PanelWindow = @ptrCast(@alignCast(ctx));
    p.panel.run();
    c.ImGui_SetNextWindowPos(.{ .x = s.room.x, .y = s.room.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = s.room.w, .y = s.room.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    _ = c.ImGui_Begin("Panel", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove);
    c.ImGui_PopStyleVar();
    defer c.ImGui_End();
    s.ui.begin();
    p.panel.show(&s.ui, s.room);
}
