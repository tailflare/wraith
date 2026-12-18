//! Plugins to pick from: the catalog's, those installed by hand and built-ins. Installing, updating and uninstalling them.

const std = @import("std");
const W = @import("wraith").Wraith;
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Plugins = @This();

m: *Model,
all: Cached(W.PluginListing, "Wraith.PluginListing") = .{},
asking: bool = false,
show: Show = .yours,
find: std.ArrayList(u8) = .empty,

/// The ids being installed, updated or uninstalled, with "" for every update.
busy: std.ArrayList([]const u8) = .empty,

/// The plugin asking whether to uninstall it and those that need it, or empty.
warning: std.ArrayList(u8) = .empty,

pub const Show = enum { yours, installed, updates, all };

pub fn deinit(p: *Plugins) void {
    p.all.clear();
    p.find.deinit(p.m.a);
    p.warning.deinit(p.m.a);
    for (p.busy.items) |id| p.m.a.free(id);
    p.busy.deinit(p.m.a);
}

pub fn joined(p: *Plugins) void {
    p.asking = false;
    p.ask();
}

pub fn ask(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    if (p.asking) return;
    p.asking = true;
    p.m.calls.askQuietly(d.available(.from(null)), p, heard);
}

fn heard(p: *Plugins, answer: ?Calls.Answer(@TypeOf(C.Daemon.available(undefined, undefined)))) void {
    p.asking = false;
    p.all.set(p.m.a, p.m.unit, (answer orelse return).slice());
    p.m.changed();
}

pub fn listingOf(p: *const Plugins, id: []const u8) ?*const W.PluginListing {
    for (p.all.items) |*l| if (std.mem.eql(u8, l.id.slice(), id)) return l;
    return null;
}

/// Whether the catalog has a newer version than the one installed.
pub fn hasUpdate(l: *const W.PluginListing) bool {
    if (l.builtin or l.byHand) return false;
    const have = l.installed.optional() orelse return false;
    const now = std.SemanticVersion.parse(have) catch return !std.mem.eql(u8, have, l.version.slice());
    const next = std.SemanticVersion.parse(l.version.slice()) catch return false;
    return next.order(now) == .gt;
}

pub fn updates(p: *const Plugins) usize {
    var n: usize = 0;
    for (p.all.items) |*l| n += @intFromBool(hasUpdate(l));
    return n;
}

pub fn setShow(p: *Plugins, show: Show) void {
    p.show = show;
    p.m.changed();
}

pub fn setFind(p: *Plugins, text: []const u8) void {
    p.m.write(&p.find, text);
    p.m.changed();
}

/// Those `show` and `find` pick, built-ins and essentials apart.
pub fn picked(p: *const Plugins, a: std.mem.Allocator, essentials: bool) error{OutOfMemory}![]const *const W.PluginListing {
    var out: std.ArrayList(*const W.PluginListing) = .empty;
    for (p.all.items) |*l| {
        if ((l.builtin or l.essential) != essentials) continue;
        if (!essentials and !switch (p.show) {
            .yours => l.yours > 0 or l.installed.optional() != null,
            .installed => l.installed.optional() != null,
            .updates => hasUpdate(l),
            .all => true,
        }) continue;
        if (p.find.items.len > 0 and !matches(l, p.find.items)) continue;
        try out.append(a, l);
    }
    return out.items;
}

fn matches(l: *const W.PluginListing, text: []const u8) bool {
    for ([_]?[]const u8{ l.title.slice(), l.id.slice(), l.summary.optional(), l.author.optional() }) |field| {
        if (std.ascii.findIgnoreCase(field orelse continue, text) != null) return true;
    }
    return false;
}

pub fn isBusy(p: *const Plugins, id: []const u8) bool {
    for (p.busy.items) |x| if (std.mem.eql(u8, x, id) or x.len == 0) return true;
    return false;
}

const Busy = struct {
    p: *Plugins,
    id: []const u8,

    fn start(p: *Plugins, id: []const u8) ?Busy {
        if (p.isBusy(id)) return null;
        const copy = p.m.a.dupe(u8, id) catch return null;
        p.busy.append(p.m.a, copy) catch {
            p.m.a.free(copy);
            return null;
        };
        p.m.changed();
        return .{ .p = p, .id = copy };
    }

    fn end(b: Busy) void {
        const p = b.p;
        for (p.busy.items, 0..) |x, i| if (x.ptr == b.id.ptr) {
            _ = p.busy.orderedRemove(i);
            break;
        };
        p.m.a.free(b.id);
        p.asking = false;
        p.ask();
        p.m.game.askListed();
        p.m.changed();
    }

    fn changed(b: Busy, _: ?Calls.Answer(@TypeOf(C.Daemon.installPlugin(undefined, undefined, undefined)))) void {
        b.end();
    }
};

pub fn install(p: *Plugins, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id) orelse return;
    _ = p.m.calls.ask(d.installPlugin(.from(b.id), .from(null)), b, Busy.changed);
}

/// Plugin `id`, or every one with "".
pub fn update(p: *Plugins, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id) orelse return;
    _ = p.m.calls.ask(d.updatePlugins(.from(if (id.len == 0) null else b.id)), b, Busy.changed);
}

/// Asks first about uninstalling it.
pub fn warn(p: *Plugins, id: []const u8) void {
    p.m.write(&p.warning, id);
    p.m.changed();
}

pub fn unwarn(p: *Plugins) void {
    p.warning.clearRetainingCapacity();
    p.m.changed();
}

pub fn uninstall(p: *Plugins, id: []const u8) void {
    p.warning.clearRetainingCapacity();
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id) orelse return;
    _ = p.m.calls.ask(d.uninstallPlugin(.from(b.id)), b, Busy.changed);
}
