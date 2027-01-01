//! How a plugin reads a game component and puts edits in the game, by `map`, `Maps`, `At` or `give`. Cached values are read once, live ones every frame.

const std = @import("std");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const wraith = @import("wraith");
const Live = @import("Live.zig");
const Objects = @import("Objects.zig");
const list = @import("../collections/list.zig");
const Detached = @import("Detached.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Applying = @import("Applying.zig");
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

/// Under the scene's lock. Set before anything is added.
by: *Applying,

/// The plugin's own functions for edits. Null uses its `Maps`.
put: ?Things.Callback(Put) = null,

back: ?Things.Callback(Put) = null,

/// `put` also takes them out.
puts_back: bool = false,

/// Made by the plugin's `map`.
is_told: bool,

/// Ending, so it puts no edits on.
is_leaving: bool = false,

// Under the scene's lock

attached: std.array_hash_map.Auto(W.EntityId, Place) = .empty,

/// Entities whose cached values need reading.
wanted: std.array_hash_map.Auto(W.EntityId, void) = .empty,

/// Entities whose cached values are empty until something asks for them.
unread: std.array_hash_map.Auto(W.EntityId, void) = .empty,

gave: std.array_hash_map.Auto(W.EntityId, void) = .empty,

/// The last tick it was asked in, as it's asked once per tick.
asked: u64 = 0,

/// Entities to ask about, live ones' slots, and whether each had a value. Game thread only.
of: std.ArrayList(W.EntityId) = .empty,

slots: std.ArrayList(u32) = .empty,

/// Values not read this frame, and whose turn it is. Game thread only.
carried: std.ArrayList(Live.Carried) = .empty,

turn: usize = 0,

had: std.ArrayList(bool) = .empty,

/// Which `Maps` gave something, for each of `of`.
given: std.ArrayList(u32) = .empty,

/// The cached values it read, and what each became. Game thread only.
into: std.array_list.Aligned(u8, .@"16") = .empty,

held: std.ArrayList(Held) = .empty,

/// What a cached value becomes: unchanged, none, or read and then stored.
const Held = union(enum) { same, none, read, value: *Stored };

pub const Way = enum { apply, rollback };

pub const How = union(enum) {
    mapped: struct {
        /// Null if only its plugin's objects give it. Those go on top.
        read: ?Things.Callback(Read),
    },

    /// The component's address, from its `At`.
    there: usize,

    /// Holds the values it's given.
    given,
};

const Place = struct {
    /// Its slot in a frame, if live.
    slot: u32,

    read_only: bool,

    /// Which `Maps` gave something in the last read.
    given: []u32 = &.{},

    /// The value it was given, with a reference.
    value: ?*Stored = null,

    fn free(p: *const Place, a: std.mem.Allocator) void {
        a.free(p.given);
        if (p.value) |v| v.unref();
    }
};

/// Reads each of `of` into `into`, `stride` apart. `had` says which have a value.
pub const Asked = struct {
    of: []const W.EntityId,
    had: []bool,
    into: [*]u8,
    stride: usize = 0,

    /// Where each goes in `into`. Null for the start.
    slots: ?[]const u32 = null,

    /// Keeps each object while it's read.
    use: ?*Detached.Use = null,

    /// False if its object is gone.
    pub fn enter(x: *const Asked, i: usize) bool {
        return if (x.use) |u| u.enter(x.of[i]) else true;
    }

    pub fn leave(x: *const Asked) void {
        if (x.use) |u| u.leave();
    }

    pub fn at(x: *const Asked, i: usize) [*]u8 {
        return if (x.slots) |all| x.into + all[i] * x.stride else x.into;
    }
};

const Read = struct {
    function: PluginScene.Read,

    pub fn call(r: Read, args: struct { *const Asked }) void {
        const x = args[0];
        for (x.of, x.had, 0..) |e, *had, i| if (x.enter(i)) {
            defer x.leave();
            had.* = r.function.table.?.call(r.function.self, e, @ptrCast(x.at(i)));
        }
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

/// Takes ownership of `read`, which may be null, on success.
pub fn map(handle: *PluginScene.Handle, read: PluginScene.Read) error{ OutOfMemory, Closing }!*Reader {
    var how: How = .{ .mapped = .{ .read = if (read.table != null) .init(handle.of.things, .{ .function = read }) else null } };
    return create(handle, how, true) catch |err| {
        if (how.mapped.read) |*r| r.forget();
        return err;
    };
}

/// Sets what puts its edits in and takes them out. Takes ownership of `work`. Call before anything is added.
pub fn writeBy(x: *Reader, work: PluginScene.Write) void {
    x.scene.lock.lock();
    defer x.scene.lock.unlock();
    x.put = .init(x.thing.things, .{ .function = work });
    x.puts_back = true;
    if (x.isPlugins()) x.handle.kind.written_by += 1;
    x.scene.moved();
}

/// Reads its plugin's objects by their `Maps`, until it unloads.
pub fn fromObjects(handle: *PluginScene.Handle) error{ OutOfMemory, Closing }!void {
    _ = try create(handle, .{ .mapped = .{ .read = null } }, false);
}

/// Says where edits go in or come out. Takes ownership of `work`, which may be null, on success.
pub fn tell(x: *Reader, how: Way, at: Applying.Point, work: PluginScene.Write) error{ OutOfMemory, Late, Said, Unapplied }!void {
    const s = x.scene;
    const things = x.thing.things;
    {
        s.lock.lock();
        defer s.lock.unlock();
        if (x.attached.count() > 0) return error.Late;
        if (how == .rollback and x.by.span == null) return error.Unapplied;
        if (if (how == .apply) x.by.span != null else x.by.span.?.to != null) return error.Said;
    }
    const span: Applying.Span = if (how == .apply) .{ .from = at } else .{ .from = x.by.span.?.from, .to = at };
    const d = try s.applyingOf(&things.display.graphics.phases, span);
    s.lock.lock();
    defer s.lock.unlock();
    const was = x.isPlugins();
    x.by = d;
    if (work.table != null) switch (how) {
        .apply => x.put = .init(things, .{ .function = work }),
        .rollback => x.back = .init(things, .{ .function = work }),
    };
    if (!was and x.isPlugins()) x.handle.kind.written_by += 1;
    s.moved();
}

/// Reads it at its `At`, until its plugin unloads.
pub fn there(handle: *PluginScene.Handle) error{ OutOfMemory, Closing }!void {
    _ = try create(handle, .{ .there = 0 }, false);
}

/// Holds the values its plugin gives, until it unloads.
pub fn giving(handle: *PluginScene.Handle) error{ OutOfMemory, Closing }!*Reader {
    return create(handle, .given, false);
}

fn create(handle: *PluginScene.Handle, how: How, is_told: bool) error{ OutOfMemory, Closing }!*Reader {
    const things = handle.of.things;
    const s = handle.of.scene;
    const x = try s.a.create(Reader);
    errdefer s.a.destroy(x);
    // For the holder, and the scene
    x.* = .{
        .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) },
        .scene = s,
        .handle = handle,
        .how = how,
        .is_told = is_told,
        .by = &s.applying,
    };
    s.lock.lock();
    defer s.lock.unlock();
    try s.readers.ensureUnusedCapacity(s.a, 1);
    try things.addProviding(&x.thing, .{ .kind = .reads, .name = handle.kind.name });
    s.readers.insertAssumeCapacity(things.placeIn(s.readers.items), x);
    if (x.isPlugins()) handle.kind.written_by += 1;
    s.moved();
    return x;
}

/// Call with the scene's lock held.
pub fn writes(x: *const Reader, entity: W.EntityId) bool {
    const at = x.attached.get(entity) orelse return false;
    return !at.read_only and !x.is_leaving and x.isWriter();
}

/// Whether it writes, and isn't the host's.
fn isPlugins(x: *const Reader) bool {
    return x.isWriter() and x.thing.things.id.len > 0;
}

fn isWriter(x: *const Reader) bool {
    if (x.how == .given) return false;
    if (x.how == .there or x.put != null) return true;
    for (x.handle.sources) |from_| for (from_.maps) |*m| if (m.isWritten()) return true;
    return false;
}

/// Adds fields nothing gave in the last read to `out`, in `a`. Call with the scene's lock held.
pub fn lacks(x: *const Reader, a: std.mem.Allocator, entity: W.EntityId, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    // Functions can give anything
    if (x.how != .mapped or x.how.mapped.read != null) return;
    const given = (x.attached.get(entity) orelse return).given;
    if (given.len == 0) return;
    for (x.handle.component.leaves) |*l| {
        const has = for (x.handle.sources) |from_| {
            for (from_.maps, from_.first..) |*m, n| {
                if (m.covers(l.path) and (given[n / 32] >> @intCast(n % 32)) & 1 != 0) break;
            } else continue;
            break true;
        } else false;
        if (!has) try out.append(a, try a.dupe(u8, l.as.name));
    }
}

/// Saves what gave something for `of`'s item `i`. Call with the scene's lock held.
fn saw(x: *Reader, i: usize) error{OutOfMemory}!void {
    const n = Objects.wordsOf(x.handle.sources);
    if (n == 0) return;
    const at = x.attached.getPtr(x.of.items[i]) orelse return;
    const now_ = x.given.items[i * n ..][0..n];
    if (std.mem.eql(u32, at.given, now_)) return;
    if (at.given.len == 0) at.given = try x.scene.a.alloc(u32, n);
    @memcpy(at.given, now_);
    x.scene.moved();
}

fn makeRoom(x: *Reader) error{OutOfMemory}!void {
    try x.given.resize(x.scene.a, x.of.items.len * Objects.wordsOf(x.handle.sources));
    @memset(x.given.items, 0);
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

/// `entity` must exist. Call with the scene's lock held.
pub fn attach(x: *Reader, entity: W.EntityId, options: W.AddOptions) error{OutOfMemory}!void {
    const s = x.scene;
    const was = try x.attached.getOrPut(s.a, entity);
    if (was.found_existing) {
        was.value_ptr.read_only = options.readOnly;
        return;
    }
    errdefer _ = x.attached.swapRemove(entity);
    was.value_ptr.* = .{ .slot = if (x.isLive()) try x.live().slotOf(s.a, entity) else 0, .read_only = options.readOnly };
    if (x.isLive()) {
        if (!s.livesIn(x.handle.kind, entity, x)) s.heard(x.handle.kind.name, entity, true);
        s.moved();
    } else if (options.onDemand) return x.leaveUnread(entity);
    x.want(entity);
}

/// Empty until something asks. Call with the scene's lock held.
fn leaveUnread(x: *Reader, entity: W.EntityId) error{OutOfMemory}!void {
    const s = x.scene;
    const kind = x.handle.kind;
    const bytes = try s.a.alignedAlloc(u8, .@"16", x.size());
    defer s.a.free(bytes);
    @memset(bytes, 0);
    const empty = kind.hold(&x.handle.component, x.handle.at(bytes.ptr)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return x.want(entity),
    };
    defer empty.unref();
    try x.unread.put(s.a, entity, {});
    _ = kind.unread.fetchAdd(1, .acq_rel);
    errdefer x.isRead(entity);
    try x.gave.put(s.a, entity, {});
    errdefer _ = x.gave.swapRemove(entity);
    try s.give(kind, entity, empty);
}

/// Call once it's asked for or gone, with the scene's lock held.
fn isRead(x: *Reader, entity: W.EntityId) void {
    if (x.unread.swapRemove(entity)) _ = x.handle.kind.unread.fetchSub(1, .acq_rel);
}

/// Call when something asks for the value, with the scene's lock held.
pub fn asks(x: *Reader, entity: W.EntityId) void {
    if (!x.unread.contains(entity)) return;
    x.isRead(entity);
    x.want(entity);
}

/// Like `attach`, with `value`. Call with the scene's lock held.
pub fn attachAs(x: *Reader, entity: W.EntityId, value: *Stored) error{OutOfMemory}!void {
    try x.attach(entity, .{ .readOnly = true });
    const at = x.attached.getPtr(entity).?;
    if (at.value) |was| was.unref();
    value.ref();
    at.value = value;
    x.want(entity);
}

fn lost(x: *Reader) void {
    x.scene.log.print(.err, x.thing.things.id, "out of memory to read {s}", .{x.handle.component.name});
}

/// Call with the scene's lock held.
pub fn forget(x: *Reader, entity: W.EntityId) void {
    const s = x.scene;
    const had = x.attached.fetchSwapRemove(entity) orelse return;
    had.value.free(s.a);
    x.by.forget(x.handle.kind, entity);
    _ = x.wanted.swapRemove(entity);
    x.isRead(entity);
    if (x.isLive()) {
        x.live().release(entity);
        if (!s.livesIn(x.handle.kind, entity, x)) s.heard(x.handle.kind.name, entity, false);
        s.moved();
    } else {
        if (x.gave.swapRemove(entity)) s.take(x.handle.kind, entity);
        if (x.handle.component.names_parts) s.listParts(x.thing.things, entity, x.handle.kind, &.{});
    }
}

/// Reads the cached values that are needed. Game thread only. Hold a reference.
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
    try x.makeRoom();
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    x.call(.{ .of = x.of.items, .had = x.had.items, .into = x.into.items.ptr, .stride = stride, .slots = x.slots.items }, x.given.items, room.arena.allocator());
    // Don't copy unchanged values, as they can be read on every update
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
    }
    s.lock.lock();
    defer s.lock.unlock();
    // Ended meanwhile
    if (std.mem.findScalar(*Reader, s.readers.items, x) == null) return;
    for (x.of.items, x.held.items, 0..) |one, h, i| {
        if (h != .none) try x.saw(i);
        // Detached, so it keeps its value until attached again
        if (h == .none and s.detached.has(one)) continue;
        if (!x.attached.contains(one)) continue;
        if (h == .same) {
            if (x.handle.kind.values.get(one)) |is| s.stillLists(x.thing.things, one, x.handle.kind, is.parts);
            continue;
        }
        const made: ?*Stored = if (h == .value) h.value else null;
        // None can be temporary, like while a model loads
        if (made) |is| if (c.names_parts) s.listParts(x.thing.things, one, x.handle.kind, is.parts);
        if (made != null) try x.gave.put(s.a, one, {}) else if (!x.gave.swapRemove(one)) continue;
        try s.give(x.handle.kind, one, made);
    }
}

/// Which live values a frame reads: recently used, those and some of the rest in turns, or all.
pub const Taking = enum { used, turns, all };

/// The most frames a full turn takes, and the values per frame while it takes fewer.
const turn_frames = 10;

const turn_size = 64;

/// Call with the scene's lock held.
pub fn take(x: *Reader, taking: Taking) error{OutOfMemory}!void {
    const s = x.scene;
    x.of.clearRetainingCapacity();
    x.slots.clearRetainingCapacity();
    try x.of.ensureTotalCapacity(s.a, x.attached.count());
    try x.slots.ensureTotalCapacity(s.a, x.attached.count());
    x.carried.clearRetainingCapacity();
    const count = x.attached.count();
    // Lists live in their frame, so these are always read
    const turns = taking == .turns and x.handle.component.lists.len == 0;
    const frames = std.math.clamp(std.math.divCeil(usize, count, turn_size) catch unreachable, 1, turn_frames);
    if (turns) try x.carried.ensureTotalCapacity(s.a, count);
    // Every nth, as slow ones are often side by side
    if (turns) x.turn = (x.turn + 1) % frames;
    for (x.attached.keys(), x.attached.values(), 0..) |e, at, i| {
        if (taking == .used or turns) if (!x.live().isRead(at.slot)) {
            if (!turns) continue;
            if (i % frames != x.turn) {
                x.carried.appendAssumeCapacity(.{ .entity = e, .slot = at.slot });
                continue;
            }
        }
        x.of.appendAssumeCapacity(e);
        x.slots.appendAssumeCapacity(at.slot);
    }
}

pub fn readInto(x: *Reader, f: *Live.Frame) error{OutOfMemory}!void {
    const c = &x.handle.component;
    std.debug.assert(c.unit.mem(c.type, c.variant).alignment <= 16);
    errdefer x.had.clearRetainingCapacity();
    try x.had.resize(x.scene.a, x.of.items.len);
    @memset(x.had.items, false);
    // The frame is for a newer plugin's version of it
    if (!f.rooms.isFor(c.lists)) return;
    const n = x.size();
    const all = f.bytes.items.ptr;
    for (x.slots.items) |slot| {
        @memset(all[slot * f.stride ..][0..n], 0);
        f.rooms.open(slot, c.lists, all + slot * f.stride);
    }
    try x.makeRoom();
    x.call(.{ .of = x.of.items, .had = x.had.items, .into = all, .stride = f.stride, .slots = x.slots.items }, x.given.items, null);
    if (c.lists.len == 0) x.putSeen(all, f.stride);
    for (x.slots.items) |slot| f.rooms.shut(slot, c.lists, all + slot * f.stride);
}

/// Gives values whose edits are off as they were with them on.
fn putSeen(x: *Reader, all: [*]u8, stride: usize) void {
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    if (x.by.seen.count() == 0) return;
    for (x.of.items, x.slots.items, x.had.items) |e, slot, had| {
        if (!had) continue;
        const was = (x.by.seenOf(x.handle.kind, e) orelse continue).value;
        const to = x.handle.at(all + slot * stride);
        if (was.unit == to.unit and was.type == to.type and was.variant == to.variant) @memcpy(to.ptr[0..x.size()], was.ptr[0..x.size()]);
    }
}

/// `given` gets which `Maps` gave something. `memory` is for text and slices, null for live values.
fn call(x: *Reader, asked: Asked, given: ?[]u32, memory: ?std.mem.Allocator) void {
    if (x.how == .mapped) {
        var use: Detached.Use = undefined;
        use.begin(&x.scene.detached, memory);
        defer use.end();
        var held = asked;
        held.use = &use;
        if (x.how.mapped.read) |*f| f.call(.{&held});
        return Objects.read(x.handle, &held, given);
    }
    if (x.how == .given) return x.callGiven(asked, memory);
    const at = x.address();
    for (asked.had, 0..) |*had, i| had.* = at != 0 and os.memory.readSafe(at, asked.at(i)[0..x.size()]);
}

fn callGiven(x: *Reader, asked: Asked, memory: ?std.mem.Allocator) void {
    x.scene.lock.lock();
    defer x.scene.lock.unlock();
    for (asked.of, asked.had, 0..) |e, *had, i| {
        const value = (x.attached.get(e) orelse continue).value orelse continue;
        const copied = if (x.handle.component.is_plain) value.value else (dyn.copy.copy(memory orelse continue, value.value, .{}) catch continue).value;
        @memcpy(asked.at(i)[0..x.size()], copied.ptr[0..x.size()]);
        had.* = true;
    }
}

/// 0 if it has none.
fn address(x: *Reader) usize {
    const where = x.handle.component.at.?;
    return x.handle.of.game.find(where.name, where.text, &x.how.there);
}

/// The size of its values, in bytes.
pub fn size(x: *const Reader) usize {
    const c = &x.handle.component;
    return @intCast(c.unit.mem(c.type, c.variant).size);
}

/// Records what it read into `f`. Call with the scene's lock held.
pub fn place(x: *Reader, f: *Live.Frame) void {
    const c = &x.handle.component;
    if (x.had.items.len != x.of.items.len) return;
    for (x.of.items, x.slots.items, x.had.items, 0..) |one, slot, had, i| {
        const to = &f.entries.items[slot];
        if (!had) {
            // Another reader may have given it
            if (to.of == null) to.entity = one;
            continue;
        }
        x.saw(i) catch {};
        x.handle.kind.live.put(f, slot, one, c);
    }
}

/// The value with edits. Adds a reference.
pub fn seenOf(x: *Reader, k: *Scene.Kind, one: W.EntityId) ?*Stored {
    x.scene.lock.lock();
    defer x.scene.lock.unlock();
    const y = x.by.seenOf(k, one) orelse return null;
    y.ref();
    return y;
}

/// Reads one value into `to`, on this thread. False if it has none. Needs a reference.
pub fn readOne(x: *Reader, one: W.EntityId, h: *const PluginScene.Handle, to: [*]u8) error{OutOfMemory}!bool {
    const room = try x.scene.scratch.take();
    defer x.scene.scratch.give(room);
    const a = room.arena.allocator();
    const seen = x.seenOf(h.kind, one);
    defer if (seen) |y| y.unref();
    const now_ = try x.now(a, one) orelse return false;
    const value = try Stored.converted(a, if (seen) |y| y.value else now_, &h.component) orelse return false;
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
    x.call(.{ .of = &.{one}, .had = &had, .into = value.ptr }, null, a);
    return if (had[0]) value else null;
}

/// Puts `value` in the game, on this thread. Errors are explained to its plugin. Needs a reference. `a` is for temporary memory.
pub fn write(x: *Reader, a: std.mem.Allocator, entity: W.EntityId, value: dyn.Value, how: Way) (error{OutOfMemory} || W.SceneError.Error)!void {
    const by = x.thing.things.tasks.runtime;
    const work = if (how == .apply or x.puts_back) &x.put else &x.back;
    const to = try Stored.converted(a, value, &x.handle.component) orelse return rt.explain(by, error.Failed, "{s} is another version, which can't be converted", .{x.handle.component.name});
    if (x.how == .there) {
        const c = &x.handle.component;
        const had = try dyn.fill.make(a, c.unit, c.variant, c.type);
        const at = x.address();
        if (at == 0 or !os.memory.readSafe(at, had.ptr[0..@intCast(had.size())])) return rt.explain(by, error.Failed, "it's gone right now", .{});
        return change(had, to, @ptrFromInt(at)) catch rt.explain(by, error.Failed, "{s} can't be written, its layout isn't supported", .{c.name});
    }
    var use: Detached.Use = undefined;
    use.begin(&x.scene.detached, null);
    defer use.end();
    if (!use.enter(entity)) return rt.explain(by, error.NotFound, "it's gone right now", .{});
    defer use.leave();
    // Before `put` writes all of it, which may change its objects
    const was = if (x.handle.sources.len == 0) null else try x.now(a, entity) orelse return rt.explain(by, error.Failed, "it's gone right now", .{});
    if (work.*) |*put| {
        var result: W.SceneError = .Failed;
        put.call(.{ entity, to.ptr, &result });
        result.check() catch |err| {
            const why = rt.explanation(x.thing.things.tasks.runtime, err);
            return rt.explain(by, err, "{s}", .{if (why.len > 0) why else "its plugin couldn't, and gave no reason"});
        };
    }
    var why: []const u8 = "";
    if (was) |had| Objects.write(x.handle, a, entity, to, had, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else rt.explain(by, error.Failed, "{s}", .{why});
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

/// Writes one part of `whole`, which is at `at` in the game.
fn changeIn(whole: dyn.Value, was: dyn.Value, to: dyn.Value, at: [*]u8) dyn.Value.Error!void {
    return change(was, to, at + (@intFromPtr(was.ptr) - @intFromPtr(whole.ptr)));
}

/// Removes its values too.
fn end(t: *Things.Thing) void {
    const x = t.as(Reader);
    const s = x.scene;
    // Its edits come off first
    x.by.leave(x);
    {
        s.lock.lock();
        defer s.lock.unlock();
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
            // Another reader may have them
            for (s.readers.items) |other| if (other.handle.kind == x.handle.kind) for (x.gave.keys()) |e| other.want(e);
        }
        x.gave.clearRetainingCapacity();
        x.clearAttached();
        x.wanted.clearRetainingCapacity();
    }
    switch (x.how) {
        .mapped => |*m| {
            if (m.read) |*f| f.end();
        },
        .there, .given => {},
    }
    if (x.put) |*p| p.end();
    if (x.back) |*p| p.end();
    t.unref();
}

fn clearAttached(x: *Reader) void {
    for (x.attached.keys(), x.attached.values()) |e, at| {
        at.free(x.scene.a);
        x.by.forget(x.handle.kind, e);
        x.isRead(e);
    }
    x.attached.clearRetainingCapacity();
}

/// Reads `entity`'s cached value again, if it's attached. Call with the scene's lock held.
pub fn want(x: *Reader, entity: W.EntityId) void {
    if (x.isLive() or !x.attached.contains(entity) or x.unread.contains(entity)) return;
    x.wanted.put(x.scene.a, entity, {}) catch return x.lost();
    x.scene.is_asking.store(true, .release);
}

fn destroy(t: *Things.Thing) void {
    const x = t.as(Reader);
    const a = x.scene.a;
    x.clearAttached();
    x.attached.deinit(a);
    x.given.deinit(a);
    x.wanted.deinit(a);
    x.unread.deinit(a);
    x.gave.deinit(a);
    x.of.deinit(a);
    x.slots.deinit(a);
    x.carried.deinit(a);
    x.had.deinit(a);
    x.into.deinit(a);
    x.held.deinit(a);
    a.destroy(x);
}
