//! Plugins' own `[Locates]` attributes, like Unity's `Unity`: found in the plugins using them by the plugin declaring
//! them, through `Plugins.locate`. Wraith's `At`, `Managed` and `ManagedOffset` are the host's own, in `Lifetime.setLocators`.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Plugin = @import("Plugin.zig");
const PluginSkry = @import("PluginSkry.zig");
const SkryTypes = @import("types/SkryTypes.zig");
const Things = @import("Things.zig");
const atomic = os.atomic;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Unit = lang.Unit;

const gpa = usage.heap.named("locating");

/// A slot's value for something that wasn't found, so it isn't looked for again.
const missing = 1;

/// What a `[Locates]` attribute's generated `setLocator` takes, in every language.
const Locate = *const fn (context: ?*anyopaque, name: [*:0]const u8, where: *const anyopaque, slot: *usize) callconv(.c) usize;

const SetLocator = *const fn (context: ?*anyopaque, locate: Locate) callconv(.c) void;

/// Every plugin finding an attribute, and every plugin whose code asks, under `lock`. There's only one game.
var lock: os.sync.Mutex = .{};
var finders: std.ArrayList(*Finder) = .empty;
var asking: std.ArrayList(*Plugin) = .empty;

/// A plugin finding one of its own attributes, until it drops it or stops.
const Finder = struct {
    thing: Things.Thing,
    plugin: *Plugin,

    /// Its full name, a copy.
    attribute: []const u8,

    by: Things.Callback(W.DeclFinder),

    /// What it found, put back to 0 as it ends, so it's found again.
    found: std.ArrayList(Found) = .empty,

    const Found = struct { user: *Plugin, slot: *usize };

    pub fn drop(f: *Finder) void {
        f.thing.drop();
    }

    fn of(t: *Things.Thing) *Finder {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const f = of(t);
        // First, as a running call can add to `found`
        f.by.end();
        lock.lock();
        defer lock.unlock();
        _ = finders.orderedRemove(std.mem.indexOfScalar(*Finder, finders.items, f).?);
        for (f.found.items) |x| atomic.store(usize, x.slot, 0, .monotonic);
        f.found.clearAndFree(gpa);
    }

    fn destroy(t: *Things.Thing) void {
        const f = of(t);
        gpa.free(f.attribute);
        gpa.destroy(f);
    }
};

/// One attribute a plugin's code asks for. Its generated code has it as its locator's context.
pub const Asked = struct {
    plugin: *Plugin,

    /// The attribute's full name, held by the plugin's unit.
    attribute: []const u8,

    /// Already logged that nothing finds it.
    said: atomic.Value(bool) = .init(false),

    /// Slots of what wasn't found, under `lock`, looked for again once a plugin starts finding it.
    missed: std.ArrayList(*usize) = .empty,
};

/// `Plugins.locate`: has `plugin` find `attribute` for every plugin using it. Null if it isn't the plugin's own, or another finds it.
pub fn add(plugin: *Plugin, things: *Things, attribute: []const u8, by: W.DeclFinder) ?*Finder {
    if (by.table == null or !declares(plugin, attribute)) return null;
    const f = gpa.create(Finder) catch return null;
    f.* = .{ .thing = .{ .things = things, .end = Finder.end, .destroy = Finder.destroy }, .plugin = plugin, .attribute = undefined, .by = .init(things, by) };
    f.attribute = gpa.dupe(u8, attribute) catch {
        f.by.forget();
        gpa.destroy(f);
        return null;
    };
    lock.lock();
    defer lock.unlock();
    const taken = for (finders.items) |x| {
        if (std.mem.eql(u8, x.attribute, attribute)) break true;
    } else false;
    if (taken) {
        plugin.host.log.print(.warn, plugin.id, "can't find {s}, as another plugin does", .{attribute});
    } else if (finders.ensureUnusedCapacity(gpa, 1)) |_| {
        if (things.add(&f.thing)) |_| {
            finders.appendAssumeCapacity(f);
            again(f);
            return f;
        } else |_| {}
    } else |_| {}
    f.by.forget();
    gpa.free(f.attribute);
    gpa.destroy(f);
    return null;
}

/// What was missed before `f` started finding it is looked for again. Under `lock`.
fn again(f: *Finder) void {
    for (asking.items) |p| for (p.lifetime.asked.items) |x| {
        if (!std.mem.eql(u8, x.attribute, f.attribute) or !uses(x.plugin, f.plugin)) continue;
        for (x.missed.items) |slot| atomic.store(usize, slot, 0, .monotonic);
        x.missed.clearAndFree(gpa);
        x.said.store(false, .monotonic);
    };
}

/// Whether `user` can use what `finder` finds: it's the same plugin or one it depends on.
fn uses(user: *Plugin, finder: *Plugin) bool {
    return user == finder or std.mem.indexOfScalar(*Plugin, user.depends, finder) != null;
}

/// Whether `attribute` is a `[Locates]` attribute in `plugin`'s own Skry, not a library's.
fn declares(plugin: *Plugin, attribute: []const u8) bool {
    const seen = plugin.lifetime.managed.checked orelse return false;
    const u = seen.unit;
    const d = u.decl(u.find(attribute) orelse return false);
    if (d.kind != .attribute or !d.kind.attribute.locates) return false;
    return u.files[d.source.file].library == null;
}

/// Sets each of its library's `[Locates]` attributes, but Wraith's own, to be found by whichever plugin finds it.
pub fn ask(plugin: *Plugin, library: anytype, asked: *std.ArrayList(*Asked)) void {
    const seen = plugin.lifetime.managed.checked orelse return;
    const u = seen.unit;
    for (u.decls, 0..) |d, i| {
        if (d.kind != .attribute or !d.kind.attribute.locates) continue;
        if (isWraiths(d.name)) continue;
        var name: std.ArrayList(u8) = .empty;
        defer name.deinit(gpa);
        name.print(gpa, "{s}_set_locator\x00", .{d.name}) catch return;
        std.mem.replaceScalar(u8, name.items, '.', '_');
        const set = library.find(SetLocator, @ptrCast(name.items.ptr)) orelse continue;
        const x = gpa.create(Asked) catch return;
        x.* = .{ .plugin = plugin, .attribute = u.decl(@fromBackingInt(@intCast(i))).name };
        asked.append(gpa, x) catch {
            gpa.destroy(x);
            return;
        };
        set(x, located);
    }
    lock.lock();
    defer lock.unlock();
    if (asked.items.len > 0 and std.mem.indexOfScalar(*Plugin, asking.items, plugin) == null) asking.append(gpa, plugin) catch {};
}

/// Wraith's own `[Locates]` attributes, which `Lifetime.setLocators` sets.
pub fn isWraiths(name: []const u8) bool {
    for ([_][]const u8{ "Wraith.At", "Wraith.Managed", "Wraith.ManagedOffset" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Its library's going: what was found for it is forgotten, each finder that found any told, and what it asked with freed.
pub fn forget(plugin: *Plugin, asked: *std.ArrayList(*Asked)) void {
    var told: std.ArrayList(*Finder) = .empty;
    defer told.deinit(gpa);
    {
        lock.lock();
        defer lock.unlock();
        for (finders.items) |f| {
            var found = false;
            var i: usize = 0;
            while (i < f.found.items.len) {
                const x = f.found.items[i];
                if (x.user != plugin) {
                    i += 1;
                    continue;
                }
                atomic.store(usize, x.slot, 0, .monotonic);
                _ = f.found.swapRemove(i);
                found = true;
            }
            if (found) if (told.append(gpa, f)) |_| f.thing.ref() else |_| {};
        }
        if (std.mem.indexOfScalar(*Plugin, asking.items, plugin)) |i| _ = asking.swapRemove(i);
        if (asking.items.len == 0) asking.clearAndFree(gpa);
        if (finders.items.len == 0) finders.clearAndFree(gpa);
    }
    for (told.items) |f| {
        if (f.by.enter()) {
            defer f.by.leave();
            f.by.invokeMethod("forget", .{skry.String.from(plugin.id)});
        }
        f.thing.unref();
    }
    for (asked.items) |x| {
        x.missed.deinit(gpa);
        gpa.destroy(x);
    }
    asked.clearAndFree(gpa);
}

/// The Skry of plugin `id`, if its code asks for one of these, held till `unref`.
pub fn checkedOf(id: []const u8) ?PluginSkry.Checked.Seen {
    lock.lock();
    defer lock.unlock();
    for (asking.items) |p| if (std.mem.eql(u8, p.id, id)) {
        const seen = p.lifetime.managed.checked orelse return null;
        seen.checked.ref();
        return seen;
    };
    return null;
}

/// The generated code's locator, on whatever thread first calls `name`.
fn located(context: ?*anyopaque, name: [*:0]const u8, where: *const anyopaque, slot: *usize) callconv(.c) usize {
    const x: *Asked = @ptrCast(@alignCast(context.?));
    const decl = std.mem.span(name);
    const f = finderFor(x, slot) orelse {
        if (!x.said.swap(true, .monotonic)) x.plugin.host.log.print(.warn, x.plugin.id, "can't find {s} yet, as no plugin it depends on finds {s}", .{ decl, x.attribute });
        return 0;
    };
    defer f.thing.unref();
    // Not yet, so the slot's left to be looked in again
    const at = find(x, f, decl, where) orelse return 0;
    lock.lock();
    defer lock.unlock();
    // It may have ended while it looked
    if (std.mem.indexOfScalar(*Finder, finders.items, f) == null) return at;
    if (at == 0) {
        x.missed.append(gpa, slot) catch {};
        atomic.store(usize, slot, missing, .monotonic);
        return 0;
    }
    f.found.append(gpa, .{ .user = x.plugin, .slot = slot }) catch return at;
    atomic.store(usize, slot, at, .monotonic);
    return at;
}

/// The plugin finding `x`'s attribute, if it's `x`'s or one it depends on, with a reference. With none, `slot` is
/// missed till one starts.
fn finderFor(x: *Asked, slot: *usize) ?*Finder {
    lock.lock();
    defer lock.unlock();
    for (finders.items) |f| {
        if (!std.mem.eql(u8, f.attribute, x.attribute) or !uses(x.plugin, f.plugin)) continue;
        f.thing.ref();
        return f;
    }
    x.missed.append(gpa, slot) catch {};
    atomic.store(usize, slot, missing, .monotonic);
    return null;
}

fn find(x: *Asked, f: *Finder, decl: []const u8, where: *const anyopaque) ?usize {
    const log = x.plugin.host.log;
    const seen = x.plugin.lifetime.managed.checked orelse {
        log.print(.err, x.plugin.id, "can't find {s}, as its Skry isn't checked", .{decl});
        return 0;
    };
    const u = seen.unit;
    const id = u.find(decl) orelse {
        log.print(.err, x.plugin.id, "can't find {s}, as it's private to its file", .{decl});
        return 0;
    };
    const d = u.decl(id);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var found: W.Located = .{ .plugin = .from(x.plugin.id), .decl = .from(decl), .params = .empty, .result = undefined };
    const described = switch (d.kind) {
        .function => |fun| SkryTypes.located(arena.allocator(), u, seen.variant, fun.signature, &found),
        .static => |s| SkryTypes.locatedStatic(arena.allocator(), u, seen.variant, s.type, &found),
        else => {
            log.print(.err, x.plugin.id, "can't find {s}, as only functions and statics are found by {s}", .{ decl, f.plugin.id });
            return 0;
        },
    };
    described catch |err| {
        log.print(.err, x.plugin.id, "can't find {s}, as its types can't be described: {t}", .{ decl, err });
        return 0;
    };
    if (!f.by.enter()) return null;
    defer f.by.leave();
    const at = f.by.invokeMethod("locate", .{ found, where }).get() orelse return null;
    if (at == 0) log.print(.debug, x.plugin.id, "{s} can't find {s}", .{ f.plugin.id, decl });
    return at;
}
