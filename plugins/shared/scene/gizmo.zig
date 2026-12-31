//! How the gizmo works, as buttons, commands and keys. `keys` are the tool's own, with `move`, `rotate`, `scale` and `align`.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Handles = @import("Handles.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const modes = .{
    .{ .mode = W.GizmoMode.move, .key = "move", .icon = "move-3d", .label = "Move" },
    .{ .mode = W.GizmoMode.rotate, .key = "rotate", .icon = "rotate-3d", .label = "Turn" },
    .{ .mode = W.GizmoMode.scale, .key = "scale", .icon = "scale-3d", .label = "Scale" },
};

const aligns = .{
    .{ .to = Handles.Align.world, .label = "World", .tip = "Align the gizmo to the world" },
    .{ .to = Handles.Align.local, .label = "Local", .tip = "Align the gizmo to the selection" },
    .{ .to = Handles.Align.parent, .label = "Parent", .tip = "Align the gizmo to the parent" },
};

const pivots = .{
    .{ .to = W.GizmoPivot.each, .label = "Around each", .tip = "Each rotates and scales in place" },
    .{ .to = W.GizmoPivot.middle, .label = "Around the center", .tip = "They rotate and scale around their shared center" },
    .{ .to = W.GizmoPivot.active, .label = "Around the last one", .tip = "They rotate and scale around the last one selected" },
};

const snap_tip = "Snap. Hold [[key:Ctrl]] to switch";

/// `a` is only used until it returns, here and below.
pub fn modeButtons(h: *Handles, a: std.mem.Allocator, ui: Ui.View, keys: anytype) void {
    const now = h.mode.load(.acquire);
    inline for (modes) |m| ui.with(.{ .key = .from(m.icon), .icon = .from(m.icon), .on = now == m.mode, .marked = true, .tip = .from(lib_view.keys.tipped(a, m.label, @field(keys, m.key).slice()) catch m.label) }).button("", .init(h, sets("mode", m.mode)));
}

/// Its modes, with every key of the gizmo's.
pub fn modeCommands(h: *Handles, ui: Ui.View, keys: anytype) void {
    const now = h.mode.load(.acquire);
    inline for (modes) |m| ui.with(.{ .key = .from(m.icon), .on = now == m.mode }).command(m.label, @field(keys, m.key).slice(), .init(h, sets("mode", m.mode)));
    ui.with(.{ .key = .from("next axes") }).command("Next axes", keys.@"align".slice(), .init(h, nextAlign));
}

/// Its axes, what several turn around, and snapping.
pub fn axisButtons(h: *Handles, ui: Ui.View) void {
    const now = h.alignment.load(.acquire);
    const joined = ui.with(.{ .key = .from("align"), .spacing = 0 }).row();
    inline for (aligns) |x| joined.with(.{ .key = .from(x.label), .size = .small, .on = now == x.to, .tip = .from(x.tip) }).button(x.label, .init(h, sets("alignment", x.to)));
    ui.with(.{ .key = .from("around"), .size = .small, .icon = .from("circle-dot"), .on = h.pivot.load(.acquire) == .middle, .tip = .from("Rotate and scale everything around its shared center") }).button("", .init(h, toggleAround));
    ui.with(.{ .key = .from("snap"), .size = .small, .icon = .from("magnet"), .on = h.snaps.load(.acquire), .marked = true, .tip = .from(snap_tip) }).button("", .init(h, toggleSnap));
}

/// As `axisButtons`, with every pivot if `several` are selected.
pub fn axisCommands(h: *Handles, ui: Ui.View, several: bool) void {
    const now = h.alignment.load(.acquire);
    inline for (aligns) |x| ui.with(.{ .key = .from(x.label), .on = now == x.to, .tip = .from(x.tip) }).command(x.label ++ " axes", &.{}, .init(h, sets("alignment", x.to)));
    if (several) {
        ui.line();
        const pivot = h.pivot.load(.acquire);
        inline for (pivots) |x| ui.with(.{ .key = .from(x.label), .on = pivot == x.to, .tip = .from(x.tip) }).command(x.label, &.{}, .init(h, sets("pivot", x.to)));
    }
    ui.line();
    ui.with(.{ .key = .from("snap"), .on = h.snaps.load(.acquire), .marked = true, .tip = .from(snap_tip) }).command("Snap", &.{}, .init(h, toggleSnap));
}

/// Does what's on a key for which `isPressed` is true.
pub fn heed(h: *Handles, keys: anytype, ctx: anytype, comptime isPressed: fn (@TypeOf(ctx), []const Ui.Chord) bool) void {
    inline for (modes) |m| if (isPressed(ctx, @field(keys, m.key).slice())) h.mode.store(m.mode, .release);
    if (isPressed(ctx, keys.@"align".slice())) nextAlign(h);
}

fn sets(comptime field: []const u8, comptime to: anytype) fn (*Handles) void {
    return struct {
        fn set(h: *Handles) void {
            @field(h, field).store(to, .release);
        }
    }.set;
}

fn nextAlign(h: *Handles) void {
    h.alignment.store(switch (h.alignment.load(.acquire)) {
        .world => .local,
        .local => .parent,
        .parent => .world,
    }, .release);
}

fn toggleAround(h: *Handles) void {
    h.pivot.store(if (h.pivot.load(.acquire) == .middle) .each else .middle, .release);
}

fn toggleSnap(h: *Handles) void {
    h.snaps.store(!h.snaps.load(.acquire), .release);
}
