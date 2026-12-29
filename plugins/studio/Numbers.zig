//! The top of Studio's details: what's selected, its actions, then its rotation, position and scale. Bones show the change from the game's pose, or their IK target. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Commands = @import("Commands.zig");
const Camera = @import("Camera.zig");
const Details = @import("Details.zig");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Numbers = @This();

const Field = enum { position, rotation, scale };

of: *Details,
picks: []const W.Pick,

/// Who they're of, each once.
tops: []const W.EntityId,

/// The editable values, as last shown.
things: std.ArrayList(Thing) = .empty,

/// For one build.
arena: std.heap.ArenaAllocator,

const Thing = struct {
    entity: W.EntityId,

    /// Null for all of an entity, which has its `Transform` instead.
    edit: ?W.BoneOverride,

    at: W.Transform,

    /// Where the game has it without its edits, or null if it has none.
    game: ?W.Transform = null,

    /// What ends at the bone and says where it is.
    chain: ?W.IkChain = null,

    /// What it is without edits, or null if `field` has none to undo.
    fn usual(x: *const Thing, field: Field) ?W.Transform {
        if (x.edit == null) return x.game;
        return if (x.isChains(field)) null else .{ .position = .zero, .rotation = .identity, .scale = .one };
    }

    /// `field` is the chain's, not the bone's.
    fn isChains(x: *const Thing, field: Field) bool {
        const c = x.chain orelse return false;
        return switch (field) {
            .position => true,
            .rotation => c.rotation.get() != null,
            .scale => false,
        };
    }
};

/// Allocated in `a`, and `drop`ped by its new owner.
pub fn make(a: std.mem.Allocator, of: *Details) !*Numbers {
    const x = try a.create(Numbers);
    errdefer a.destroy(x);
    x.* = .{ .of = of, .picks = &.{}, .tops = &.{}, .arena = .init(a) };
    x.picks = try a.dupe(W.Pick, of.picks);
    errdefer a.free(x.picks);
    x.tops = try a.dupe(W.EntityId, of.tops);
    return x;
}

pub fn drop(x: *Numbers) void {
    const a = x.of.a;
    x.arena.deinit();
    x.things.deinit(a);
    a.free(x.tops);
    a.free(x.picks);
    a.destroy(x);
}

fn pinCameras(x: *Numbers) void {
    x.of.camera.togglePin(x.tops);
}

fn resetCameras(x: *Numbers) void {
    x.of.camera.reset(x.tops);
}

pub fn build(x: *Numbers, ui: Ui.View) void {
    x.describe(ui) catch |err| std.log.warn("can't show the selection: {t}", .{err});
}

fn describe(x: *Numbers, ui: Ui.View) !void {
    const p = x.of;
    const scene = p.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    if (p.bones.isOld(v)) p.panel.changed();
    _ = x.arena.reset(.retain_capacity);
    try x.look(scene, v);

    const is_any = x.picks.len > 0;
    const has_place = p.hasPlace();
    _ = p.commands.look();
    const now = p.commands.now;
    const who = ui.with(.{ .key = .from("who"), .tone = if (is_any) .plain else .quiet }).subject(p.who);
    if (has_place) who.with(.{ .key = .from("freeze"), .enabled = now.can_freeze, .on = now.frozen, .icon = .from("snowflake"), .tip = .from(if (now.frozen) "Unfreeze" else "Freeze in place") }).button("", .init(p.commands, Commands.freeze));
    if (!p.is_cameras) who.with(.{ .key = .from("all back"), .enabled = now.edited, .icon = .from("rotate-ccw"), .tip = .from("Reset everything on it") }).button("", .init(p.commands, Commands.reset));
    if (has_place) who.with(.{ .key = .from("rest"), .enabled = now.can_rest, .icon = .from("person-standing"), .tip = .from("Rest pose") }).button("", .init(p.commands, Commands.restPose));
    const what = ui.with(.{ .key = .from("what"), .size = .small, .tone = if (is_any) .plain else .quiet }).subject(p.what);
    if (has_place) what.with(.{ .key = .from("parent"), .enabled = now.above, .icon = .from("corner-left-up"), .tip = .from("Select parent") }).button("", .init(p.commands, Commands.pickParents));
    if (has_place) what.with(.{ .key = .from("focus"), .enabled = is_any, .icon = .from("locate"), .marked = true, .tip = .from("Orbit [[key:F]]") }).button("", .init(p.commands, Commands.focus));
    if (p.is_cameras) {
        const pinned = p.camera.pinnedOf(x.tops);
        what.with(.{ .key = .from("pin"), .icon = .from("pin"), .on = pinned orelse false, .enabled = pinned != null, .tip = .from(Camera.pin_tip) }).button("", .init(x, pinCameras));
        what.with(.{ .key = .from("reset"), .icon = .from("rotate-ccw"), .enabled = p.camera.canReset(x.tops), .tip = .from(Camera.reset_tip) }).button("", .init(x, resetCameras));
    }
    what.with(.{ .key = .from("clear"), .enabled = is_any, .icon = .from("x"), .tip = .from("Deselect") }).button("", .init(p.commands, Commands.clear));

    // They have lines of their own
    if (!has_place) return;
    const can_pose = scene.components(W.SkeletonOverride).applied() == .yes;
    var enabled = x.things.items.len > 0;
    var bones: usize = 0;
    for (x.things.items) |*one| {
        bones += @intFromBool(one.edit != null);
        enabled = enabled and if (one.edit != null) can_pose else scene.components(W.Transform).canSet(one.entity);
    }
    const metre: f64 = v.worldOf(if (x.things.items.len > 0) x.things.items[0].entity else W.game_entity).unitsPerMetre;
    const step = 0.002 * @as(f64, if (bones > 0) 1 else 5);
    inline for (.{ Field.position, Field.rotation, Field.scale }, .{ "Position", "Rotation", "Scale" }) |field, label| {
        const in = ui.with(.{ .key = .from(label), .spacing = 4 }).named(label);
        const T = @FieldType(W.Transform, @tagName(field));
        const all = try x.arena.allocator().alloc(T, x.things.items.len);
        for (all, x.things.items) |*to, *one| to.* = @field(one.at, @tagName(field));
        const row = in.with(.{ .enabled = enabled });
        if (field == .rotation) row.rotations(@as([]const T, all), .init(x, sets(field))) else row.vectors(@as([]const T, all), .{ .speed = if (field == .position) step * metre else 0.005 }, .init(x, sets(field)));
        in.with(.{ .key = .from("back"), .enabled = enabled and x.isChanged(field) }).reset("Reset", .init(x, putsBack(field)));
    }
}

fn look(x: *Numbers, scene: W.Scene, v: W.SceneView) !void {
    x.things.clearRetainingCapacity();
    for (try pose.heldOf(x.arena.allocator(), scene, v, x.picks)) |*held| {
        // A whole one of several has no one value
        if (held.bones.len > 1) continue;
        var now: Thing = .{ .entity = held.entity, .edit = null, .at = .{} };
        if (held.bones.len == 1) {
            const id = pose.bonesOf(scene, v, held.entity)[held.bones[0]].id;
            const edits = pose.editsOf(scene, v, held.entity);
            const edit = if (pose.find(edits, id)) |i| edits[i] else pose.unposed(id);
            now.edit = edit;
            now.at = .{ .position = edit.position.get() orelse .zero, .rotation = edit.rotation.get() orelse .identity, .scale = edit.scale.get() orelse .one };
            now.chain = pose.liveChain(pose.chainsOf(scene, v, held.entity), id);
            if (now.chain) |*c| {
                now.at.position = c.target;
                if (c.rotation.get()) |q| now.at.rotation = q;
            }
        } else {
            // A camera's is the game's
            if (Camera.isCamera(v, held.entity)) continue;
            now.at = (scene.components(W.Transform).read(v, held.entity) orelse continue).*;
            now.game = scene.components(W.Transform).unedited(v, held.entity);
        }
        try x.things.append(x.of.a, now);
    }
}

/// Whether any isn't where it is without edits.
fn isChanged(x: *const Numbers, field: Field) bool {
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

fn toUsual(x: *Numbers, comptime field: Field) void {
    for (x.things.items) |*one| if (one.usual(field)) |usual| {
        @field(one.at, @tagName(field)) = @field(usual, @tagName(field));
    };
}

fn sets(comptime field: Field) fn (*Numbers, []const @FieldType(W.Transform, @tagName(field))) void {
    return struct {
        fn set(x: *Numbers, to: []const @FieldType(W.Transform, @tagName(field))) void {
            if (to.len != x.things.items.len) return;
            for (x.things.items, to) |*one, value| @field(one.at, @tagName(field)) = value;
            x.write(field, false);
        }
    }.set;
}

fn putsBack(comptime field: Field) fn (*Numbers) void {
    return struct {
        fn putBack(x: *Numbers) void {
            x.toUsual(field);
            x.write(field, true);
        }
    }.putBack;
}

/// Their `field`, of only those with edits for `edited_only`.
fn write(x: *Numbers, field: Field, edited_only: bool) void {
    x.change(field, edited_only) catch |err| return std.log.warn("can't change it: {t}", .{err});
    x.of.steps.did(switch (field) {
        .rotation => "Turn",
        .position => "Move",
        .scale => "Scale",
    });
}

fn change(x: *Numbers, field: Field, edited_only: bool) !void {
    const a = x.of.a;
    const scene = x.of.api.scene();
    var edits: std.ArrayList(pose.Edit) = .empty;
    defer edits.deinit(a);
    for (x.things.items) |*one| if (one.isChains(field)) {
        if (edited_only) continue;
        const c = &one.chain.?;
        if (field == .position) c.target = one.at.position else c.rotation = .from(one.at.rotation);
        try edits.append(a, .{ .entity = one.entity, .to = .{ .chain = c.* } });
    } else if (one.edit) |*edit| {
        switch (field) {
            .rotation => edit.rotation = .from(one.at.rotation),
            .position => edit.position = .from(one.at.position),
            .scale => edit.scale = .from(one.at.scale),
        }
        try edits.append(a, .{ .entity = one.entity, .to = .{ .bone = edit.* } });
    } else if (!edited_only or one.game != null) try scene.components(W.Transform).set(one.entity, one.at);
    try pose.write(a, scene, edits.items);
}
