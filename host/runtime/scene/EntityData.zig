//! What a plugin keeps of entities, each in memory of its own that never moves. Only that plugin sees it.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const Tree = @import("Tree.zig");
const typeIn = @import("../ByType.zig").typeIn;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const EntityData = @This();

thing: Things.Thing,
scene: *Scene,

/// Its function has no table until `removed`.
gone: Things.Callback(Gone),

/// Its type's.
size: usize,

alignment: std.mem.Alignment,

/// For `all`. Taken inside the scene's, never around it.
lock: os.sync.RwLock = .{},

all: std.array_hash_map.Auto(W.EntityId, [*]u8) = .empty,

/// What `each` and `removed` take.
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
    // Its holder's reference
    x.* = .{
        .thing = .{ .things = p.things, .end = end, .destroy = destroy },
        .scene = s,
        .gone = .init(p.things, .{ .function = .none }),
        .size = @intCast(m.size),
        .alignment = .fromByteUnits(@intCast(@max(m.alignment, 1))),
    };
    errdefer x.gone.forget();
    s.lock.lock();
    defer s.lock.unlock();
    try s.data.ensureUnusedCapacity(s.a, 1);
    try p.things.add(&x.thing);
    s.data.appendAssumeCapacity(x);
    return x;
}

const Data = W.EntityData(Skry.AnyValue);

/// For its plugin, whatever its type.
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
    // What removes the entity looks for its data after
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

/// With no lock held, as it calls the plugin.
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

/// The last first, so one that's removed only moves one that's been called with.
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

/// One whose entity isn't in `tree`. Under the scene's lock.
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

/// Its plugin's told of each.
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
    x.scene.a.destroy(x);
}
