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

/// What the plugin's code can see.
checked: ?PluginSkry.Checked.Seen = null,

handles: ByType.ByType(PluginDrawers, Handle) = .{},

/// For any type, as they all share one table.
const Api = W.Drawers(Skry.AnyValue);

pub const Changed = @typeInfo(@TypeOf(W.Api.show)).@"fn".param_types[3].?;

/// The plugin's `Drawers` for one type.
pub const Handle = struct {
    of: *PluginDrawers,
    type: Stored.Type,

    /// Full.
    name: []const u8,

    const table: Api.Table = .{ .add = add };

    /// For failed calls, with the `PluginDrawers` as data.
    const nothing: Api.Table = .{ .add = addNothing };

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

    fn addNothing(_: ?*anyopaque, given: Drawers.Given) callconv(.c) Skry.Owned {
        given.drop();
        return .none;
    }
};

/// A shown value, with edits since.
pub const Held = struct {
    of: *PluginDrawers,
    arena: std.heap.ArenaAllocator,
    value: dyn.Value,
    changed: Changed,

    fn start(p: *PluginDrawers, ui: Ui.View, value: dyn.Value, changed: Changed) error{OutOfMemory}!void {
        const d = p.all();
        const x = d.given.take() catch |err| {
            changed.drop();
            return err;
        };
        x.* = .{ .of = p, .arena = x.arena, .value = undefined, .changed = changed };
        x.value = copied(x.arena.allocator(), value) catch |err| {
            drop(x);
            return err;
        };
        return Values.Root.show(d, p.things, ui, .{ .ctx = x, .now = now, .alter = alter, .drop = drop }, "", 0);
    }

    fn given(ctx: *anyopaque) *Held {
        return @ptrCast(@alignCast(ctx));
    }

    fn drop(ctx: *anyopaque) void {
        const x = given(ctx);
        x.changed.drop();
        x.of.all().given.give(x);
    }

    fn now(ctx: *anyopaque, a: Allocator) error{OutOfMemory}!?Values.Now {
        const x = given(ctx);
        const checked = x.of.checked.?.checked;
        checked.ref();
        errdefer checked.unref();
        return .{ .value = try copied(a, x.value), .can_set = x.changed.table != null, .can_resize = true, .checked = checked };
    }

    fn alter(ctx: *anyopaque, edit: *const Values.Edit) void {
        const x = given(ctx);
        const f = x.changed;
        if (f.table == null) return;
        x.value = edit.apply(x.arena.allocator(), x.value) catch return;
        const d = x.value.unit.decl(x.value.decl().?);
        f.table.?.call(f.self, .{ .type = .{ .name = .from(d.name), .hash = d.hash }, .value = @ptrCast(x.value.ptr) });
    }
};

/// Like `Wraith.Api.show`.
pub fn show(p: *PluginDrawers, ui: Ui.View, value: Skry.AnyStruct, changed: Changed) void {
    const x = held: {
        const at = value.value orelse break :held null;
        const seen = p.checked orelse break :held null;
        const t = seen.unit.findStruct(seen.variant, value.type.name.slice(), value.type.hash) orelse break :held null;
        break :held dyn.Value.at(t.unit, t.variant, t.type, @ptrCast(@constCast(at)));
    } orelse return changed.drop();
    Held.start(p, ui, x, changed) catch p.say("out of memory to show a value", .{});
}

/// Skips pointers that can't be followed.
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

/// Call once none of the plugin's code is running.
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
