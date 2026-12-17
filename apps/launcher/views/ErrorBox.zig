//! The last error, in a corner over everything until dismissed.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;

const paint = kit.paint;
const Rect = paint.Rect;

const ErrorBox = @This();

a: std.mem.Allocator,

/// Over `text`, which is empty for nothing.
lock: os.sync.Mutex = .{},
text: std.ArrayList(u8) = .empty,

pub fn deinit(t: *ErrorBox) void {
    t.text.deinit(t.a);
}

/// Any thread.
pub fn say(t: *ErrorBox, why: []const u8) void {
    t.lock.lock();
    defer t.lock.unlock();
    t.text.clearRetainingCapacity();
    t.text.appendSlice(t.a, why) catch {};
}

pub fn draw(t: *ErrorBox, ui: *kit.Widgets, all: Rect) void {
    t.lock.lock();
    defer t.lock.unlock();
    if (t.text.items.len == 0) return;
    const theme = &ui.theme.colors;
    const style = ui.body(16).in(theme.dangerLight);
    const block: paint.Block = .{ .room = @min(520, all.w - 48) - 70, .fit = .wrap };
    const size = style.measure(block, t.text.items);
    const wide = @ceil(size.x) + 70;
    const high = @ceil(size.y) + 28;
    const r: Rect = .{ .x = all.right() - 24 - wide, .y = all.bottom() - 34 - high, .w = wide, .h = high };

    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    _ = c.ImGui_Begin("Error", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoFocusOnAppearing);
    defer c.ImGui_End();
    c.wraith_to_front();
    const back = ui.p;
    defer ui.p = back;
    ui.p = ui.painter(c.ImGui_GetWindowDrawList().?);
    const shape: paint.Shape = .cut(r, 10, 10);
    c.ImDrawList_PushClipRectFullScreen(ui.p.list);
    ui.p.glow(shape.slice(), paint.fade(theme.danger, 0.5), 22);
    ui.p.fillShape(shape, theme.panel);
    ui.p.fillShape(shape, paint.fade(theme.danger, 0.14));
    ui.p.outline(shape, theme.danger, 1);
    _ = ui.p.block(style, r.x + 16, r.y + 14, block, t.text.items);
    c.ImDrawList_PopClipRect(ui.p.list);
    if (ui.button("dismiss", .{ .x = r.right() - 42, .y = r.y + (r.h - 26) / 2, .w = 30, .h = 26 }, .danger, "×")) t.text.clearRetainingCapacity();
}
