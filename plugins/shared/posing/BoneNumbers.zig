//! The selected bones' rotation, position and scale, as changes from the game's pose or an IK target. Tool's thread only.

const std = @import("std");
const Posing = @import("Posing.zig");
const pose = @import("../scene/pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const BoneNumbers = @This();

const Field = enum { position, rotation, scale };

of: *Posing,
picks: []const W.Pick,

/// The editable values, as last shown.
things: std.ArrayList(Thing) = .empty,

arena: std.heap.ArenaAllocator,

const Thing = struct {
    entity: W.EntityId,

    edit: W.BoneOverride,

    at: W.Transform,

    /// A chain ends at the bone, so its target sets the position.
    has_chain: bool = false,

    /// The target also sets its rotation.
    turns: bool = false,

    /// The target is on the bone itself.
    is_on_tip: bool = false,

    /// Without edits, or null if `field` can't be reset.
    fn usual(x: *const Thing, field: Field) ?W.Transform {
        return if (x.isChains(field) and !x.is_on_tip) null else .{ .position = .zero, .rotation = .identity, .scale = .one };
    }

    /// `field` is the chain's, not the bone's.
    fn isChains(x: *const Thing, field: Field) bool {
        return switch (field) {
            .position => x.has_chain,
            .rotation => x.turns,
            .scale => false,
        };
    }
};

/// `drop`ped by its new owner.
pub fn create(of: *Posing) error{OutOfMemory}!*BoneNumbers {
    const a = of.common.a;
    const x = try a.create(BoneNumbers);
    errdefer a.destroy(x);
    x.* = .{ .of = of, .picks = try a.dupe(W.Pick, of.selection.all()), .arena = .init(a) };
    return x;
}

pub fn drop(x: *BoneNumbers) void {
    const a = x.of.common.a;
    x.arena.deinit();
    x.things.deinit(a);
    a.free(x.picks);
    a.destroy(x);
}

pub fn build(x: *BoneNumbers, ui: Ui.View) void {
    x.lines(ui) catch |err| std.log.warn("can't show the bones: {t}", .{err});
}

fn lines(x: *BoneNumbers, ui: Ui.View) !void {
    const scene = x.of.common.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    _ = x.arena.reset(.retain_capacity);
    try x.look(scene, v);
    const enabled = x.things.items.len > 0 and scene.components(W.SkeletonOverride).applied() == .yes;
    const metre: f64 = v.worldOf(if (x.things.items.len > 0) x.things.items[0].entity else W.game_entity).unitsPerMetre;
    inline for (.{ Field.position, Field.rotation, Field.scale }, .{ "Position", "Rotation", "Scale" }) |field, label| {
        const in = ui.with(.{ .key = .from(label), .spacing = 4 }).named(label);
        const T = @FieldType(W.Transform, @tagName(field));
        const all = try x.arena.allocator().alloc(T, x.things.items.len);
        for (all, x.things.items) |*to, *one| to.* = @field(one.at, @tagName(field));
        const row = in.with(.{ .enabled = enabled });
        if (field == .rotation) row.rotations(@as([]const T, all), .init(x, sets(field))) else row.vectors(@as([]const T, all), .{ .speed = if (field == .position) 0.002 * metre else 0.005 }, .init(x, sets(field)));
        in.with(.{ .key = .from("back"), .enabled = enabled and x.isChanged(field) }).reset("Reset", .init(x, putsBack(field)));
    }
}

fn look(x: *BoneNumbers, scene: W.Scene, v: W.SceneView) !void {
    x.things.clearRetainingCapacity();
    for (try pose.heldOf(x.arena.allocator(), scene, v, x.picks)) |*held| {
        // A model or several bones have no single value
        if (held.bones.len != 1) continue;
        const id = pose.bonesOf(scene, v, held.entity)[held.bones[0]].id;
        const edits = pose.editsOf(scene, v, held.entity);
        const edit = if (pose.find(edits, id)) |i| edits[i] else pose.unposed(id);
        var now: Thing = .{
            .entity = held.entity,
            .edit = edit,
            .at = .{ .position = edit.position.get() orelse .zero, .rotation = edit.rotation.get() orelse .identity, .scale = edit.scale.get() orelse .one },
        };
        if (pose.liveIkOf(scene, v, held.entity, id)) |c| {
            now.has_chain = true;
            now.turns = c.turnsTip;
            now.is_on_tip = pose.isOnTip(&c);
            now.at.position = c.target.position;
            if (c.turnsTip) now.at.rotation = c.target.rotation;
        }
        try x.things.append(x.of.common.a, now);
    }
}

/// Any isn't where it is without edits.
fn isChanged(x: *const BoneNumbers, field: Field) bool {
    for (x.things.items) |*one| {
        const usual = one.usual(field) orelse continue;
        if (switch (field) {
            .rotation => !one.at.rotation.approxEql(usual.rotation, 1e-6),
            .position => !one.at.position.approxEql(usual.position, 1e-6),
            .scale => !one.at.scale.approxEql(usual.scale, 1e-6),
        }) return true;
    }
    return false;
}

fn toUsual(x: *BoneNumbers, comptime field: Field) void {
    for (x.things.items) |*one| if (one.usual(field)) |usual| {
        @field(one.at, @tagName(field)) = @field(usual, @tagName(field));
    }
}

fn sets(comptime field: Field) fn (*BoneNumbers, []const @FieldType(W.Transform, @tagName(field))) void {
    return struct {
        fn set(x: *BoneNumbers, to: []const @FieldType(W.Transform, @tagName(field))) void {
            if (to.len != x.things.items.len) return;
            for (x.things.items, to) |*one, value| @field(one.at, @tagName(field)) = value;
            x.write(field, false);
        }
    }.set;
}

fn putsBack(comptime field: Field) fn (*BoneNumbers) void {
    return struct {
        fn putBack(x: *BoneNumbers) void {
            x.toUsual(field);
            x.write(field, true);
        }
    }.putBack;
}

/// With `edited_only`, only those with edits.
fn write(x: *BoneNumbers, field: Field, edited_only: bool) void {
    x.change(field, edited_only) catch |err| return std.log.warn("can't change it: {t}", .{err});
    x.of.steps.did(switch (field) {
        .rotation => "Turn",
        .position => "Move",
        .scale => "Scale",
    });
}

fn change(x: *BoneNumbers, field: Field, edited_only: bool) !void {
    const a = x.of.common.a;
    const scene = x.of.common.api.scene();
    var edits: std.ArrayList(pose.Edit) = .empty;
    defer edits.deinit(a);
    for (x.things.items) |*one| if (one.isChains(field)) {
        if (edited_only and !one.is_on_tip) continue;
        const tip = one.edit.bone;
        try edits.append(a, .{ .entity = one.entity, .to = .{ .target = if (field == .position) .{ .tip = tip, .position = one.at.position } else .{ .tip = tip, .rotation = one.at.rotation } } });
    } else {
        switch (field) {
            .rotation => one.edit.rotation = .from(one.at.rotation),
            .position => one.edit.position = .from(one.at.position),
            .scale => one.edit.scale = .from(one.at.scale),
        }
        try edits.append(a, .{ .entity = one.entity, .to = .{ .bone = one.edit } });
    }
    try pose.write(a, scene, edits.items);
}
