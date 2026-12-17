//! An area where the mouse selects in a drawing, by pressing and dragging.

const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

/// Where it is on the screen, and `edge` in pixels.
pub const Area = Ui.Area;

/// Near enough to scroll.
const near = 8;

/// How many times as far as the mouse is past its edge, each second.
const speed = 12;

/// Goes over its contents, which get the mouse first.
pub fn area(w: *Widgets, id: [*:0]const u8, r: Rect) Area {
    const io = c.ImGui_GetIO();
    c.ImGui_SetCursorScreenPos(paint.im(.{ .x = r.x, .y = r.y }));
    c.ImGui_SetNextItemAllowOverlap();
    _ = c.ImGui_InvisibleButton(id, .{ .x = @max(r.w, 1), .y = @max(r.h, 1) }, c.ImGuiButtonFlags_MouseButtonLeft | c.ImGuiButtonFlags_MouseButtonRight);
    const at: @FieldType(Area, "at") = .{ .x = io.*.MousePos.x, .y = io.*.MousePos.y };
    const begun = c.ImGui_IsItemActivated();
    const right = begun and io.*.MouseClicked[1];
    const held = c.ImGui_IsItemActive() and io.*.MouseDown[0];
    const past = @min(at.y - r.y - near, 0) + @max(at.y - r.bottom() + near, 0);
    const over = c.ImGui_IsItemHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem);
    return .{
        .at = at,
        .over = over,
        .pressed = begun and !right,
        .doubled = begun and io.*.MouseDoubleClicked[0],
        .held = held,
        .right = right,
        .shift = io.*.KeyShift,
        .ctrl = io.*.KeyCtrl,
        .edge = if (held) past * speed * w.step else 0,
        .wheel = if (over and !io.*.KeyCtrl) -io.*.MouseWheel else 0,
    };
}
