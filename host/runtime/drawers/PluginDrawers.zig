//! A plugin's `Drawers`.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Drawers = @import("Drawers.zig");
const ByType = @import("../ByType.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Stored = @import("../scene/Stored.zig");
const Things = @import("../Things.zig");
const Values = @import("Values.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const PluginDrawers = @This();

things: *Things,

/// What its code sees, its plugin's.
checked: ?PluginSkry.Checked.Seen = null,

handles: ByType.ByType(PluginDrawers, Handle) = .{},

/// Any type's, as every one has the same table.
const Api = W.Drawers(Skry.AnyValue);

/// What hears of a change.
const Changed = @typeInfo(@TypeOf(Api.show)).@"fn".param_types[3].?;

/// The plugin's `Drawers` for one type.
pub const Handle = struct {
    of: *PluginDrawers,
    type: Stored.Type,

    /// Its type's, in full.
    name: []const u8,

    const table: Api.Table = .{ .add = add, .show = show };

    /// The table for ones that failed, with the `PluginDrawers` as data.
    const nothing: Api.Table = .{ .add = addNothing, .show = showNothing };

    pub fn make(p: *PluginDrawers, T: Skry.TypeId, why: *[]const u8) ByType.Error!Handle {
        const seen, const t = try ByType.typeIn(p.checked, T, why);
        return .{ .of = p, .type = .{ .unit = seen.unit, .variant = seen.variant, .type = t }, .name = T.name.slice() };
    }

    fn add(self: ?*anyopaque, given: Drawers.Given) callconv(.c) Skry.Owned {
        const h: *Handle = @ptrCast(@alignCast(self));
        return .from(h.of.all().add(h, given) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory for a drawer", .{});
            given.drop();
            return .none;
        });
    }

    fn show(self: ?*anyopaque, ui: Ui.View, value: *const Skry.AnyValue, changed: Changed) callconv(.c) void {
        const h: *Handle = @ptrCast(@alignCast(self));
        Held.show(h, ui, .at(h.type.unit, h.type.variant, h.type.type, @ptrCast(@constCast(value))), changed) catch h.of.say("out of memory to show a value", .{});
    }

    fn addNothing(_: ?*anyopaque, given: Drawers.Given) callconv(.c) Skry.Owned {
        given.drop();
        return .none;
    }

    fn showNothing(_: ?*anyopaque, _: Ui.View, _: *const Skry.AnyValue, changed: Changed) callconv(.c) void {
        changed.drop();
    }
};

/// A value a plugin was given to show, as edited since.
const Held = struct {
    h: *Handle,
    arena: std.heap.ArenaAllocator,
    value: dyn.Value,
    changed: Changed,

    fn show(h: *Handle, ui: Ui.View, value: dyn.Value, changed: Changed) error{OutOfMemory}!void {
        const d = h.of.all();
        const x = d.a.create(Held) catch |err| {
            changed.drop();
            return err;
        };
        x.* = .{ .h = h, .arena = .init(d.a), .value = undefined, .changed = changed };
        x.value = copied(x.arena.allocator(), value) catch |err| {
            drop(x);
            return err;
        };
        return Values.Root.show(d, h.of.things, ui, .{ .ctx = x, .now = now, .alter = alter, .drop = drop }, "", 0);
    }

    fn of(ctx: *anyopaque) *Held {
        return @ptrCast(@alignCast(ctx));
    }

    fn drop(ctx: *anyopaque) void {
        const x = of(ctx);
        const a = x.h.of.all().a;
        x.changed.drop();
        x.arena.deinit();
        a.destroy(x);
    }

    fn now(ctx: *anyopaque, a: Allocator) error{OutOfMemory}!?Values.Now {
        const x = of(ctx);
        const checked = x.h.of.checked.?.checked;
        checked.ref();
        errdefer checked.unref();
        return .{ .value = try copied(a, x.value), .can_set = x.changed.table != null, .can_resize = true, .checked = checked };
    }

    fn alter(ctx: *anyopaque, edit: *const Values.Edit) void {
        const x = of(ctx);
        const f = x.changed;
        if (f.table == null) return;
        x.value = edit.apply(x.arena.allocator(), x.value) catch return;
        f.table.?.call(f.self, @ptrCast(x.value.ptr));
    }
};

/// Allocates it all in `a`. Skips pointers that can't be followed.
pub fn copied(a: Allocator, x: dyn.Value) error{OutOfMemory}!dyn.Value {
    const c = dyn.copy.copy(a, x, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return dyn.fill.make(a, x.unit, x.variant, x.type);
    };
    return c.value;
}

fn all(p: *PluginDrawers) *Drawers {
    return &p.things.display.drawers;
}

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(p: *PluginDrawers) void {
    p.handles.deinit(p.all().a);
}

pub fn drawersOf(p: *PluginDrawers, T: Skry.TypeId) Api {
    return if (p.handles.get(p.all().a, p, T)) |h| .{ .self = h, .table = &Handle.table } else .{ .self = p, .table = &Handle.nothing };
}

pub fn say(p: *PluginDrawers, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(p.all().a, fmt, args) catch return;
    defer p.all().a.free(text);
    if (p.things.api.table != null) p.things.api.log().write(.err, text);
}

test {
    _ = @import("tests.zig");
}
