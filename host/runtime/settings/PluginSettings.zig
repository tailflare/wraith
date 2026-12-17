//! `Wraith.Settings` for one plugin, with its own `Saved` structs and its dependencies'.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Declared = @import("Declared.zig");
const Store = @import("Store.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginSettings = @This();

store: *Store,
things: *Things,

/// Its own first, then its dependencies'. Valid while it's loaded.
sees: []const *Store.Entry = &.{},

/// Whether the first of `sees` is its own.
declares: bool = false,

/// A plugin's hold on its settings.
objects: ByType.ByType(PluginSettings, Object) = .{},

/// Any type's, as every one has the same table.
const Setting = W.Setting(Skry.AnyValue);
const Changed = @typeInfo(@TypeOf(Setting.changed)).@"fn".param_types[1].?;

/// What a `Setting`'s data pointer is.
pub const Object = struct {
    settings: *PluginSettings,
    entry: *Store.Entry,
    group: *Declared.Group,

    const table: Setting.Table = .{ .get = get, .set = set_, .changed = changed_ };

    /// The table for ones that failed, whose `get` changes nothing.
    const nothing: Setting.Table = .{ .get = getNothing, .set = setNothing, .changed = changedNothing };

    pub fn make(o: *PluginSettings, T: Skry.TypeId, why: *[]const u8) ByType.Error!Object {
        const e, const g = o.groupNamed(T.name.slice()) orelse return ByType.failed(why, "it isn't Saved by this plugin or one it depends on");
        _ = try ByType.named(g.declared.unit, T, why);
        return .{ .settings = o, .entry = e, .group = g };
    }

    fn getNothing(_: ?*anyopaque, _: *Skry.AnyValue) callconv(.c) void {}

    fn setNothing(_: ?*anyopaque, _: *const Skry.AnyValue) callconv(.c) void {}

    fn changedNothing(_: ?*anyopaque, f: Changed) callconv(.c) Skry.Owned {
        f.drop();
        return .none;
    }

    fn given(self: ?*anyopaque) *Object {
        return @ptrCast(@alignCast(self));
    }

    /// Its text and lists in this task's answers.
    fn get(self: ?*anyopaque, out: *Skry.AnyValue) callconv(.c) void {
        const now = given(self).snapshot();
        defer now.unref();
        const to = @as([*]u8, @ptrCast(out))[0..@intCast(now.value.size())];
        @memset(to, 0);
        const a = Answers.fresh() catch return;
        const made = dyn.copy.copy(a, now.value, .{}) catch return;
        @memcpy(to, made.value.ptr[0..to.len]);
    }

    fn set_(self: ?*anyopaque, value: *const Skry.AnyValue) callconv(.c) void {
        const o = given(self);
        const g = o.group;
        o.settings.store.set(o.entry, g, .at(g.declared.unit, g.declared.variant, g.type, @ptrCast(@constCast(value)))) catch |err| o.settings.say("can't change {s}: {t}", .{ g.name, err });
    }

    fn changed_(self: ?*anyopaque, f: Changed) callconv(.c) Skry.Owned {
        const o = given(self);
        return Watch.create(o.settings, o, .{ .one = f }) catch {
            f.drop();
            return .none;
        };
    }

    fn snapshot(o: *const Object) *Declared.Snapshot {
        const s = o.settings.store;
        s.lock.lock();
        defer s.lock.unlock();
        o.group.value.ref();
        return o.group.value;
    }
};

/// What hears a change: of one group, or of any.
const Heard = union(enum) {
    one: Changed,
    any: Tasks.Work,

    pub fn call(h: Heard, args: struct { ?*Declared.Snapshot }) void {
        switch (h) {
            .one => |f| f.table.?.call(f.self, @ptrCast(args[0].?.value.ptr)),
            .any => |f| f.call(.{}),
        }
    }

    pub fn drop(h: Heard) void {
        switch (h) {
            inline else => |f| f.drop(),
        }
    }
};

/// Something that hears changes, in a task of its plugin's, one at a time.
pub const Watch = struct {
    thing: Things.Thing,
    store: *Store,

    /// What it hears, null for any.
    of: ?*Object,
    heard: Things.Callback(Heard),

    // Under the store's lock
    again: bool = false,
    telling: bool = false,

    fn create(o: *PluginSettings, one: ?*Object, heard: Heard) error{ OutOfMemory, Closing }!Skry.Owned {
        const s = o.store;
        const w = try s.a.create(Watch);
        errdefer s.a.destroy(w);
        // Its holder's reference, and that of whatever lists it
        w.* = .{ .thing = .{ .things = o.things, .end = end, .destroy = destroy, .refs = .init(2) }, .store = s, .of = one, .heard = .init(o.things, heard) };
        errdefer w.heard.forget();
        s.lock.lock();
        defer s.lock.unlock();
        try s.watches.ensureUnusedCapacity(s.a, 1);
        try o.things.add(&w.thing);
        s.watches.appendAssumeCapacity(w);
        return .from(w);
    }

    pub fn drop(w: *Watch) void {
        w.thing.drop();
    }

    /// Under the store's lock.
    pub fn tell(w: *Watch) void {
        w.again = true;
        if (w.telling) return;
        w.thing.ref();
        w.telling = w.thing.things.tasks.serve(w, run);
        if (!w.telling) w.thing.unref();
    }

    fn run(w: *Watch) void {
        defer w.thing.unref();
        while (w.next()) |now| {
            defer if (now) |x| x.unref();
            w.heard.call(.{now});
        }
    }

    /// Its group's new value, if it should be called again.
    fn next(w: *Watch) ??*Declared.Snapshot {
        w.store.lock.lock();
        defer w.store.lock.unlock();
        w.telling = w.again;
        w.again = false;
        if (!w.telling) return null;
        const one = w.of orelse return @as(?*Declared.Snapshot, null);
        one.group.value.ref();
        return one.group.value;
    }

    fn of_(t: *Things.Thing) *Watch {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const w = of_(t);
        {
            w.store.lock.lock();
            defer w.store.lock.unlock();
            _ = w.store.watches.orderedRemove(std.mem.indexOfScalar(*Watch, w.store.watches.items, w).?);
        }
        w.heard.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const w = of_(t);
        const a = w.store.a;
        a.destroy(w);
    }
};

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(o: *PluginSettings) void {
    const a = o.store.a;
    o.objects.deinit(a);
    if (o.declares) o.store.remove(o.sees[0]);
    a.free(o.sees);
}

/// Adds its `Saved` structs, with the ones from `depends`.
pub fn see(o: *PluginSettings, declared: ?*Declared, depends: []const *const PluginSettings) error{OutOfMemory}!void {
    const a = o.store.a;
    errdefer if (declared) |d| if (!o.declares) d.destroy();
    var seen: std.ArrayList(*Store.Entry) = .empty;
    errdefer seen.deinit(a);
    try seen.ensureTotalCapacity(a, depends.len);
    for (depends) |d| if (d.declares) seen.appendAssumeCapacity(d.sees[0]);
    const sees = try a.alloc(*Store.Entry, seen.items.len + @intFromBool(declared != null));
    errdefer a.free(sees);
    if (declared) |d| {
        o.declares = true;
        errdefer o.declares = false;
        sees[0] = try o.store.add(d);
    }
    @memcpy(sees[sees.len - seen.items.len ..], seen.items);
    seen.deinit(a);
    o.sees = sees;
}

pub fn say(o: *const PluginSettings, comptime fmt: []const u8, args: anytype) void {
    o.store.log.print(.err, o.things.id, fmt, args);
}

fn groupNamed(o: *const PluginSettings, name: []const u8) ?struct { *Store.Entry, *Declared.Group } {
    for (o.sees) |e| if (e.declared.group(name)) |g| return .{ e, g };
    return null;
}

/// The key at `name`, like `Example.Keys.hide`.
pub fn keyNamed(o: *const PluginSettings, name: []const u8) ?Store.Key {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    _, const g = o.groupNamed(name[0..dot]) orelse return null;
    const f = g.field(name[dot + 1 ..]) orelse return null;
    return if (f.as.kind == .keys) .{ .group = g, .field = f } else null;
}

// `Wraith.Settings`

pub fn of(o: *PluginSettings, T: Skry.TypeId) Setting {
    return if (o.objects.get(o.store.a, o, T)) |x| .{ .self = x, .table = &Object.table } else .{ .self = o, .table = &Object.nothing };
}

pub fn list(o: *PluginSettings) Skry.Promise(skry.Slice(W.SettingGroup)) {
    return o.store.list();
}

pub fn set(o: *PluginSettings, name: W.SettingName, value: W.SettingValue) Skry.Promise(W.SettingError) {
    return o.store.changing(name, .{ .value = value });
}

pub fn reset(o: *PluginSettings, name: W.SettingName) Skry.Promise(W.SettingError) {
    return o.store.changing(name, .reset);
}

pub fn setScope(o: *PluginSettings, name: W.SettingName, scope: W.SettingScope) Skry.Promise(W.SettingError) {
    return o.store.changing(name, .{ .scope = scope });
}

pub fn changed(o: *PluginSettings, heard: Tasks.Work) Skry.Owned {
    return Watch.create(o, null, .{ .any = heard }) catch {
        heard.drop();
        return .none;
    };
}
