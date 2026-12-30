//! A component shown in a panel, kept up to date and editable, each change a step to undo. Can cover several entities.

const std = @import("std");
const wraith = @import("wraith");
const copied = @import("../drawers/PluginDrawers.zig").copied;
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Space = @import("Space.zig");
const Values = @import("../drawers/Values.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Drawn = @This();

pub const Changed = @typeInfo(@TypeOf(W.Scene.showNamed)).@"fn".param_types[4].?;
const Ui = @import("wraith_ui").Wraith.Ui;

of: *PluginScene,

/// The last is the one it shows.
entities: []const W.EntityId,

component: []const u8,
kind: *Scene.Kind,
changed: Changed,

/// It's looked at again each frame it's seen.
const every_ms = 1;

pub fn show(p: *PluginScene, ui: Ui.View, entities: []const W.EntityId, component: []const u8, changed: Changed) error{OutOfMemory}!void {
    const a = p.scene.a;
    const x = blk: {
        errdefer changed.drop();
        const x = try a.create(Drawn);
        errdefer a.destroy(x);
        const all = try a.dupe(W.EntityId, entities);
        errdefer a.free(all);
        const name = try a.dupe(u8, component);
        errdefer a.free(name);
        const kind = try p.scene.kindNamed(component);
        try p.scene.show(kind, all);
        x.* = .{ .of = p, .entities = all, .component = name, .kind = kind, .changed = changed };
        break :blk x;
    };
    return Values.Root.show(&p.things.display.drawers, p.things, ui, .{ .ctx = x, .now = now, .alter = alter, .drop = drop }, component, every_ms);
}

fn from(ctx: *anyopaque) *Drawn {
    return @ptrCast(@alignCast(ctx));
}

fn drop(ctx: *anyopaque) void {
    const x = from(ctx);
    const a = x.of.scene.a;
    x.of.history.settle();
    x.of.scene.hide(x.kind, x.entities);
    x.changed.drop();
    a.free(x.component);
    a.free(x.entities);
    a.destroy(x);
}

fn last(x: *const Drawn) W.EntityId {
    return x.entities[x.entities.len - 1];
}

fn now(ctx: *anyopaque, a: Allocator) error{OutOfMemory}!?Values.Now {
    const x = from(ctx);
    x.of.history.settle();
    var out = try x.of.scene.shownNow(a, x.entities, x.component) orelse return null;
    out.metre = Space.metre(x.of.scene.worldOf(a, x.last()));
    return out;
}

fn alter(ctx: *anyopaque, edit: *const Values.Edit) void {
    const x = from(ctx);
    const p = x.of;
    p.said(x.last(), x.component, edit.label, p.scene.alter(x.entities, x.component, edit, &p.history.pending)) catch |err| {
        const why = p.things.tasks.runtime.explanation(@errorName(err));
        return x.changed.call(.{ edit.label, if (why.len > 0) why else @errorName(err) });
    };
    p.history.does(edit.label);
    x.changed.call(.{ edit.label, "" });
}
