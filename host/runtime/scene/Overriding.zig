//! Puts bone and blend shape overrides over what the game wrote, and remembers them, as the game may not write again each frame. Posing allocates nothing.

const std = @import("std");
const list = @import("../collections/list.zig");
const math = @import("lib_math");
const wraith = @import("wraith");
const Applying = @import("Applying.zig");
const blending = @import("blending.zig");
const Component = @import("Component.zig");
const posing = @import("posing.zig");
const Reader = @import("Reader.zig");
const rt = @import("skry_rt_zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Allocator = std.mem.Allocator;
const Mat4d = math.Mat4d;
const W = wraith.Wraith;

const Overriding = @This();

/// Writes to remember, as Unreal swaps between arrays.
const most = 4;

/// How close a value must be to one we put to count as it, for rounding.
const same = 1e-5;

const What = enum { bones, weights };

/// By entity. Under the scene's lock.
all: std.array_hash_map.Auto(Applying.Key, *One) = .empty,

/// One entity's bones or weights. While busy, its round has it.
const One = struct {
    by: *Applying,

    bones: Last(Mat4d) = .{},
    weights: Last(f64) = .{},

    /// Rounds left to restore each array, once its override is gone.
    left: u32 = most,

    /// Edits are in the game, and come off later.
    is_on: bool = false,

    is_busy: bool = false,

    /// Its entity was removed while it was busy.
    is_gone: bool = false,

    /// Already logged why it couldn't be put.
    is_said: bool = false,

    fn destroy(x: *One, a: Allocator) void {
        x.bones.deinit(a);
        x.weights.deinit(a);
        a.destroy(x);
    }
};

fn Last(comptime T: type) type {
    return struct {
        const Self = @This();

        game: std.ArrayList(T) = .empty,

        /// NaN where nothing was changed.
        puts: [most]std.ArrayList(T) = @splat(.empty),

        at: usize = 0,

        fn deinit(x: *Self, a: Allocator) void {
            x.game.deinit(a);
            for (&x.puts) |*p| p.deinit(a);
        }

        /// Forgets everything if the count changed.
        fn fit(x: *Self, a: Allocator, n: usize) error{OutOfMemory}!void {
            if (x.game.items.len == n) return;
            try x.game.resize(a, n);
            for (&x.puts) |*p| try p.resize(a, n);
            for (&x.puts) |*p| @memset(p.items, unset(T));
        }

        /// The game's value if `now` is one we put, or null if it's already the game's.
        fn gamesOf(x: *const Self, i: usize, now: T) ?T {
            for (&x.puts) |*p| if (isSame(p.items[i], now)) return x.game.items[i];
            return null;
        }

        fn next(x: *Self) void {
            x.at = (x.at + 1) % most;
        }

        fn put(x: *Self, i: usize, to: ?T) void {
            x.puts[x.at].items[i] = to orelse unset(T);
        }

        fn wasPut(x: *const Self, i: usize) bool {
            const p = x.puts[x.at].items[i];
            return !std.math.isNan(if (T == f64) p else p.m[0]);
        }
    };
}

fn unset(comptime T: type) T {
    return if (T == f64) std.math.nan(f64) else .{ .m = @splat(std.math.nan(f64)) };
}

fn isSame(a: anytype, b: @TypeOf(a)) bool {
    if (@TypeOf(a) == f64) return @abs(a - b) <= same * @max(1, @abs(b));
    for (a.m, b.m) |x, y| if (!(@abs(x - y) <= same * @max(1, @abs(y)))) return false;
    return true;
}

pub fn deinit(o: *Overriding, a: Allocator) void {
    for (o.all.values()) |x| x.destroy(a);
    o.all.deinit(a);
}

fn kindOf(s: *const Scene, what: What) *Scene.Kind {
    return if (what == .bones) s.poses else s.weighings;
}

pub fn putAll(s: *Scene, d: *Applying, g: *Applying.Going) error{OutOfMemory}!void {
    for (std.enums.values(What)) |what| for (try wanted(s, d, g, what)) |e| {
        const x = try open(s, d, what, e) orelse continue;
        defer close(s, what, e, x);
        try put(s, d, g.arena.allocator(), what, e, x);
    }
}

pub fn takeAll(s: *Scene, d: *Applying, g: *Applying.Going) error{OutOfMemory}!void {
    const a = g.arena.allocator();
    var on: std.ArrayList(Applying.Key) = .empty;
    {
        s.lock.lock();
        defer s.lock.unlock();
        for (s.overriding.all.keys(), s.overriding.all.values()) |key, x| if (x.by == d and x.is_on and !x.is_busy and g.has(key.entity)) {
            try on.append(a, key);
            x.is_busy = true;
            x.is_on = false;
        }
    }
    for (on.items) |key| {
        const what: What = if (key.kind == s.poses) .bones else .weights;
        const x = s.overriding.all.get(key).?;
        defer close(s, what, key.entity, x);
        try take(s, d, a, what, key.entity, x);
    }
}

/// Whether any of `x`'s overrides is on. Call with the scene's lock held.
pub fn isOn(o: *const Overriding, d: *const Applying, x: *const Reader) bool {
    return for (o.all.keys(), o.all.values()) |key, y| {
        if (y.by == d and y.is_on and key.kind == x.handle.kind and x.attached.contains(key.entity)) break true;
    } else false;
}

/// Call with the scene's lock held.
pub fn forget(o: *Overriding, a: Allocator, key: Applying.Key) void {
    const x = o.all.get(key) orelse return;
    if (x.is_busy) {
        x.is_gone = true;
        return;
    }
    _ = o.all.swapRemove(key);
    x.destroy(a);
}

/// Entities with an override, or that just lost it, in `g`'s memory.
fn wanted(s: *Scene, d: *Applying, g: *Applying.Going, what: What) error{OutOfMemory}![]const W.EntityId {
    const a = g.arena.allocator();
    const k = kindOf(s, what);
    const overrides = &(if (what == .bones) s.skeleton_overrides else s.blend_shapes_overrides).values;
    var out: std.ArrayList(W.EntityId) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    if (k.written_by == 0 or (overrides.count() == 0 and s.overriding.all.count() == 0)) return &.{};
    if (g.only) |only| {
        defer if (what == .bones) inOrder(s, out.items);
        for (only) |e| if ((overrides.contains(e) or s.overriding.all.contains(.{ .kind = k, .entity = e })) and s.putBy(k, e) == d) try out.append(a, e);
        return out.items;
    }
    var each = overrides.each();
    while (each.next()) |x| if (s.putBy(k, x[0]) == d) try out.append(a, x[0]);
    for (s.overriding.all.keys(), s.overriding.all.values()) |key, x| if (key.kind == k and x.by == d and !overrides.contains(key.entity)) try out.append(a, key.entity);
    if (what == .bones) inOrder(s, out.items);
    return out.items;
}

/// Sorts entities after those their IK reaches for. Call with the scene's lock held.
fn inOrder(s: *const Scene, all: []W.EntityId) void {
    for (0..all.len) |at| {
        // One that doesn't wait for the rest. They stay as they are if all wait
        const next = for (all[at..], at..) |e, i| {
            if (!waits(s, e, all[at..])) break i;
        } else return;
        std.mem.rotate(W.EntityId, all[at .. next + 1], next - at);
    }
}

fn waits(s: *const Scene, e: W.EntityId, on: []const W.EntityId) bool {
    const override = s.skeleton_overrides.values.get(e) orelse return false;
    return for (override.entities) |x| {
        if (x != e and std.mem.findScalar(W.EntityId, on, x) != null) break true;
    } else false;
}

/// Null if another round has it.
fn open(s: *Scene, d: *Applying, what: What, entity: W.EntityId) error{OutOfMemory}!?*One {
    s.lock.lock();
    defer s.lock.unlock();
    const at = try s.overriding.all.getOrPut(s.a, .{ .kind = kindOf(s, what), .entity = entity });
    if (!at.found_existing) {
        errdefer _ = s.overriding.all.pop();
        at.value_ptr.* = try s.a.create(One);
        at.value_ptr.*.* = .{ .by = d };
    }
    const x = at.value_ptr.*;
    if (x.is_busy) return null;
    x.is_busy = true;
    x.by = d;
    return x;
}

fn close(s: *Scene, what: What, entity: W.EntityId, x: *One) void {
    s.lock.lock();
    defer s.lock.unlock();
    x.is_busy = false;
    if (x.is_gone or (x.left == 0 and !x.is_on)) s.overriding.forget(s.a, .{ .kind = kindOf(s, what), .entity = entity });
}

fn put(s: *Scene, d: *Applying, a: Allocator, what: What, entity: W.EntityId, x: *One) error{OutOfMemory}!void {
    // Counts even if it can't be read, so it's let go in the end
    x.left -|= 1;
    const w = s.writerOf(kindOf(s, what), entity) orelse return;
    defer Scene.letGo(w);
    switch (what) {
        .bones => {
            const now = try poseOf(s, a, w, entity) orelse return;
            const game = try a.alloc(Mat4d, now.bones.len);
            {
                s.lock.lock();
                defer s.lock.unlock();
                try x.bones.fit(s.a, now.bones.len);
                x.bones.next();
                for (game, now.bones, 0..) |*to, world, i| {
                    const local = world.mul(now.from_world);
                    const was = x.bones.gamesOf(i, local);
                    to.* = if (was) |m| m.mul(now.model) else world;
                    x.bones.game.items[i] = was orelse local;
                }
            }
            const posed = try s.posedOf(a, entity);
            defer if (posed) |p| p.drop();
            const to = try room(Mat4d, a, game);
            if (posed) |p| {
                x.left = most;
                const edits = p.override.bones.slice();
                // `once` edits are the game's own from here on
                if (try s.isNewPose(entity, p.generation) and try posing.apply(a, p.bones, edits, to, .once)) {
                    s.lock.lock();
                    defer s.lock.unlock();
                    for (game, to, x.bones.game.items) |*g, world, *local| if (!std.meta.eql(g.*, world)) {
                        g.* = world;
                        local.* = world.mul(now.from_world);
                    }
                }
                const chains = p.override.chains.slice();
                _ = try posing.apply(a, p.bones, edits, to, .lasting);
                if (chains.len > 0) _ = try s.solveIk(a, entity, p.bones, chains, to, true);
            }
            // Before it's written, as another thread can ask what's on
            noteBones(s, d, x, to, game, to, now.from_world);
            write(s, a, w, entity, .{ .bones = .{ .to = to, .model = now.model } }, .apply, x);
            // As read back, which rounding can change
            if (try poseOf(s, a, w, entity)) |after| if (after.bones.len == to.len) noteBones(s, d, x, to, game, after.bones, after.from_world);
        },
        .weights => {
            const now = try weightsOf(s, a, w, entity) orelse return;
            try x.weights.fit(s.a, now.len);
            x.weights.next();
            const game = x.weights.game.items;
            for (game, now, 0..) |*g, m, i| g.* = x.weights.gamesOf(i, m) orelse m;
            const to = try room(f64, a, game);
            if (try s.blendOf(a, entity)) |b| {
                defer b.drop();
                x.left = most;
                _ = blending.apply(b.shapes, b.edits, to);
            }
            write(s, a, w, entity, .{ .weights = to }, .apply, x);
            {
                s.lock.lock();
                defer s.lock.unlock();
                x.is_on = d.comesOff();
            }
            const after = try weightsOf(s, a, w, entity) orelse return;
            if (after.len != to.len) return;
            for (after, to, game, 0..) |m, t, g, i| x.weights.put(i, if (t == g) null else m);
        },
    }
}

fn take(s: *Scene, d: *Applying, a: Allocator, what: What, entity: W.EntityId, x: *One) error{OutOfMemory}!void {
    const w = s.readerBy(kindOf(s, what), entity, d) orelse return;
    defer Scene.letGo(w);
    switch (what) {
        .bones => {
            const now = try poseOf(s, a, w, entity) orelse return;
            if (now.bones.len != x.bones.game.items.len) return;
            const to = try room(Mat4d, a, now.bones);
            for (to, 0..) |*m, i| if (x.bones.gamesOf(i, m.mul(now.from_world))) |g| {
                m.* = g.mul(now.model);
            }
            write(s, a, w, entity, .{ .bones = .{ .to = to, .model = now.model } }, .rollback, x);
            const after = try poseOf(s, a, w, entity) orelse return;
            if (after.bones.len != to.len) return;
            s.lock.lock();
            defer s.lock.unlock();
            for (after.bones, 0..) |m, i| if (x.bones.wasPut(i)) x.bones.put(i, m.mul(after.from_world));
        },
        .weights => {
            const now = try weightsOf(s, a, w, entity) orelse return;
            if (now.len != x.weights.game.items.len) return;
            const to = try room(f64, a, now);
            for (to, 0..) |*m, i| m.* = x.weights.gamesOf(i, m.*) orelse m.*;
            write(s, a, w, entity, .{ .weights = to }, .rollback, x);
            const after = try weightsOf(s, a, w, entity) orelse return;
            if (after.len != to.len) return;
            for (after, 0..) |m, i| if (x.weights.wasPut(i)) x.weights.put(i, m);
        },
    }
}

/// A copy with a list's alignment.
fn room(comptime T: type, a: Allocator, from: []const T) error{OutOfMemory}![]align(16) T {
    const out = try a.alignedAlloc(T, list.alignment, from.len);
    @memcpy(out, from);
    return out;
}

/// Records that `to` is in the game over `game`, and reads back as `now`.
fn noteBones(s: *Scene, d: *const Applying, x: *One, to: []const Mat4d, game: []const Mat4d, now: []const Mat4d, from_world: Mat4d) void {
    s.lock.lock();
    defer s.lock.unlock();
    x.is_on = d.comesOff();
    for (to, game, now, 0..) |t, g, m, i| x.bones.put(i, if (std.meta.eql(t, g)) null else m.mul(from_world));
}

/// Takes our overrides of `entity` off world-space `bones`, moving with `model`.
pub fn takeOff(s: *Scene, entity: W.EntityId, model: Mat4d, bones: []Mat4d) void {
    const from_world = inverse(model);
    s.lock.lock();
    defer s.lock.unlock();
    const x = s.overriding.all.get(.{ .kind = s.poses, .entity = entity }) orelse return;
    if (x.bones.game.items.len != bones.len) return;
    for (bones, 0..) |*m, i| if (x.bones.gamesOf(i, m.mul(from_world))) |g| {
        m.* = g.mul(model);
    }
}

/// As read now, and what turns it into model space.
const Pose = struct { bones: []const Mat4d, model: Mat4d, from_world: Mat4d };

fn poseOf(s: *Scene, a: Allocator, w: *Reader, entity: W.EntityId) error{OutOfMemory}!?Pose {
    const now = try Stored.converted(a, try w.now(a, entity) orelse return null, s.pose_type) orelse return null;
    const p: *const W.Pose = @ptrCast(@alignCast(now.ptr));
    // All zeros if the game doesn't give it
    const model = if (p.model.inverse() != null) p.model else Mat4d.identity;
    return .{ .bones = p.bones.items(), .model = model, .from_world = inverse(model) };
}

fn inverse(model: Mat4d) Mat4d {
    return model.inverse() orelse .identity;
}

fn weightsOf(s: *Scene, a: Allocator, w: *Reader, entity: W.EntityId) error{OutOfMemory}!?[]const f64 {
    const now = try Stored.converted(a, try w.now(a, entity) orelse return null, s.blend_weights) orelse return null;
    return @as(*const W.BlendWeights, @ptrCast(@alignCast(now.ptr))).weights.items();
}

const To = union(What) {
    bones: struct { to: []align(16) Mat4d, model: Mat4d },
    weights: []align(16) f64,
};

/// Logs why it can't, the first time.
fn write(s: *Scene, a: Allocator, w: *Reader, entity: W.EntityId, to: To, how: Reader.Way, x: *One) void {
    var l: list.List = switch (to) {
        inline else => |y| of: {
            const items = if (@TypeOf(y) == []align(16) f64) y else y.to;
            break :of .{ .a = a, .size = @sizeOf(@TypeOf(items[0])), .ptr = @ptrCast(items.ptr), .len = items.len, .capacity = items.len, .is_shut = true };
        },
    };
    var pose: W.Pose = undefined;
    var weights: W.BlendWeights = undefined;
    const c, const at: [*]u8 = switch (to) {
        .bones => |y| at: {
            pose.model = y.model;
            @as(*list.Any, @ptrCast(@alignCast(&pose.bones))).* = l.object();
            break :at .{ s.pose_type, @ptrCast(&pose) };
        },
        .weights => at: {
            @as(*list.Any, @ptrCast(@alignCast(&weights.weights))).* = l.object();
            break :at .{ s.blend_weights, @ptrCast(&weights) };
        },
    };
    w.write(a, entity, .at(c.unit, c.variant, c.type, at), how) catch |err| {
        if (x.is_said) return;
        x.is_said = true;
        const why = rt.explanation(w.thing.things.tasks.runtime, err);
        s.log.print(.err, w.thing.things.id, "can't change {s} of entity {d}: {s}", .{ c.name, @backingInt(entity), if (why.len > 0) why else @errorName(err) });
        return;
    };
    x.is_said = false;
}
