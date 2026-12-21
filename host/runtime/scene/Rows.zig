//! A query's open rows, one per entity. Memory is reused.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Component = @import("Component.zig");
const Field = @import("../settings/Field.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Rows = @This();

thing: Things.Thing,
scene: *Scene,
shape: *const Shape,
rate: W.Rate,

/// For each of `shape`'s fields. Under the scene's lock.
seen: []Shape.Seen,

/// For `given`, `ready` and what follows.
lock: os.sync.Mutex = .{},

/// The last result of `all`, and the newest one.
given: Buffer = .{},
ready: Buffer = .{},
fresh: bool = false,
changes: u32 = 0,

// Under the scene's lock

building: Buffer = .{},

/// For components converted from another version.
arena: std.heap.ArenaAllocator,
made_at: ?u64 = null,

/// The plugin's struct for a query.
pub const Shape = struct {
    unit: *const Unit,
    variant: usize,
    size: usize,
    fields: []const Part,

    pub const Part = struct {
        offset: usize,
        what: union(enum) { entity, component: Wanted },
    };

    pub const Wanted = struct {
        kind: *Scene.Kind,
        component: Component,

        /// The field's full type, if it's optional.
        optional: ?Unit.TypeId,

        /// The component's size, and for an optional, the whole field's and where its flag is.
        size: usize,
        whole: usize,
        flag: ?usize,
    };

    /// Caches whether a component's type matches the query's, as checking is slow. Under the scene's lock.
    pub const Seen = struct { unit: ?*const Unit = null, type: Unit.TypeId = undefined, same: bool = false };

    /// Makes a query from the struct `t`. On failure, `why` has the reason.
    pub fn of(a: Allocator, scene: *Scene, source: Component.Source, t: Unit.TypeId, why: *[]const u8) error{ OutOfMemory, Failed }!Shape {
        const u = source.unit;
        const d = switch (u.resolved(t)) {
            .decl => |d| u.decl(d),
            else => return failed(why, "a query needs a struct"),
        };
        if (d.kind != .@"struct") return failed(why, "a query needs a struct");
        const layout = d.layout[source.variant] orelse return failed(why, "its struct isn't on this platform");
        var parts: std.ArrayList(Part) = .empty;
        var required = false;
        for (d.kind.@"struct".fields, 0..) |*f, i| {
            const ft = f.type orelse continue;
            if (!f.only.contains(source.variant)) continue;
            const offset = for (layout.fields) |p| {
                if (p.field == i) break p.offset;
            } else continue;
            if (Field.isEntity(u, ft)) {
                try parts.append(a, .{ .offset = @intCast(offset), .what = .entity });
                continue;
            }
            const optional = switch (u.resolved(ft)) {
                .optional => true,
                else => false,
            };
            const inner = if (optional) u.resolved(ft).optional else ft;
            const c = try Component.of(a, source, inner) orelse return failed(why, try std.fmt.allocPrint(a, "its field {s} isn't a component or an Entity", .{f.name}));
            if (!c.is_plain) return failed(why, try std.fmt.allocPrint(a, "{s} has text or lists, which queries don't support yet", .{c.name}));
            required = required or !optional;
            const size: usize = @intCast(u.mem(inner, source.variant).size);
            try parts.append(a, .{ .offset = @intCast(offset), .what = .{ .component = .{
                .kind = try scene.kindNamed(c.name),
                .component = c,
                .optional = if (optional) ft else null,
                .size = size,
                .whole = @intCast(u.mem(ft, source.variant).size),
                .flag = if (optional and !u.nullable(inner)) size else null,
            } } });
        }
        if (!required) return failed(why, "it needs a component that isn't optional");
        return .{ .unit = u, .variant = source.variant, .size = @intCast(layout.size), .fields = parts.items };
    }

    fn failed(why: *[]const u8, said: []const u8) error{Failed} {
        why.* = said;
        return error.Failed;
    }
};

/// Rows of one size, as many as `count`.
const Buffer = struct {
    bytes: []align(16) u8 = &.{},
    count: usize = 0,

    fn add(b: *Buffer, a: Allocator, size: usize) error{OutOfMemory}![]u8 {
        const last = (b.count + 1) * size;
        if (last > b.bytes.len) {
            const more = try a.alignedAlloc(u8, .@"16", @max(last * 2, 4096));
            @memcpy(more[0 .. b.count * size], b.bytes[0 .. b.count * size]);
            a.free(b.bytes);
            b.bytes = more;
        }
        b.count += 1;
        return b.bytes[last - size .. last];
    }

    fn deinit(b: *Buffer, a: Allocator) void {
        a.free(b.bytes);
    }
};

pub fn create(scene: *Scene, things: *Things, shape: *const Shape, rate: W.Rate) error{ OutOfMemory, Closing }!*Rows {
    const x = try scene.a.create(Rows);
    errdefer scene.a.destroy(x);
    const seen = try scene.a.alloc(Shape.Seen, shape.fields.len);
    errdefer scene.a.free(seen);
    @memset(seen, .{});
    // Its holder's reference, and the scene's
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .scene = scene, .shape = shape, .rate = rate, .seen = seen, .arena = .init(scene.a) };
    scene.lock.lock();
    defer scene.lock.unlock();
    try scene.queries.ensureUnusedCapacity(scene.a, 1);
    try things.add(&x.thing);
    scene.queries.appendAssumeCapacity(x);
    for (shape.fields) |f| switch (f.what) {
        .component => |w| w.kind.queried += 1,
        .entity => {},
    };
    return x;
}

pub fn drop(x: *Rows) void {
    x.thing.drop();
}

/// The newest rows. Any thread.
pub fn all(x: *Rows) []const u8 {
    x.lock.lock();
    defer x.lock.unlock();
    if (x.fresh) std.mem.swap(Buffer, &x.given, &x.ready);
    x.fresh = false;
    return x.given.bytes[0 .. x.given.count * x.shape.size];
}

pub fn count(x: *Rows) usize {
    x.lock.lock();
    defer x.lock.unlock();
    return x.given.count;
}

pub fn changed(x: *Rows) u32 {
    x.lock.lock();
    defer x.lock.unlock();
    return x.changes;
}

/// Made again from what the scene has, if it's time, after an update. Under the scene's lock.
pub fn make(x: *Rows, now: u64) void {
    if (x.rate == .second) if (x.made_at) |at| if (now -% at < std.time.ns_per_s) return;
    x.made_at = now;
    _ = x.arena.reset(.retain_capacity);
    const s = x.scene;
    // Start with the required component that the fewest entities have
    var by: ?*Scene.Kind = null;
    for (x.shape.fields) |f| switch (f.what) {
        .component => |w| if (w.optional == null and (by == null or countOf(w.kind) < countOf(by.?))) {
            by = w.kind;
        },
        .entity => {},
    };
    x.building.count = 0;
    const k = by orelse return;
    var values = k.values.each();
    var live = k.live.each();
    while (if (k.isLive()) if (live.next()) |one| one[0] else null else if (values.next()) |one| one[0] else null) |e| {
        if (!s.tree.has(e)) continue;
        const row = x.building.add(s.a, x.shape.size) catch return s.log.print(.err, x.thing.things.id, "out of memory to query the scene", .{});
        @memset(row, 0);
        const whole = for (x.shape.fields, x.seen) |*f, *seen| {
            if (!x.put(f, seen, row, e)) break false;
        } else true;
        if (!whole) x.building.count -= 1;
    }
    x.lock.lock();
    defer x.lock.unlock();
    std.mem.swap(Buffer, &x.building, &x.ready);
    x.fresh = true;
    x.changes +%= 1;
}

/// The value of one of `e`'s fields. False if a required one is missing.
fn put(x: *Rows, f: *const Shape.Part, seen: *Shape.Seen, row: []u8, e: W.EntityId) bool {
    const at = row[f.offset..];
    const w = switch (f.what) {
        .entity => {
            @memcpy(at[0..@sizeOf(W.EntityId)], std.mem.asBytes(&e));
            return true;
        },
        .component => |*w| w,
    };
    const c = &w.component;
    const found: ?dyn.Value = if (w.kind.isLive()) if (w.kind.live.read(e)) |one| one.value else null else if (w.kind.values.get(e)) |one| one.value else null;
    if (w.optional != null) {
        if (found == null) {
            @memset(at[0..w.whole], 0);
            return true;
        }
        if (w.flag) |i| at[i] = 1;
    }
    const had = found orelse return false;
    if (seen.unit != had.unit or seen.type != had.type) seen.* = .{ .unit = had.unit, .type = had.type, .same = Stored.alike(.{ .unit = had.unit, .variant = had.variant, .type = had.type }, .{ .unit = c.unit, .variant = c.variant, .type = c.type }) };
    const value = if (seen.same) had else (Stored.converted(x.arena.allocator(), had, c) catch return false) orelse return false;
    @memcpy(at[0..w.size], value.ptr[0..w.size]);
    return true;
}

fn countOf(k: *const Scene.Kind) usize {
    return if (k.isLive()) k.live.count() else k.values.count();
}

fn from(t: *Things.Thing) *Rows {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn end(t: *Things.Thing) void {
    const x = from(t);
    const s = x.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.queries.orderedRemove(std.mem.findScalar(*Rows, s.queries.items, x).?);
        for (x.shape.fields) |f| switch (f.what) {
            .component => |w| w.kind.queried -= 1,
            .entity => {},
        };
    }
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const x = from(t);
    const a = x.scene.a;
    x.given.deinit(a);
    x.ready.deinit(a);
    x.building.deinit(a);
    a.free(x.seen);
    x.arena.deinit();
    a.destroy(x);
}
