//! The game's speed, under its picture, and the selection's speed, in Studio's details.

const std = @import("std");
const wraith = @import("wraith");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Speed = @This();

a: std.mem.Allocator,
api: W.Api,
steps: *Steps,
speeds: W.Components(W.Speed),
ranges: W.Components(W.SpeedRange),

pub fn init(a: std.mem.Allocator, api: W.Api, steps: *Steps) Speed {
    const scene = api.scene();
    return .{ .a = a, .api = api, .steps = steps, .speeds = scene.components(W.Speed), .ranges = scene.components(W.SpeedRange) };
}

/// Whether any of `entities` can be frozen, and whether all of them are.
pub fn frozen(s: *Speed, v: W.SceneView, entities: []const W.EntityId) struct { can: bool, is: bool } {
    if (s.speeds.applied() != .yes) return .{ .can = false, .is = false };
    var can = false;
    var is = true;
    for (entities) |one| {
        const range = s.ranges.read(v, one) orelse continue;
        if (!range.pauses) continue;
        can = true;
        is = is and if (s.speeds.undriven(one)) |x| x.paused else false;
    }
    return .{ .can = can, .is = can and is };
}

pub fn freeze(s: *Speed, v: W.SceneView, entities: []const W.EntityId, on: bool) void {
    for (entities) |one| {
        const range = s.ranges.read(v, one) orelse continue;
        if (!range.pauses) continue;
        var to: W.Speed = s.speeds.undriven(one) orelse .{};
        to.paused = on;
        s.speeds.set(one, to) catch |err| std.log.warn("can't freeze {d}: {t}", .{ @backingInt(one), err });
    }
    s.steps.did(if (on) "Freeze" else "Unfreeze");
}

/// The game's.
pub fn build(s: *Speed, ui: Ui.View) void {
    s.show(ui.with(.{ .padding = 8 }).column(), &.{W.game_entity}, "Game speed", false);
}

/// The speed of each of `entities`, in one line that's always shown.
pub fn line(s: *Speed, ui: Ui.View, entities: []const W.EntityId) void {
    s.show(ui, entities, "Speed", true);
}

fn show(s: *Speed, ui: Ui.View, entities: []const W.EntityId, title: []const u8, is_line: bool) void {
    const x = s.a.create(Row) catch return;
    x.* = .{ .of = s, .title = title, .is_line = is_line, .entities = s.a.dupe(W.EntityId, entities) catch return s.a.destroy(x), .scratch = .init(s.a) };
    ui.live(1, .owned(x, Row.build, Row.drop));
}

/// `speed` is as it's set, and `all` with everything else that changes it.
const Now = struct { speed: W.Speed = .{}, all: W.Speed = .{}, range: W.SpeedRange = .{}, can: bool };

/// One for all of its entities, as the last of them is.
const Row = struct {
    of: *Speed,
    title: []const u8,
    is_line: bool,
    entities: []const W.EntityId,
    now: Now = .{ .can = false },

    /// Reused by each build.
    scratch: std.heap.ArenaAllocator,

    fn drop(x: *Row) void {
        const a = x.of.a;
        x.scratch.deinit();
        a.free(x.entities);
        a.destroy(x);
    }

    fn look(x: *const Row) Now {
        const s = x.of;
        var now: Now = .{ .can = false };
        const v = s.api.scene().view();
        if (v.table == null) return now;
        defer v.drop();
        if (x.entities.len == 0) return now;
        const last = x.entities[x.entities.len - 1];
        now.speed = s.speeds.undriven(last) orelse .{};
        if (s.speeds.read(v, last)) |all| now.all = all.*;
        const range = s.ranges.read(v, last) orelse return now;
        now.range = range.*;
        now.can = s.speeds.applied() == .yes;
        return now;
    }

    fn build(x: *Row, ui: Ui.View) void {
        x.now = x.look();
        const speed = x.now.speed;
        const range = x.now.range;
        if (x.is_line) {
            const in = ui.with(.{ .spacing = 4 }).named("Speed");
            in.with(.{ .key = .from("speed"), .grow = 1, .enabled = x.now.can }).slider("", speed.simulation, .{ .min = range.min, .max = range.max, .step = 0.05, .unit = .from("x") }, .init(x, setSpeed));
            in.with(.{ .key = .from("usual"), .enabled = x.now.can and speed.simulation != 1 }).reset("Reset", .init(x, usualSpeed));
            return x.others(ui);
        }
        if (!x.now.can) return ui.with(.{ .tone = .quiet }).text("No plugin can change the speed here.");
        const row = ui.row();
        const halts: []const u8 = if (speed.paused) "Resume" else "Pause";
        row.with(.{ .key = .from("pause"), .icon = .from(if (speed.paused) "play" else "pause"), .on = speed.paused, .enabled = range.pauses, .tip = .from(if (range.pauses) halts else "Can't pause this") }).button("", .init(x, togglePaused));
        row.with(.{ .key = .from("speed"), .grow = 1 }).slider("", speed.simulation, .{ .min = range.min, .max = range.max, .step = 0.05, .unit = .from("x") }, .init(x, setSpeed));
        row.with(.{ .key = .from("usual"), .enabled = speed.simulation != 1 or speed.paused }).reset("Reset", .init(x, usual));
        x.others(ui);
    }

    /// Who else changes it, and what it comes to.
    fn others(x: *Row, ui: Ui.View) void {
        const s = x.of;
        if (x.entities.len == 0) return;
        defer _ = x.scratch.reset(.retain_capacity);
        const a = x.scratch.allocator();
        const said = x.saysOf(a, s.speeds.drivers(x.entities[x.entities.len - 1])) catch return;
        if (said.len > 0) ui.with(.{ .key = .from("others"), .tone = .quiet }).text(said);
    }

    /// Empty if nothing else does. In `a`.
    fn saysOf(x: *const Row, a: std.mem.Allocator, drivers: []const W.Driver) ![]const u8 {
        const paused = try naming(a, drivers, "paused");
        if (paused.len > 0) return std.fmt.allocPrint(a, "Paused by {s}", .{paused});
        const changed = try naming(a, drivers, "simulation");
        if (changed.len == 0) return "";
        return std.fmt.allocPrint(a, "{d:.2}x with {s}", .{ std.math.clamp(x.now.all.simulation, x.now.range.min, @max(x.now.range.min, x.now.range.max)), changed });
    }

    /// Those that change `field`, like `Mover, Game speed`.
    fn naming(a: std.mem.Allocator, drivers: []const W.Driver, field: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (drivers) |d| for (d.fields.slice()) |f| if (std.mem.eql(u8, f.slice(), field)) {
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, d.title.slice());
        };
        return out.items;
    }

    fn togglePaused(x: *Row) void {
        x.set(.{ .simulation = x.now.speed.simulation, .paused = !x.now.speed.paused });
    }

    fn setSpeed(x: *Row, to: f64) void {
        x.set(.{ .simulation = to, .paused = x.now.speed.paused });
    }

    /// Frozen, it still is.
    fn usualSpeed(x: *Row) void {
        x.setSpeed(1);
    }

    fn usual(x: *Row) void {
        x.set(.{});
    }

    fn set(x: *Row, to: W.Speed) void {
        for (x.entities) |entity| x.of.speeds.set(entity, to) catch |err| std.log.warn("can't set the speed of {d}: {t}", .{ @backingInt(entity), err });
        x.of.steps.did(x.title);
    }
};
