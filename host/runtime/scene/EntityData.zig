//! A plugin's private data for entities, each in memory that never moves.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Names = @import("../game/Names.zig");
const PluginScene = @import("PluginScene.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const Tree = @import("Tree.zig");
const said = @import("../types/said.zig");
const typeIn = @import("../ByType.zig").typeIn;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Allocator = std.mem.Allocator;

const EntityData = @This();

thing: Things.Thing,
scene: *Scene,

/// Empty until `removed` sets it.
gone: Things.Callback(Gone),

/// In `seen`, which it has a reference to.
type: lang.Unit.TypeId,

seen: PluginSkry.Checked.Seen,

/// In full.
name: []const u8,

size: usize,

alignment: std.mem.Alignment,

/// Guards `all`. Taken inside the scene's lock, never around it.
lock: os.sync.RwLock = .{},

all: std.array_hash_map.Auto(W.EntityId, [*]u8) = .empty,

pub const Function = @typeInfo(@TypeOf(Data.each)).@"fn".param_types[1].?;

const Gone = struct {
    function: Function,

    pub fn call(g: Gone, args: struct { W.EntityId, *Skry.AnyValue }) void {
        g.function.table.?.call(g.function.self, args[0], args[1]);
    }

    pub fn drop(g: Gone) void {
        g.function.drop();
    }
};

pub fn create(p: *PluginScene, T: Skry.TypeId, why: *[]const u8) error{ OutOfMemory, Failed, Closing }!*EntityData {
    const s = p.scene;
    const seen, const t = try typeIn(p.checked, T, why);
    const m = seen.unit.mem(t, seen.variant);
    const x = try s.a.create(EntityData);
    errdefer s.a.destroy(x);
    x.* = .{
        .thing = .{ .things = p.things, .end = end, .destroy = destroy },
        .scene = s,
        .gone = .init(p.things, .{ .function = .none }),
        .type = t,
        .seen = seen,
        // The unit's copy, as the plugin can unload first
        .name = seen.unit.decl(seen.unit.find(T.name.slice()).?).name,
        .size = @intCast(m.size),
        .alignment = .fromByteUnits(@intCast(@max(m.alignment, 1))),
    };
    errdefer x.gone.forget();
    s.lock.lock();
    defer s.lock.unlock();
    try s.data.ensureUnusedCapacity(s.a, 1);
    try p.things.add(&x.thing);
    seen.checked.ref();
    s.data.appendAssumeCapacity(x);
    return x;
}

const Data = W.EntityData(Skry.AnyValue);

pub fn given(x: *EntityData) Data {
    return .{ .self = x, .table = &table };
}

const table: Data.Table = .{ .Owned = .{ .drop = Table.drop }, .add = Table.add, .get = Table.get, .remove = Table.remove, .removed = Table.removed, .each = Table.each };

const Table = struct {
    fn of(self: ?*anyopaque) *EntityData {
        return @ptrCast(@alignCast(self));
    }

    fn drop(self: ?*anyopaque) callconv(.c) void {
        of(self).thing.drop();
    }

    fn add(self: ?*anyopaque, entity: W.EntityId, data: *const Skry.AnyValue) callconv(.c) W.SceneError {
        return .from(of(self).put(entity, data));
    }

    fn get(self: ?*anyopaque, entity: W.EntityId) callconv(.c) ?*Skry.AnyValue {
        return of(self).find(entity);
    }

    fn remove(self: ?*anyopaque, entity: W.EntityId) callconv(.c) void {
        of(self).remove(entity);
    }

    fn removed(self: ?*anyopaque, work: Function) callconv(.c) void {
        of(self).tellRemoved(work);
    }

    fn each(self: ?*anyopaque, work: Function) callconv(.c) void {
        of(self).each(work);
    }
};

fn put(x: *EntityData, entity: W.EntityId, data: *const Skry.AnyValue) W.SceneError.Error!void {
    const s = x.scene;
    const by = x.thing.things.tasks.runtime;
    const at = s.a.rawAlloc(x.size, x.alignment, @returnAddress()) orelse return rt.explain(by, error.Failed, "out of memory", .{});
    errdefer x.free(at);
    @memcpy(at[0..x.size], @as([*]const u8, @ptrCast(data))[0..x.size]);
    // Removing an entity drops it before looking for its data
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity)) return rt.explain(by, error.NotFound, "no entity {d}", .{@backingInt(entity)});
    x.lock.lock();
    defer x.lock.unlock();
    const slot = x.all.getOrPut(s.a, entity) catch return rt.explain(by, error.Failed, "out of memory", .{});
    if (slot.found_existing) return rt.explain(by, error.Failed, "entity {d} has one already", .{@backingInt(entity)});
    slot.value_ptr.* = at;
}

fn find(x: *EntityData, entity: W.EntityId) ?*Skry.AnyValue {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return @ptrCast(x.all.get(entity) orelse return null);
}

fn tellRemoved(x: *EntityData, work: Function) void {
    {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.gone.func.function.table == null) {
            x.gone.func.function = work;
            return;
        }
    }
    work.drop();
    x.scene.log.print(.err, x.thing.things.id, "what runs as data's removed was said already", .{});
}

/// Call with no lock held, as it calls the plugin.
pub fn remove(x: *EntityData, entity: W.EntityId) void {
    // `end` waits for this
    if (!x.gone.enter()) return;
    defer x.gone.leave();
    const at = at: {
        x.lock.lock();
        defer x.lock.unlock();
        break :at (x.all.fetchSwapRemove(entity) orelse return).value;
    };
    if (x.gone.func.function.table != null) x.gone.call(.{ entity, @as(*Skry.AnyValue, @ptrCast(at)) });
    x.free(at);
}

/// Backwards, so removing one doesn't move the rest.
fn each(x: *EntityData, work: Function) void {
    defer work.drop();
    var i: usize = std.math.maxInt(usize);
    while (true) {
        const entity, const at = one: {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            i = @min(i, x.all.count());
            if (i == 0) return;
            i -= 1;
            break :one .{ x.all.keys()[i], x.all.values()[i] };
        };
        work.table.?.call(work.self, entity, @ptrCast(at));
    }
}

pub fn has(x: *EntityData, entity: W.EntityId) bool {
    return x.find(entity) != null;
}

/// Call with the scene's lock held. Text is copied to `a`.
pub fn figures(x: *EntityData, a: Allocator) error{OutOfMemory}!W.DataFigures {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return .{ .type = .from(try a.dupe(u8, x.name)), .plugin = .from(try a.dupe(u8, x.thing.things.id)), .bytes = @intCast(x.size), .entities = .from(try a.dupe(W.EntityId, x.all.keys())) };
}

/// A copy to describe once no lock is held.
pub const Copy = struct {
    type: []const u8,
    plugin: []const u8,
    value: dyn.Value,
    seen: PluginSkry.Checked.Seen,

    /// What it points to may be gone, which is fine.
    pub fn say(x: Copy, a: Allocator, names: *Names) error{OutOfMemory}!W.DataInfo {
        var out: std.Io.Writer.Allocating = .init(a);
        said.write(a, &out.writer, x.value, names) catch return error.OutOfMemory;
        return .{ .type = .from(x.type), .plugin = .from(x.plugin), .value = .from(out.written()) };
    }

    pub fn deinit(x: Copy) void {
        x.seen.checked.unref();
    }
};

/// In `a`. Call with the scene's lock held. The plugin may be changing it, so it can be part old.
pub fn copyOf(x: *EntityData, a: Allocator, entity: W.EntityId) error{OutOfMemory}!?Copy {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const at = x.all.get(entity) orelse return null;
    const u = x.seen.unit;
    const value = try dyn.fill.make(a, u, x.seen.variant, x.type);
    @memcpy(value.ptr[0..x.size], at[0..x.size]);
    const plugin = try a.dupe(u8, x.thing.things.id);
    const name = try a.dupe(u8, x.name);
    x.seen.checked.ref();
    return .{ .type = name, .plugin = plugin, .value = value, .seen = x.seen };
}

/// One whose entity isn't in `tree`. Call with the scene's lock held.
pub fn lost(x: *EntityData, tree: *const Tree) ?W.EntityId {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return for (x.all.keys()) |e| {
        if (!tree.has(e)) break e;
    } else null;
}

fn free(x: *EntityData, at: [*]u8) void {
    x.scene.a.rawFree(at[0..x.size], x.alignment, @returnAddress());
}

fn end(t: *Things.Thing) void {
    const x = t.as(EntityData);
    const s = x.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.data.orderedRemove(std.mem.findScalar(*EntityData, s.data.items, x).?);
    }
    while (true) {
        const entity = entity: {
            x.lock.lockShared();
            defer x.lock.unlockShared();
            break :entity x.all.keys()[std.math.sub(usize, x.all.count(), 1) catch break];
        };
        x.remove(entity);
    }
    x.gone.end();
}

fn destroy(t: *Things.Thing) void {
    const x = t.as(EntityData);
    x.all.deinit(x.scene.a);
    x.seen.checked.unref();
    x.scene.a.destroy(x);
}
