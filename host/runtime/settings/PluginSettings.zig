//! `Wraith.Settings` for one plugin, with its own `Saved` structs and its dependencies'.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Tasks = @import("../Tasks.zig");
const Providers = @import("../Providers.zig");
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

/// Its own, as what it provides.
provides: []const *Providers.Item = &.{},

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
        return o.settings.watch(.{ .one = .{ .of = o, .function = f } });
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
pub const Heard = union(enum) {
    one: struct { of: *Object, function: Changed },
    any: Tasks.Work,

    pub fn call(h: Heard, _: @TypeOf(.{})) void {
        switch (h) {
            .one => |x| {
                const now = x.of.snapshot();
                defer now.unref();
                x.function.table.?.call(x.function.self, @ptrCast(now.value.ptr));
            },
            .any => |f| f.call(.{}),
        }
    }

    /// Whether it hears of `g`, or of plugins coming and going for null.
    pub fn isOf(g: ?*const Declared.Group, h: *const Heard) bool {
        return switch (h.*) {
            .one => |x| x.of.group == g,
            .any => true,
        };
    }

    pub fn drop(h: Heard) void {
        switch (h) {
            .one => |x| x.function.drop(),
            .any => |f| f.drop(),
        }
    }
};

fn watch(o: *PluginSettings, heard: Heard) Skry.Owned {
    return o.store.watches.add(o.store.a, o.things, heard) catch {
        heard.drop();
        return .none;
    };
}

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(o: *PluginSettings) void {
    const a = o.store.a;
    o.objects.deinit(a);
    o.withdraw();
    if (o.declares) o.store.remove(o.sees[0]);
    a.free(o.sees);
}

/// Lists its own as provided.
fn provide(o: *PluginSettings) error{OutOfMemory}!void {
    if (!o.declares or o.things.id.len == 0) return;
    const all = &o.things.display.providers;
    const groups = o.sees[0].declared.groups;
    const items = try o.store.a.alloc(*Providers.Item, groups.len);
    errdefer o.store.a.free(items);
    var made: usize = 0;
    errdefer for (items[0..made]) |x| all.free(x);
    for (groups, items) |*g, *x| {
        x.* = (try all.make(o.things, .{ .kind = .settings, .name = g.name })).?;
        made += 1;
    }
    for (items) |x| all.put(x);
    o.provides = items;
    if (items.len > 0) all.moved();
}

fn withdraw(o: *PluginSettings) void {
    if (o.provides.len == 0) return;
    const all = &o.things.display.providers;
    for (o.provides) |x| all.remove(x);
    o.store.a.free(o.provides);
    o.provides = &.{};
    all.moved();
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
    o.provide() catch o.say("out of memory to list its settings as provided", .{});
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
    return o.keyIn(name[0..dot], name[dot + 1 ..]);
}

/// As `keyNamed`, for `field` of the settings called `group`.
pub fn keyIn(o: *const PluginSettings, group: []const u8, field: []const u8) ?Store.Key {
    _, const g = o.groupNamed(group) orelse return null;
    const f = g.field(field) orelse return null;
    return if (f.as.kind == .keys) .{ .group = g, .field = f } else null;
}

// `Wraith.Settings`

pub fn of(o: *PluginSettings, T: Skry.TypeId) Setting {
    return if (o.objects.get(o.store.a, o, T)) |x| .{ .self = x, .table = &Object.table } else .{ .self = o, .table = &Object.nothing };
}

pub fn list(o: *PluginSettings) skry.ConstSlice(W.SettingGroup) {
    const a = Answers.fresh() catch return .empty;
    return .from(o.store.list(a) catch return .empty);
}

pub fn set(o: *PluginSettings, name: W.SettingName, value: W.SettingValue) W.SettingError {
    return o.change(name, .{ .value = value });
}

pub fn reset(o: *PluginSettings, name: W.SettingName) W.SettingError {
    return o.change(name, .reset);
}

pub fn setScope(o: *PluginSettings, name: W.SettingName, scope: W.SettingScope) W.SettingError {
    return o.change(name, .{ .scope = scope });
}

fn change(o: *PluginSettings, name: W.SettingName, to: Store.Change) W.SettingError {
    return .from(o.store.change(name, to));
}

pub fn disable(o: *PluginSettings, name: W.SettingName, why: []const u8) Skry.Owned {
    return .from(o.store.disable(o.things, name, why) catch |err| {
        if (err == error.OutOfMemory) o.say("out of memory to disable {s}", .{name.setting.slice()});
        return .none;
    });
}

pub fn changed(o: *PluginSettings, heard: Tasks.Work) Skry.Owned {
    return o.watch(.{ .any = heard });
}
