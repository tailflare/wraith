//! A plugin's `Wraith.Collections.Lists`.

const std = @import("std");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const ByType = @import("../ByType.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Things = @import("../Things.zig");
const list = @import("list.zig");
const Skry = wraith.Skry;

const PluginLists = @This();

things: *Things,

/// What its code sees, its plugin's.
checked: ?PluginSkry.Checked.Seen = null,

/// For `items`.
a: std.mem.Allocator,
items: ByType.ByType(PluginLists, Item) = .{},

/// A list item, of which only the size is known.
const Item = struct {
    size: usize,

    pub fn make(p: *PluginLists, T: Skry.TypeId, why: *[]const u8) ByType.Error!Item {
        const seen, const t = try ByType.typeIn(p.checked, T, why);
        if (!dyn.copy.plain(seen.unit, t)) return ByType.failed(why, "it has more than plain data");
        const m = seen.unit.mem(t, seen.variant);
        if (m.alignment > list.alignment.toByteUnits()) return ByType.failed(why, "it's aligned to more than 16 bytes");
        return .{ .size = @intCast(m.size) };
    }
};

/// A list the plugin made.
const Made = struct {
    /// First, as its table takes that.
    list: list.List,
    thing: Things.Thing,

    const table = list.List.tableWith(drop);

    fn of(t: *Things.Thing) *Made {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn drop(self: ?*anyopaque) callconv(.c) void {
        const l: *list.List = @ptrCast(@alignCast(self));
        const m: *Made = @alignCast(@fieldParentPtr("list", l));
        m.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const m = of(t);
        m.list.deinit();
        list.gpa.destroy(m);
    }
};

pub fn deinit(p: *PluginLists) void {
    p.items.deinit(p.a);
}

pub fn say(p: *PluginLists, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(p.a, "a list of " ++ fmt, args) catch return;
    defer p.a.free(text);
    if (p.things.api.table != null) p.things.api.log().write(.err, .from(text));
}

pub fn make(p: *PluginLists, T: Skry.TypeId) list.Any {
    const item = p.items.get(p.a, p, T) orelse return .none;
    const m = list.gpa.create(Made) catch return .none;
    // Its holder's reference, and what lists it
    m.* = .{ .list = .{ .a = list.gpa, .size = item.size }, .thing = .{ .things = p.things, .end = Made.end, .destroy = Made.destroy, .refs = .init(2) } };
    p.things.add(&m.thing) catch {
        Made.destroy(&m.thing);
        return .none;
    };
    return .{ .self = &m.list, .table = &Made.table };
}

test {
    _ = list;
}
