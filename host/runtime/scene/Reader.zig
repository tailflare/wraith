//! How a plugin reads and writes a game component, by `map` or `At`. Cached values are read once, live ones every frame.

const std = @import("std");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const wraith = @import("wraith");
const Live = @import("Live.zig");
const list = @import("../collections/list.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Difference = @import("Difference.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const rt = @import("skry_rt_zig");

const Reader = @This();

thing: Things.Thing,
scene: *Scene,
handle: *PluginScene.Handle,
how: How,

// Under the scene's lock

/// Entities with the component.
attached: std.array_hash_map.Auto(W.EntityId, Place) = .empty,

/// Entities whose cached values need reading.
wanted: std.array_hash_map.Auto(W.EntityId, void) = .empty,

/// Entities whose cached values came from this.
gave: std.array_hash_map.Auto(W.EntityId, void) = .empty,

/// The tick it was last asked in, so it's asked once in each.
asked: u64 = 0,

/// The entities it's asked about, the slots of live ones, and whether each had a value. Game thread only.
of: std.ArrayList(W.EntityId) = .empty,

slots: std.ArrayList(u32) = .empty,
had: std.ArrayList(bool) = .empty,

/// The cached values it read, and what each is held as. Game thread only.
into: std.array_list.Aligned(u8, .@"16") = .empty,

held: std.ArrayList(Held) = .empty,

/// What one read cached value becomes: as it was, none, or a value to hold, then held.
const Held = union(enum) { same, none, read, value: *Stored };

pub const How = union(enum) {
    mapped: struct {
        read: Things.Callback(Read),

        /// Null if it can't be set.
        put: ?Things.Callback(Put),

        /// Null puts held edits on by the rules.
        edit: ?Things.Callback(Edit),
    },

    /// The address of the component itself, from its `At`.
    there: usize,
};

const Place = struct {
    /// For live values, in a frame.
    slot: u32,

    read_only: bool,
};

const Read = struct {
    function: PluginScene.Read,

    /// Reads each of `of` into `into`, `stride` apart. `had` says which have a value.
    const Asked = struct {
        of: []const W.EntityId,
        had: []bool,
        into: [*]u8,
        stride: usize = 0,

        /// Each one's address, or the first one's if it's null.
        slots: ?[]const u32 = null,

        fn at(x: *const Asked, i: usize) [*]u8 {
            return if (x.slots) |all| x.into + all[i] * x.stride else x.into;
        }
    };

    pub fn call(r: Read, args: struct { Asked }) void {
        const x = args[0];
        for (x.of, x.had, 0..) |e, *had, i| had.* = r.function.table.?.call(r.function.self, e, @ptrCast(x.at(i)));
    }

    pub fn drop(r: Read) void {
        r.function.drop();
    }
};

const Put = struct {
    function: PluginScene.Write,

    pub fn call(p: Put, args: struct { W.EntityId, *const anyopaque, *W.SceneError }) void {
        args[2].* = p.function.table.?.call(p.function.self, args[0], @ptrCast(args[1]));
    }

    pub fn drop(p: Put) void {
        p.function.drop();
    }
};

const Edit = struct {
    function: PluginScene.Edit,

    pub fn call(e: Edit, args: struct { W.EntityId, [*]u8, [*]const u8, [*]const u8 }) void {
        e.function.table.?.call(e.function.self, args[0], @ptrCast(args[1]), @ptrCast(args[2]), @ptrCast(args[3]));
    }

    pub fn drop(e: Edit) void {
        e.function.drop();
    }
};

/// Owns `read`, `put` and `edit`, which may be null, once made.
pub fn map(handle: *PluginScene.Handle, read: PluginScene.Read, put: PluginScene.Write, edit_: PluginScene.Edit) error{ OutOfMemory, Closing, Taken }!Skry.Owned {
    const things = handle.of.things;
    var how: How = .{ .mapped = .{
        .read = .init(things, .{ .function = read }),
        .put = if (put.table != null) .init(things, .{ .function = put }) else null,
        .edit = if (edit_.table != null) .init(things, .{ .function = edit_ }) else null,
    } };
    return .from(create(handle, how) catch |err| {
        how.mapped.read.forget();
        if (how.mapped.put) |*p| p.forget();
        if (how.mapped.edit) |*e| e.forget();
        return err;
    });
}

/// Reads it directly at its `At`, until its plugin unloads.
pub fn there(handle: *PluginScene.Handle) error{ OutOfMemory, Closing, Taken }!void {
    _ = try create(handle, .{ .there = 0 });
}

fn create(handle: *PluginScene.Handle, how: How) error{ OutOfMemory, Closing, Taken }!*Reader {
    const things = handle.of.things;
    const s = handle.of.scene;
    const x = try s.a.create(Reader);
    errdefer s.a.destroy(x);
    // Its holder's reference, and the scene's
    x.* = .{
        .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) },
        .scene = s,
        .handle = handle,
        .how = how,
    };
    s.lock.lock();
    defer s.lock.unlock();
    if (handle.mapped != null) return error.Taken;
    try s.readers.ensureUnusedCapacity(s.a, 1);
    try things.addProviding(&x.thing, .{ .kind = .reads, .name = handle.kind.name });
    s.readers.appendAssumeCapacity(x);
    handle.mapped = x;
    if (x.isPlugins()) handle.kind.written_by += 1;
    s.moved();
    return x;
}

/// Whether `entity`'s can be set. Under the scene's lock.
pub fn writes(x: *const Reader, entity: W.EntityId) bool {
    const can = switch (x.how) {
        .mapped => |*m| m.put != null,
        .there => true,
    };
    return can and !(x.attached.get(entity) orelse return false).read_only;
}

/// Whether it's a plugin's other than the host's, and writes.
fn isPlugins(x: *const Reader) bool {
    const can = switch (x.how) {
        .mapped => |*m| m.put != null,
        .there => true,
    };
    return can and x.thing.things.id.len > 0;
}

pub fn isLive(x: *const Reader) bool {
    return x.handle.component.kind == .live;
}

fn live(x: *const Reader) *Live {
    return &x.handle.kind.live;
}

pub fn drop(x: *Reader) void {
    x.thing.drop();
}

/// `entity`, which is there, has one. Under the scene's lock.
pub fn attach(x: *Reader, entity: W.EntityId, read_only: bool) error{OutOfMemory}!void {
    const s = x.scene;
    const was = try x.attached.getOrPut(s.a, entity);
    if (was.found_existing) {
        was.value_ptr.read_only = read_only;
        return;
    }
    errdefer _ = x.attached.swapRemove(entity);
    was.value_ptr.* = .{ .slot = if (x.isLive()) try x.live().slotOf(s.a, entity) else 0, .read_only = read_only };
    if (x.isLive()) {
        if (!s.livesIn(x.handle.kind, entity, x)) s.heard(x.handle.kind.name, entity, true);
        s.moved();
    }
    x.want(entity);
}

fn lost(x: *Reader) void {
    x.scene.log.print(.err, x.thing.things.id, "out of memory to read {s}", .{x.handle.component.name});
}

/// It's not attached now. Under the scene's lock.
pub fn forget(x: *Reader, entity: W.EntityId) void {
    const s = x.scene;
    if (!x.attached.swapRemove(entity)) return;
    _ = x.wanted.swapRemove(entity);
    if (x.isLive()) {
        x.live().release(entity);
        if (!s.livesIn(x.handle.kind, entity, x)) s.heard(x.handle.kind.name, entity, false);
        s.moved();
    } else if (x.gave.swapRemove(entity)) s.take(x.handle.kind, entity);
}

/// Reads cached values that are needed. On the game thread, holding a reference.
pub fn ask(x: *Reader) error{OutOfMemory}!void {
    const s = x.scene;
    const c = &x.handle.component;
    {
        s.lock.lock();
        defer s.lock.unlock();
        x.of.clearRetainingCapacity();
        try x.of.ensureTotalCapacity(s.a, x.wanted.count());
        for (x.wanted.keys()) |e| if (x.attached.contains(e)) x.of.appendAssumeCapacity(e);
        x.wanted.clearRetainingCapacity();
    }
    const n = x.of.items.len;
    if (n == 0) return;
    const stride = std.mem.alignForward(usize, x.size(), 16);
    try x.into.resize(s.a, stride * n);
    try x.had.resize(s.a, n);
    try x.slots.resize(s.a, n);
    try x.held.resize(s.a, n);
    @memset(x.into.items, 0);
    @memset(x.had.items, false);
    for (x.slots.items, 0..) |*slot, i| slot.* = @intCast(i);
    x.call(.{ .of = x.of.items, .had = x.had.items, .into = x.into.items.ptr, .stride = stride, .slots = x.slots.items });
    // Unchanged ones aren't copied, as they're read each update something asks
    {
        s.lock.lock();
        defer s.lock.unlock();
        for (x.of.items, x.had.items, x.held.items, 0..) |one, had, *to, i| {
            to.* = if (!had) .none else .read;
            if (!had or !x.gave.contains(one)) continue;
            const given = x.handle.kind.values.get(one) orelse continue;
            if (given.holds(x.handle.at(x.into.items.ptr + i * stride))) to.* = .same;
        }
    }
    defer for (x.held.items) |h| if (h == .value) h.value.unref();
    for (x.held.items, 0..) |*to, i| if (to.* == .read) {
        to.* = if (x.handle.kind.hold(c, x.handle.at(x.into.items.ptr + i * stride))) |v| .{ .value = v } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => .none,
        };
    };
    s.lock.lock();
    defer s.lock.unlock();
    // Over since
    if (std.mem.findScalar(*Reader, s.readers.items, x) == null) return;
    for (x.of.items, x.held.items) |one, h| {
        if (h == .same or !x.attached.contains(one)) continue;
        const made: ?*Stored = if (h == .value) h.value else null;
        if (made != null) try x.gave.put(s.a, one, {}) else if (!x.gave.swapRemove(one)) continue;
        try s.give(x.handle.kind, one, made);
    }
}

/// Picks which live values to read: recently used ones, or all if `whole`. Under the scene's lock.
pub fn take(x: *Reader, whole: bool) error{OutOfMemory}!void {
    const s = x.scene;
    x.of.clearRetainingCapacity();
    x.slots.clearRetainingCapacity();
    try x.of.ensureTotalCapacity(s.a, x.attached.count());
    try x.slots.ensureTotalCapacity(s.a, x.attached.count());
    for (x.attached.keys(), x.attached.values()) |e, at| {
        if (!whole and !x.live().isRead(at.slot)) continue;
        x.of.appendAssumeCapacity(e);
        x.slots.appendAssumeCapacity(at.slot);
    }
}

/// Has the plugin read `of` directly into `f`.
pub fn readInto(x: *Reader, f: *Live.Frame) error{OutOfMemory}!void {
    const c = &x.handle.component;
    std.debug.assert(c.unit.mem(c.type, c.variant).alignment <= 16);
    errdefer x.had.clearRetainingCapacity();
    try x.had.resize(x.scene.a, x.of.items.len);
    @memset(x.had.items, false);
    // Another version of it, from a newer plugin, doesn't fit in this one
    if (!f.rooms.isFor(c.lists)) return;
    const n = x.size();
    const all = f.bytes.items.ptr;
    for (x.slots.items) |slot| {
        @memset(all[slot * f.stride ..][0..n], 0);
        f.rooms.open(slot, c.lists, all + slot * f.stride);
    }
    x.call(.{ .of = x.of.items, .had = x.had.items, .into = all, .stride = f.stride, .slots = x.slots.items });
    for (x.slots.items) |slot| f.rooms.shut(slot, c.lists, all + slot * f.stride);
}

fn call(x: *Reader, asked: Read.Asked) void {
    if (x.how == .mapped) return x.how.mapped.read.call(.{asked});
    const at = x.address();
    for (asked.had, 0..) |*had, i| had.* = at != 0 and os.memory.readSafe(at, asked.at(i)[0..x.size()]);
}

/// Its current address, or 0 if it has none.
fn address(x: *Reader) usize {
    const where = x.handle.component.at.?;
    return x.handle.of.game.find(where.name, where.text, &x.how.there);
}

/// The biggest a value it reads can be.
pub fn size(x: *const Reader) usize {
    const c = &x.handle.component;
    return @intCast(c.unit.mem(c.type, c.variant).size);
}

/// What it read into `f` is there. Under the scene's lock.
pub fn place(x: *Reader, f: *Live.Frame) void {
    const c = &x.handle.component;
    if (x.had.items.len != x.of.items.len) return;
    for (x.of.items, x.slots.items, x.had.items) |one, slot, had| {
        if (!had) continue;
        f.entries.items[slot] = .{ .entity = one, .of = c };
    }
}

/// Reads one value into `to`, on this thread. False if it has none. Needs a reference.
pub fn readOne(x: *Reader, one: W.EntityId, h: *const PluginScene.Handle, to: [*]u8) error{OutOfMemory}!bool {
    var buffer: [1024]u8 align(16) = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&buffer, x.scene.a);
    var arena: std.heap.ArenaAllocator = .init(first.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const value = try Stored.converted(a, try x.now(a, one) orelse return false, &h.component) orelse return false;
    try h.give(value, to);
    return true;
}

/// The game's value right now, read on this thread. Null if it has none. Needs a reference.
pub fn now(x: *Reader, a: std.mem.Allocator, one: W.EntityId) error{OutOfMemory}!?dyn.Value {
    const c = &x.handle.component;
    const value = try dyn.fill.make(a, c.unit, c.variant, c.type);
    for (c.lists) |f| {
        const l = try a.create(list.List);
        l.* = .{ .a = a, .size = f.size };
        f.in(value.ptr).* = l.object();
    }
    var had = [1]bool{false};
    x.call(.{ .of = &.{one}, .had = &had, .into = value.ptr });
    return if (had[0]) value else null;
}

/// Has the plugin write `value`, on this thread. Errors are explained to `by`. Needs a reference.
pub fn write(x: *Reader, entity: W.EntityId, value: dyn.Value, by: rt.Runtime) (error{OutOfMemory} || W.SceneError.Error)!void {
    var buffer: [512]u8 align(16) = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&buffer, x.scene.a);
    var arena: std.heap.ArenaAllocator = .init(first.allocator());
    defer arena.deinit();
    const to = try Stored.converted(arena.allocator(), value, &x.handle.component) orelse return rt.explain(by, error.Failed, "{s} is another version, which can't be converted", .{x.handle.component.name});
    if (x.how == .there) {
        const c = &x.handle.component;
        const had = try dyn.fill.make(arena.allocator(), c.unit, c.variant, c.type);
        const at = x.address();
        if (at == 0 or !os.memory.readSafe(at, had.ptr[0..@intCast(had.size())])) return rt.explain(by, error.Failed, "it's gone right now", .{});
        return change(had, to, @ptrFromInt(at)) catch rt.explain(by, error.Failed, "{s} can't be written, its layout isn't supported", .{c.name});
    }
    var result: W.SceneError = .Failed;
    x.how.mapped.put.?.call(.{ entity, to.ptr, &result });
    result.check() catch |err| {
        const why = rt.explanation(x.thing.things.tasks.runtime, err);
        return rt.explain(by, err, "{s}", .{if (why.len > 0) why else "its plugin couldn't, and gave no reason"});
    };
}

/// `value` moved as far as from `was` to `set`, by its plugin's `edit` or the rules.
pub fn edit(x: *Reader, a: std.mem.Allocator, entity: W.EntityId, value: dyn.Value, was: dyn.Value, set: dyn.Value) error{OutOfMemory}!dyn.Value {
    const e = switch (x.how) {
        .mapped => |*m| if (m.edit) |*e| e else null,
        .there => null,
    } orelse return Difference.of(a, value, was, set);
    const c = &x.handle.component;
    // Lists are read only
    if (c.lists.len > 0) return Difference.of(a, value, was, set);
    const out = try dyn.fill.make(a, c.unit, c.variant, c.type);
    const n: usize = @intCast(out.size());
    @memcpy(out.ptr[0..n], value.ptr[0..n]);
    e.call(.{ entity, out.ptr, was.ptr, set.ptr });
    return out;
}

/// Writes only the fields of `to` that differ from `was`, leaving padding alone.
fn change(was: dyn.Value, to: dyn.Value, at: [*]u8) dyn.Value.Error!void {
    const u = was.unit;
    switch (u.resolved(was.type)) {
        .array => return for (0..@intCast(@min(try was.len(), try to.len()))) |i| try changeIn(was, try was.element(i), try to.element(i), at),
        .decl => |d| if (u.decl(d).kind == .@"struct") {
            if (try was.base()) |base| try change(base, (try to.base()).?, at);
            return for (try was.fields(), 0..) |*f, i| {
                if (f.type != null and f.only.contains(was.variant)) try changeIn(was, try was.field(@intCast(i)), try to.field(@intCast(i)), at);
            };
        },
        else => {},
    }
    const n: usize = @intCast(was.size());
    if (!std.mem.eql(u8, was.ptr[0..n], to.ptr[0..n])) @memcpy(at[0..n], to.ptr[0..n]);
}

/// Of one part of `whole`, which is at `at` in the game.
fn changeIn(whole: dyn.Value, was: dyn.Value, to: dyn.Value, at: [*]u8) dyn.Value.Error!void {
    return change(was, to, at + (@intFromPtr(was.ptr) - @intFromPtr(whole.ptr)));
}

fn from(t: *Things.Thing) *Reader {
    return @alignCast(@fieldParentPtr("thing", t));
}

/// Its values are removed with it.
fn end(t: *Things.Thing) void {
    const x = from(t);
    const s = x.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        x.handle.mapped = null;
        if (x.isPlugins()) x.handle.kind.written_by -= 1;
        s.moved();
        _ = s.readers.orderedRemove(std.mem.findScalar(*Reader, s.readers.items, x).?);
        if (x.isLive()) {
            for (x.attached.keys()) |e| {
                x.live().release(e);
                if (!s.livesIn(x.handle.kind, e, x)) s.heard(x.handle.kind.name, e, false);
            }
            if (x.attached.count() > 0) s.moved();
            // The newest frame has what it read
            x.live().clear(s.epoch.load(.acquire));
        } else {
            for (x.gave.keys()) |e| s.take(x.handle.kind, e);
            // Another that reads it may have what this had
            for (s.readers.items) |other| if (other.handle.kind == x.handle.kind) for (x.gave.keys()) |e| other.want(e);
        }
        x.gave.clearRetainingCapacity();
        x.attached.clearRetainingCapacity();
        x.wanted.clearRetainingCapacity();
    }
    switch (x.how) {
        .mapped => |*m| {
            m.read.end();
            if (m.put) |*p| p.end();
            if (m.edit) |*e| e.end();
        },
        .there => {},
    }
    t.unref();
}

/// Reads `entity`'s cached value again, if it's attached. Call with the scene's lock held.
pub fn want(x: *Reader, entity: W.EntityId) void {
    if (x.isLive() or !x.attached.contains(entity)) return;
    x.wanted.put(x.scene.a, entity, {}) catch return x.lost();
    x.scene.is_asking.store(true, .release);
}

fn destroy(t: *Things.Thing) void {
    const x = from(t);
    const a = x.scene.a;
    x.attached.deinit(a);
    x.wanted.deinit(a);
    x.gave.deinit(a);
    x.of.deinit(a);
    x.slots.deinit(a);
    x.had.deinit(a);
    x.into.deinit(a);
    x.held.deinit(a);
    a.destroy(x);
}
