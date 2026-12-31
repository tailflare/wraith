//! The tabs of Details that pose and animate what's selected: its bones, IK, blend shapes and animations. Tool's thread only.

const std = @import("std");
const Animations = @import("Animations.zig");
const BoneNumbers = @import("BoneNumbers.zig");
const Bones = @import("Bones.zig");
const Common = @import("../Common.zig");
const Ik = @import("Ik.zig");
const Marks = @import("../scene/Marks.zig");
const Shapes = @import("Shapes.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const pose = @import("../scene/pose.zig");
const skry = @import("wraith").skry;

const Posing = @This();

pub const Tab = enum(u32) { bones, ik, shapes, animations };

/// In `Tab`'s order.
pub const titles = [_]skry.String{ .from("Bones"), .from("IK"), .from("Shapes"), .from("Animations") };

common: *Common,
selection: W.Selection,
marks: *Marks,
steps: *Steps,
bones: Bones,
ik: Ik,
shapes: Shapes,
animations: Animations,

/// The one shown, if any is.
tab: ?Tab = null,

pub fn init(common: *Common, marks: *Marks, steps: *Steps) Posing {
    const a, const api, const selection = .{ common.a, common.api, marks.selection };
    return .{ .common = common, .selection = selection, .marks = marks, .steps = steps, .bones = .init(a, api, marks, selection), .ik = .init(a, api, selection, steps), .shapes = .init(a, api, selection, steps), .animations = .init(a, api, common.tool, selection, steps) };
}

pub fn deinit(p: *Posing) void {
    p.bones.deinit();
    p.ik.deinit();
    p.shapes.deinit();
    p.animations.deinit();
}

/// Whether there's anything to pose in what's selected.
pub fn hasAny(p: *const Posing) bool {
    const scene = p.common.api.scene();
    const v = scene.view();
    if (v.table == null) return false;
    defer v.drop();
    for (p.selection.all()) |pick| if (scene.components(W.Skeleton).read(v, pose.topOf(scene, v, pick.entity)) != null) return true;
    return false;
}

/// Another tab was picked.
pub fn leave(p: *Posing) void {
    p.animations.leave();
    p.marks.light(null);
}

/// Changes as the shown tab has to be built again, for what isn't live in it. Each frame it's seen.
pub fn changes(p: *Posing) u64 {
    const tab = p.tab orelse return 0;
    return switch (tab) {
        .bones => p.bones.changes(),
        .animations => p.animations.changes(),
        .ik, .shapes => 0,
    };
}

/// What the bones that are picked are changed by, or empty lines without any. It updates by itself.
pub fn numbers(p: *Posing, ui: Ui.View) void {
    const x = BoneNumbers.create(p) catch return;
    ui.live(1, .owned(x, BoneNumbers.build, BoneNumbers.drop));
}

pub fn build(p: *Posing, tab: Tab, ui: Ui.View) void {
    p.tab = tab;
    switch (tab) {
        .bones => p.bones.build(ui.with(.{ .key = .from("bones"), .spacing = 8 }).column()),
        .ik => ui.with(.{ .key = .from("ik") }).scroll(0).live(1, .init(&p.ik, Ik.build)),
        .shapes => ui.with(.{ .key = .from("shapes") }).scroll(0).live(1, .init(&p.shapes, Shapes.build)),
        .animations => p.animations.build(ui.with(.{ .key = .from("animations") }).scroll(0)),
    }
}
