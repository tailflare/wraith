//! The game's C# for one plugin: `Wraith.ManagedRuntimes` and its `Managed` functions, each a `StandIn`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const dyn = @import("skry_dyn");
const Answers = @import("Answers.zig");
const copied = @import("lib_memory").copied;
const Fibers = @import("host_fibers").Fibers;
const Game = @import("Game.zig");
const Managed = @import("Managed.zig");
const StandIn = @import("StandIn.zig");
const Things = @import("../Things.zig");
const PluginSkry = @import("../PluginSkry.zig");
const atomic = os.atomic;
const W = wraith.Wraith;
const skry = wraith.skry;
const Error = Managed.Error;
const Problem = Game.Names.Problem;
const Within = @typeInfo(@TypeOf(W.ManagedRuntime.within)).@"fn".param_types[1].?;

const PluginManaged = @This();

game: *Game,
things: *Things,

/// What its code sees, its plugin's.
checked: ?PluginSkry.Checked.Seen = null,

/// For the rest.
lock: os.sync.Mutex = .{},

/// What it got from each runtime.
seen: std.ArrayList(*Seen) = .empty,

/// By name.
stand_ins: std.hash_map.String(*StandIn) = .empty,
stubs: dyn.Stubs = .{},

/// Where its generated code has them.
slots: std.ArrayList(*usize) = .empty,

/// Each `ManagedOffset` field's offset, by its name, where its generated code reads it.
offsets: std.hash_map.String(*u32) = .empty,

/// A slot's value for something that wasn't found.
const missing = 1;

pub fn registry(p: *PluginManaged) *Managed {
    return &p.game.names.managed;
}

/// Its code is about to unload, with its slots.
pub fn forgetSlots(p: *PluginManaged) void {
    for (p.slots.items) |s| atomic.store(usize, s, 0, .monotonic);
    p.slots.clearRetainingCapacity();
}

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(p: *PluginManaged) void {
    const a = p.game.a;
    p.forgetSlots();
    p.slots.deinit(a);
    for (p.seen.items) |x| a.destroy(x);
    p.seen.deinit(a);
    var it = p.stand_ins.valueIterator();
    while (it.next()) |s| s.*.destroy();
    p.stand_ins.deinit(a);
    p.stubs.deinit(a);
    var offsets = p.offsets.iterator();
    while (offsets.next()) |e| {
        a.free(e.key_ptr.*);
        a.destroy(e.value_ptr.*);
    }
    p.offsets.deinit(a);
}

pub fn say(p: *PluginManaged, level: W.Level, comptime fmt: []const u8, args: anytype) void {
    p.game.log.print(level, p.game.owner.id, fmt, args);
}

/// Finds a `Managed` function for its generated code. Any thread.
pub fn locate(context: ?*anyopaque, name: [*:0]const u8, _: *const W.Managed, slot: *usize) callconv(.c) usize {
    const p: *PluginManaged = @ptrCast(@alignCast(context.?));
    const at = p.standIn(std.mem.span(name));
    p.lock.lock();
    defer p.lock.unlock();
    if (std.mem.indexOfScalar(*usize, p.slots.items, slot) == null) p.slots.append(p.game.a, slot) catch return at;
    atomic.store(usize, slot, if (at == 0) missing else at, .monotonic);
    return at;
}

/// Finds a `ManagedOffset` static for its generated code. Any thread.
pub fn locateOffset(context: ?*anyopaque, _: [*:0]const u8, where: *const W.ManagedOffset, slot: *usize) callconv(.c) usize {
    const p: *PluginManaged = @ptrCast(@alignCast(context.?));
    const at = p.offsetAt(where.field.slice()) orelse return 0;
    p.lock.lock();
    defer p.lock.unlock();
    if (std.mem.indexOfScalar(*usize, p.slots.items, slot) == null) p.slots.append(p.game.a, slot) catch return at;
    atomic.store(usize, slot, if (at == 0) missing else at, .monotonic);
    return at;
}

/// Where the offset of `field`, like `Game.Player::health`, is kept. Null while the game's C# isn't running, and 0 and
/// logs why if it can't.
pub fn offsetAt(p: *PluginManaged, field: []const u8) ?usize {
    {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.offsets.get(field)) |o| return @intFromPtr(o);
    }
    const split = std.mem.indexOf(u8, field, "::") orelse {
        p.say(.err, "{s} isn't named like Game.Player::health", .{field});
        return 0;
    };
    const runtime = p.gameRuntime() orelse return null;
    const fields = runtime.fields(.from(field[0..split])).get() catch |err| {
        if (err == error.NotRunning) return null;
        // Missing is the plugin's to handle, as some versions have it and some don't
        p.say(if (err == error.NotFound) .debug else .err, "can't find {s}: {t}", .{ field, err });
        return 0;
    };
    const name = field[split + 2 ..];
    const offset = for (fields.slice()) |f| {
        if (std.mem.eql(u8, f.name.slice(), name)) break f.offset.get() orelse {
            p.say(.err, "{s} is static, so it isn't in its objects", .{field});
            return 0;
        };
    } else {
        p.say(.debug, "can't find {s}", .{field});
        return 0;
    };
    p.lock.lock();
    defer p.lock.unlock();
    const a = p.game.a;
    const got = p.offsets.getOrPut(a, field) catch return 0;
    if (got.found_existing) return @intFromPtr(got.value_ptr.*);
    const stored = a.create(u32) catch {
        _ = p.offsets.remove(field);
        return 0;
    };
    got.key_ptr.* = a.dupe(u8, field) catch {
        a.destroy(stored);
        _ = p.offsets.remove(field);
        return 0;
    };
    stored.* = offset;
    got.value_ptr.* = stored;
    return @intFromPtr(stored);
}

/// The game's own C# runtime, if it's running.
fn gameRuntime(p: *PluginManaged) ?*Seen {
    const a = Answers.fresh() catch return null;
    const slots = p.registry().all(a) catch return null;
    for (slots) |s| if (s.info.game) return p.seenOf(s) catch null;
    return null;
}

/// The address of the stand-in for function `name`. 0 and logs why if it can't.
pub fn standIn(p: *PluginManaged, name: []const u8) usize {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.stand_ins.get(name)) |s| return s.closure.code;
    var why: []const u8 = "out of memory";
    const s = StandIn.create(p, name, &why) catch {
        p.say(.err, "can't find {s}: {s}", .{ name, why });
        return 0;
    };
    return s.closure.code;
}

// `Wraith.ManagedRuntimes`

pub fn all(p: *PluginManaged) skry.ConstSlice(W.ManagedRuntime) {
    const a = Answers.fresh() catch return .empty;
    const slots = p.registry().all(a) catch return .empty;
    const out = a.alloc(W.ManagedRuntime, slots.len) catch return .empty;
    for (slots, out) |s, *to| to.* = .from(p.seenOf(s) catch return .empty);
    return .from(out);
}

fn seenOf(p: *PluginManaged, s: *Managed.Slot) error{OutOfMemory}!*Seen {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.seen.items) |x| if (x.slot == s) return x;
    const x = try p.game.a.create(Seen);
    errdefer p.game.a.destroy(x);
    x.* = .{ .of = p, .slot = s };
    try p.seen.append(p.game.a, x);
    return x;
}

pub fn changes(p: *PluginManaged) u32 {
    return p.registry().changes.load(.acquire);
}

pub fn offer(p: *PluginManaged, runtime: W.ManagedRuntime) W.ManagedOffer {
    return .from(p.registry().offer(p.things, runtime) catch return .none);
}

/// A `Wraith.ManagedRuntime` for a plugin. Copies answers for the task that asked.
const Seen = struct {
    of: *PluginManaged,
    slot: *Managed.Slot,

    fn Given(comptime method: []const u8) type {
        return @typeInfo(@TypeOf(@field(W.ManagedRuntime, method))).@"fn".return_type.?;
    }

    fn ask(x: *Seen, comptime method: []const u8, args: anytype) Given(method) {
        const o = x.slot.enter() orelse return .from(x.explain(error.NotRunning, ""));
        defer o.leave();
        var why: Problem = .init(x.of.game.a);
        defer why.deinit();
        const got = o.ask(method, args, &why) catch |err| return .from(x.explain(err, why.message()));
        if (Given(method) == W.ManagedError) return @fromBackingInt(0);
        const a = Answers.fresh() catch return .from(error.Failed);
        return .from(copied(a, got) catch return .from(error.Failed));
    }

    fn explain(x: *Seen, err: Error, why: []const u8) Error {
        const r = x.of.game.runtime;
        if (err == error.NotRunning and why.len == 0) return rt.explain(r, err, "{s} isn't running", .{x.slot.info.label.slice()});
        return if (why.len == 0) err else rt.explain(r, err, "{s}", .{why});
    }

    pub fn info(x: *Seen) W.ManagedInfo {
        return x.slot.info;
    }

    pub fn images(x: *Seen) Given("images") {
        return x.ask("images", .{});
    }

    pub fn classes(x: *Seen, image: skry.String) Given("classes") {
        return x.ask("classes", .{image});
    }

    pub fn find(x: *Seen, class: skry.String) Given("find") {
        return x.ask("find", .{class});
    }

    pub fn fields(x: *Seen, class: skry.String) Given("fields") {
        return x.ask("fields", .{class});
    }

    pub fn methods(x: *Seen, class: skry.String) Given("methods") {
        return x.ask("methods", .{class});
    }

    pub fn address(x: *Seen, member: skry.String) Given("address") {
        const got = x.ask("address", .{member});
        if (got.get()) |at| x.of.registry().foundAt(at, member.slice()) else |_| {}
        return got;
    }

    pub fn entry(x: *Seen, method: skry.String) Given("entry") {
        const got = x.ask("entry", .{method});
        if (got.get()) |at| x.of.registry().foundAt(at, method.slice()) else |_| {}
        return got;
    }

    pub fn invoke(x: *Seen, method: skry.String, args: skry.ConstSlice(W.ManagedValue)) Given("invoke") {
        return x.ask("invoke", .{ method, args });
    }

    pub fn hold(x: *Seen, object: usize) Given("hold") {
        return x.held("hold", object);
    }

    pub fn holdGcHandle(x: *Seen, handle: usize) Given("holdGcHandle") {
        return x.held("holdGcHandle", handle);
    }

    /// A hold from `method`, let go of as the plugin unloads.
    fn held(x: *Seen, comptime method: []const u8, of: usize) Given(method) {
        const o = x.slot.enter() orelse return .from(x.explain(error.NotRunning, ""));
        defer o.leave();
        var why: Problem = .init(x.of.game.a);
        defer why.deinit();
        const inner = o.ask(method, .{of}, &why) catch |err| return .from(x.explain(err, why.message()));
        const h = Hold.create(x.of, o, inner) catch {
            o.offFiber(inner, W.ManagedHold.drop);
            return .from(error.Failed);
        };
        return .from(W.ManagedHold.from(h));
    }

    pub fn classOf(x: *Seen, object: usize) Given("classOf") {
        return x.ask("classOf", .{object});
    }

    pub fn textOf(x: *Seen, object: usize) Given("textOf") {
        return x.ask("textOf", .{object});
    }

    pub fn get(x: *Seen, object: usize, field: skry.String) Given("get") {
        return x.ask("get", .{ object, field });
    }

    pub fn set(x: *Seen, object: usize, field: skry.String, value: W.ManagedValue) Given("set") {
        return x.ask("set", .{ object, field, value });
    }

    pub fn getStatic(x: *Seen, member: skry.String) Given("getStatic") {
        return x.ask("getStatic", .{member});
    }

    pub fn setStatic(x: *Seen, member: skry.String, value: W.ManagedValue) Given("setStatic") {
        return x.ask("setStatic", .{ member, value });
    }

    pub fn typeObject(x: *Seen, class: skry.String) Given("typeObject") {
        return x.ask("typeObject", .{class});
    }

    pub fn typeHandle(x: *Seen, class: skry.String) Given("typeHandle") {
        return x.ask("typeHandle", .{class});
    }

    pub fn classOfType(x: *Seen, handle: usize) Given("classOfType") {
        return x.ask("classOfType", .{handle});
    }

    pub fn callNative(x: *Seen, function: usize) Given("callNative") {
        return x.ask("callNative", .{function});
    }

    pub fn gcHandleTarget(x: *Seen, handle: usize) Given("gcHandleTarget") {
        return x.ask("gcHandleTarget", .{handle});
    }

    pub fn freeGcHandle(x: *Seen, handle: usize) Given("freeGcHandle") {
        return x.ask("freeGcHandle", .{handle});
    }

    /// Its work sees the caller's cancel.
    pub fn within(x: *Seen, work: Within) Given("within") {
        defer work.drop();
        const For = struct {
            work: Within,
            task: ?*Fibers.Task,

            fn run(f: *@This()) void {
                const was = Fibers.workFor(f.task);
                defer _ = Fibers.workFor(was);
                f.work.call(.{});
            }
        };
        var on: For = .{ .work = work, .task = x.of.game.tasks.fibers.current() };
        return x.ask("within", .{Within.init(&on, For.run)});
    }
};

/// An object a plugin holds, released when it's dropped or the plugin unloads.
const Hold = struct {
    thing: Things.Thing,

    /// Referenced, so it's there to ask.
    offer: *Managed.Offer,
    inner: W.ManagedHold,

    fn create(p: *PluginManaged, o: *Managed.Offer, inner: W.ManagedHold) error{ OutOfMemory, Closing }!*Hold {
        const gpa = p.registry().gpa;
        const h = try gpa.create(Hold);
        errdefer gpa.destroy(h);
        h.* = .{ .thing = .{ .things = p.things, .end = end, .destroy = destroy }, .offer = o, .inner = inner };
        o.thing.ref();
        errdefer o.thing.unref();
        try p.things.add(&h.thing);
        return h;
    }

    /// Enters its runtime, if that still exists.
    fn enter(h: *Hold) bool {
        const o = h.offer.slot.enter() orelse return false;
        if (o == h.offer) return true;
        // Another's, since
        o.leave();
        return false;
    }

    pub fn address(h: *Hold) usize {
        if (!h.enter()) return 0;
        defer h.offer.leave();
        const C = struct {
            inner: W.ManagedHold,
            at: usize = 0,

            fn run(c: *@This()) void {
                c.at = c.inner.address();
            }
        };
        var c: C = .{ .inner = h.inner };
        h.offer.offFiber(&c, C.run);
        return c.at;
    }

    pub fn drop(h: *Hold) void {
        h.thing.drop();
    }

    fn of(t: *Things.Thing) *Hold {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const h = of(t);
        // Its runtime's plugin already released it
        if (!h.enter()) return;
        defer h.offer.leave();
        h.offer.offFiber(h.inner, W.ManagedHold.drop);
    }

    fn destroy(t: *Things.Thing) void {
        const h = of(t);
        const gpa = h.offer.slot.managed.gpa;
        h.offer.thing.unref();
        gpa.destroy(h);
    }
};
