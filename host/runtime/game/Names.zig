//! Named addresses, from plugins and `At`s. Results are cached until something changes, except ones that read memory. Any thread.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const wraith = @import("wraith");
const AddressName = wraith.Wraith.AddressName;
const atomic = os.atomic;
const Location = mem.Location;
const Symbols = mem.Symbols;

const Addresses = @import("../Addresses.zig");
const Managed = @import("Managed.zig");
const Fibers = @import("host_fibers").Fibers;

const Names = @This();

pub const Problem = Location.Problem;
pub const Error = Location.Error;

gpa: std.mem.Allocator,
lock: os.sync.Mutex = .{},

/// By name, each's in the order they came.
all: std.array_hash_map.String(std.ArrayList(*Name)) = .empty,

/// What has changed.
now: Stamp = .{},

/// Changes with `now`, so others know to look again.
changes: atomic.Value(u32) = .init(1),

/// Woken on each change, for tasks waiting on `changes`. Set by `wakeOn`.
fibers: ?*Fibers = null,

/// By text, which is ours.
sigs: std.hash_map.String(Scan) = .empty,

watch: os.module.Watch = undefined,

/// The game's C#, for names that use it.
managed: Managed,

/// Where every plugin's code keeps what it was given, from here or not.
addresses: Addresses,

/// Whose names are.
pub const Owner = struct {
    /// A plugin's, or empty.
    id: []const u8,

    /// The player's names, which come before every plugin's except the caller's.
    player: bool = false,
};

/// How often each thing that can change an answer has.
const Stamp = struct {
    unloads: u32 = 0,
    loads: u32 = 0,

    /// A name that now means another, or nothing.
    renames: u32 = 0,
    adds: u32 = 0,

    /// Whether a cached answer still holds: found until its module may be gone, missing until something new loads.
    fn holds(now: Stamp, then: Stamp, found: bool) bool {
        if (now.unloads != then.unloads or now.renames != then.renames) return false;
        return found or (now.loads == then.loads and now.adds == then.adds);
    }
};

const Name = struct {
    name: []const u8,
    text: []const u8,
    owner: *const Owner,

    /// The last result, and when that lookup started.
    cached: ?Error!usize = null,
    why: []const u8 = "",
    stamp: Stamp = .{},

    /// Its last address, for naming addresses. 0 if it wasn't found.
    seen: usize = 0,

    /// Already logged that it can't be found.
    said: bool = false,

    /// Evaluations under way, which keep it once it's removed.
    holds: u32 = 0,

    removed: bool = false,
};

const Scan = struct {
    found: mem.Address,
    stamp: Stamp,
};

/// Don't move it until `deinit`.
pub fn init(n: *Names, gpa: std.mem.Allocator) error{Unexpected}!void {
    n.* = .{ .gpa = gpa, .managed = .{ .gpa = gpa }, .addresses = .{ .a = gpa } };
    n.watch = .{ .ctx = n, .changed = moduleChanged };
    try n.watch.start();
}

/// Tasks waiting on `changes` are woken through `fibers`, till it's null.
pub fn wakeOn(n: *Names, fibers: ?*Fibers) void {
    n.lock.lock();
    defer n.lock.unlock();
    n.fibers = fibers;
}

pub fn deinit(n: *Names) void {
    n.watch.stop();
    for (n.all.keys(), n.all.values()) |key, *same| {
        for (same.items) |r| n.free(r);
        same.deinit(n.gpa);
        n.gpa.free(key);
    }
    n.all.deinit(n.gpa);
    var keys = n.sigs.keyIterator();
    while (keys.next()) |k| n.gpa.free(k.*);
    n.sigs.deinit(n.gpa);
    n.addresses.deinit();
    n.managed.deinit();
}

fn free(n: *Names, r: *Name) void {
    n.gpa.free(r.name);
    n.gpa.free(r.text);
    n.gpa.free(r.why);
    n.gpa.destroy(r);
}

/// In the loader lock, so nothing here asks the loader anything while it has `lock`.
fn moduleChanged(ctx: ?*anyopaque, change: os.module.Watch.Change) void {
    const n: *Names = @ptrCast(@alignCast(ctx.?));
    n.lock.lock();
    defer n.lock.unlock();
    n.changed(if (change.loaded) .loads else .unloads);
}

/// A C# runtime was added, loaded more or was removed.
pub fn managedMoved(n: *Names, gone: bool) void {
    n.lock.lock();
    defer n.lock.unlock();
    n.changed(if (gone) .unloads else .loads);
}

/// Under the lock. Has what may have changed asked again.
fn changed(n: *Names, what: std.meta.FieldEnum(Stamp)) void {
    switch (what) {
        inline else => |f| @field(n.now, @tagName(f)) +%= 1,
    }
    _ = n.changes.fetchAdd(1, .release);
    if (n.fibers) |f| f.futexWake(&n.changes.raw, std.math.maxInt(u32));
    const more = what == .loads or what == .adds;
    n.addresses.clear(n, if (more) .missed else .all);
    if (what == .unloads) for (n.all.values()) |same| for (same.items) |r| {
        r.seen = 0;
    };
}

/// Names `text`, in place of `owner`'s own of that name.
pub fn put(n: *Names, owner: *const Owner, name: []const u8, text: []const u8) error{OutOfMemory}!void {
    n.lock.lock();
    defer n.lock.unlock();
    const r = try n.insert(owner, name, text);
    n.removeBut(owner, name, r);
}

/// Under the lock.
fn insert(n: *Names, owner: *const Owner, name: []const u8, text: []const u8) error{OutOfMemory}!*Name {
    const r = try n.gpa.create(Name);
    errdefer n.gpa.destroy(r);
    const copy = try n.gpa.dupe(u8, name);
    errdefer n.gpa.free(copy);
    const said = try n.gpa.dupe(u8, text);
    errdefer n.gpa.free(said);
    r.* = .{ .name = copy, .text = said, .owner = owner };
    if (n.all.getPtr(name)) |same| {
        try same.append(n.gpa, r);
        n.changed(.renames);
        return r;
    }
    var same: std.ArrayList(*Name) = try .initCapacity(n.gpa, 1);
    errdefer same.deinit(n.gpa);
    same.appendAssumeCapacity(r);
    const key = try n.gpa.dupe(u8, name);
    errdefer n.gpa.free(key);
    try n.all.put(n.gpa, key, same);
    n.changed(.adds);
    return r;
}

pub fn remove(n: *Names, owner: *const Owner, name: []const u8) void {
    n.lock.lock();
    defer n.lock.unlock();
    n.removeBut(owner, name, null);
}

/// Removes `owner`'s entries called `name`, except `keep`. Call with the lock held.
fn removeBut(n: *Names, owner: *const Owner, name: []const u8, keep: ?*Name) void {
    const at = n.all.getIndex(name) orelse return;
    n.removeAt(at, owner, keep);
}

/// Removes everything from `owner`, as its slots are unloaded with its code. None of its code may be running.
pub fn removeOwner(n: *Names, owner: *const Owner) void {
    n.lock.lock();
    defer n.lock.unlock();
    var i = n.all.count();
    while (i > 0) {
        i -= 1;
        n.removeAt(i, owner, null);
    }
}

fn removeAt(n: *Names, at: usize, owner: *const Owner, keep: ?*Name) void {
    const same = &n.all.values()[at];
    var i: usize = 0;
    var gone = false;
    while (i < same.items.len) {
        const r = same.items[i];
        if (r.owner != owner or r == keep) {
            i += 1;
            continue;
        }
        _ = same.orderedRemove(i);
        r.removed = true;
        if (r.holds == 0) n.free(r);
        gone = true;
    }
    if (!gone) return;
    if (same.items.len == 0) {
        const key = n.all.keys()[at];
        same.deinit(n.gpa);
        n.all.swapRemoveAt(at);
        n.gpa.free(key);
    }
    n.changed(.renames);
}

/// What `name` means to `owner`: its own, else the main one. Call with the lock held.
fn best(n: *Names, owner: *const Owner, name: []const u8) ?*Name {
    const same = n.all.get(name) orelse return null;
    for (same.items) |r| if (r.owner == owner) return r;
    return foremost(same.items);
}

/// The main one with a name: the player's, else the first.
fn foremost(same: []const *Name) *Name {
    return for (same) |r| {
        if (r.owner.player) break r;
    } else same[0];
}

/// Where `name` is now. `problem` says why not.
pub fn get(n: *Names, owner: *const Owner, name: []const u8, problem: *Problem) Error!usize {
    n.lock.lock();
    const r = n.best(owner, name) orelse {
        n.lock.unlock();
        problem.print("can't find {s}", .{name});
        return error.UnknownName;
    };
    return (try n.find(r, null, null, problem)).at;
}

/// Where location text is now, `names` coming before every other.
pub fn eval(n: *Names, owner: *const Owner, text: []const u8, names: []const AddressName, problem: *Problem) Error!usize {
    var l: Lookup = .{ .names = n, .owner = owner, .first = names, .why = .init(problem.a) };
    defer l.why.deinit();
    return Location.eval(text, l.env(), problem);
}

/// What asm means by `name`: a name, else a module or an export.
pub fn resolve(n: *Names, owner: *const Owner, name: []const u8) ?usize {
    var l: Lookup = .{ .names = n, .owner = owner, .why = .init(n.gpa) };
    defer l.why.deinit();
    return Lookup.named(&l, name);
}

pub const Located = struct {
    /// 0 if it isn't anywhere.
    at: usize,

    /// It's the first it's known not to be.
    lost: bool = false,
};

/// The address of `owner`'s `name`, kept in `slot`, if there is one. A name can have several texts, for different builds.
pub fn locate(n: *Names, owner: *const Owner, name: []const u8, text: []const u8, slot: ?*usize, problem: *Problem) Located {
    n.lock.lock();
    const r = n.declared(owner, name, text) orelse (n.insert(owner, name, text) catch {
        n.lock.unlock();
        problem.set("out of memory");
        return .{ .at = 0 };
    });
    var first = false;
    const found = n.find(r, null, .{ .at = slot, .first = &first }, problem) catch return .{ .at = 0, .lost = first };
    return .{ .at = if (found.at <= Addresses.missing) 0 else found.at };
}

/// Under the lock.
fn declared(n: *Names, owner: *const Owner, name: []const u8, text: []const u8) ?*Name {
    const same = n.all.get(name) orelse return null;
    for (same.items) |r| if (r.owner == owner and std.mem.eql(u8, r.text, text)) return r;
    return null;
}

const Found = struct {
    at: usize,

    /// Not if it read memory, itself or through a name.
    cached: bool,
};

/// A slot to keep it in, and whether a miss is the first.
const Slot = struct { at: ?*usize, first: *bool };

/// Where `r` is, for the lookup `within`. Called under the lock, which it gives up.
fn find(n: *Names, r: *Name, within: ?*const Lookup, slot: ?Slot, problem: *Problem) Error!Found {
    if (r.cached) |cached| if (n.now.holds(r.stamp, !std.meta.isError(cached))) {
        defer n.lock.unlock();
        if (slot) |s| n.keepIn(r, s);
        return .{ .at = cached catch |err| {
            problem.set(r.why);
            return err;
        }, .cached = true };
    };
    var up = within;
    while (up) |l| : (up = l.within) if (l.of == r) {
        defer n.lock.unlock();
        problem.print("{s} refers to itself", .{r.name});
        return error.InvalidAddress;
    };
    // Unlocked, as it may scan, and its names come back here
    const began = n.now;
    r.holds += 1;
    n.lock.unlock();
    var why: Problem = .init(problem.a);
    defer why.deinit();
    var l: Lookup = .{ .names = n, .owner = r.owner, .of = r, .within = within, .why = .init(problem.a) };
    defer l.why.deinit();
    const result = Location.eval(r.text, l.env(), &why);
    n.lock.lock();
    defer n.lock.unlock();
    r.holds -= 1;
    if (r.removed) {
        if (r.holds == 0) n.free(r);
    } else {
        r.seen = result catch 0;
        if (!l.read) {
            r.cached = result;
            n.gpa.free(r.why);
            r.why = n.gpa.dupe(u8, why.message()) catch "";
            r.stamp = began;
            if (slot) |s| if (n.now.holds(began, !std.meta.isError(result))) n.keepIn(r, s);
        }
    }
    return .{ .at = result catch |err| {
        problem.set(why.message());
        return err;
    }, .cached = !l.read };
}

/// `r`'s saved result, noted in `s`. If it can't be noted, looks it up again. Call with the lock held.
fn keepIn(n: *Names, r: *Name, s: Slot) void {
    const at = r.cached.? catch 0;
    if (at <= Addresses.missing) {
        s.first.* = !r.said;
        r.said = true;
    } else r.said = false;
    if (s.at) |slot| n.addresses.put(slot, .{ .user = r.owner, .by = n }, at);
}

/// One evaluation, noting whether it read memory.
const Lookup = struct {
    names: *Names,
    owner: *const Owner,
    first: []const AddressName = &.{},
    read: bool = false,

    /// Whose text it is, and the lookup that needed it.
    of: ?*Name = null,
    within: ?*const Lookup = null,

    /// Why the last name asked for isn't anywhere.
    miss: ?Error = null,

    why: Problem,

    fn env(l: *Lookup) Location.Env {
        return .{ .symbols = .{ .context = l, .vtable = &.{ .resolve = named, .extent = extent, .scan = scan, .why = whyNot } }, .memory = .local, .read = &l.read };
    }

    fn named(context: ?*anyopaque, name: []const u8) ?usize {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        l.miss = null;
        for (l.first) |x| if (std.mem.eql(u8, x.name.slice(), name)) return x.address;
        l.names.lock.lock();
        const r = l.names.best(l.owner, name) orelse {
            l.names.lock.unlock();
            if (Symbols.local.resolve(name)) |at| return at;
            if (!Managed.isMember(name)) return null;
            return l.names.managed.find(name, &l.why) orelse {
                l.miss = error.NotFound;
                return null;
            };
        };
        const found = l.names.find(r, l, null, &l.why) catch |err| {
            l.miss = err;
            return null;
        };
        if (!found.cached) l.read = true;
        return found.at;
    }

    fn whyNot(context: ?*anyopaque, _: []const u8) ?Symbols.Miss {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        const err = l.miss orelse return null;
        return .{ .err = switch (err) {
            error.Unreadable => error.Unreadable,
            error.InvalidAddress, error.NoAddress => error.InvalidAddress,
            error.NotFound, error.UnknownName => error.NotFound,
        }, .message = l.why.message() };
    }

    fn extent(_: ?*anyopaque, name: []const u8) ?Symbols.Extent {
        return Symbols.local.extent(name);
    }

    fn scan(context: ?*anyopaque, sig: mem.Sig, text: []const u8) mem.Address {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        return l.names.scanFor(sig, text);
    }
};

/// Finds `sig`, written as `text`, reusing an earlier scan if it still matches.
fn scanFor(n: *Names, sig: mem.Sig, text: []const u8) mem.Address {
    n.lock.lock();
    const began = n.now;
    if (n.sigs.get(text)) |s| if (s.stamp.unloads == began.unloads and (s.found.orNull() != null or s.stamp.loads == began.loads)) {
        n.lock.unlock();
        return s.found;
    };
    n.lock.unlock();
    const found = Symbols.local.scan(sig, text);
    n.lock.lock();
    defer n.lock.unlock();
    const s: Scan = .{ .found = found, .stamp = began };
    if (n.sigs.getPtr(text)) |old| {
        old.* = s;
    } else {
        // Without room for it, it's scanned for again
        const key = n.gpa.dupe(u8, text) catch return found;
        n.sigs.put(n.gpa, key, s) catch n.gpa.free(key);
    }
    return found;
}

/// The name at `address`, else like `game.exe+0x1234`, in `a`.
pub fn nameOf(n: *Names, a: std.mem.Allocator, address: usize) error{OutOfMemory}!?[]u8 {
    {
        n.lock.lock();
        defer n.lock.unlock();
        for (n.all.values()) |same| for (same.items) |r| if (r.seen == address and address != 0) return try a.dupe(u8, r.name);
    }
    return Symbols.local.describe(a, address);
}

pub const Listed = struct {
    name: []const u8,
    text: []const u8,
    owner: []const u8,
    address: ?usize = null,

    /// Why it isn't anywhere.
    problem: []const u8 = "",

    /// Another's of its name is what everyone but its owner gets.
    hidden: bool = false,

    fn before(_: void, x: Listed, y: Listed) bool {
        return switch (std.ascii.orderIgnoreCase(x.name, y.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, x.owner, y.owner),
        };
    }
};

/// Every name containing `part`, case ignored, in order, each looked for now, copied with `a`.
pub fn list(n: *Names, a: std.mem.Allocator, part: []const u8) error{OutOfMemory}![]Listed {
    var held: std.ArrayList(*Name) = .empty;
    // Kept until they've been looked up, even if they're removed
    defer {
        n.lock.lock();
        defer n.lock.unlock();
        for (held.items) |r| {
            r.holds -= 1;
            if (r.removed and r.holds == 0) n.free(r);
        }
    }
    var out: std.ArrayList(Listed) = .empty;
    {
        n.lock.lock();
        defer n.lock.unlock();
        for (n.all.values()) |same| for (same.items) |r| {
            if (std.ascii.findIgnoreCase(r.name, part) == null) continue;
            try held.ensureUnusedCapacity(a, 1);
            try out.append(a, .{ .name = try a.dupe(u8, r.name), .text = try a.dupe(u8, r.text), .owner = try a.dupe(u8, r.owner.id), .hidden = r != foremost(same.items) });
            r.holds += 1;
            held.appendAssumeCapacity(r);
        };
    }
    for (held.items, out.items) |r, *x| {
        var why: Problem = .init(a);
        defer why.deinit();
        n.lock.lock();
        if (n.find(r, null, null, &why)) |f| {
            x.address = f.at;
        } else |_| x.problem = try a.dupe(u8, why.message());
    }
    std.mem.sort(Listed, out.items, {}, Listed.before);
    return out.items;
}

const tests = struct {
    const testing = std.testing;

    const Harness = struct {
        names: Names = undefined,
        owner: Owner = .{ .id = "example.one" },
        other: Owner = .{ .id = "example.two" },
        why: Problem = .init(testing.allocator),
        slot: usize = 0,

        fn at(h: *Harness, name: []const u8) Error!usize {
            return h.names.get(&h.owner, name, &h.why);
        }

        fn eval(h: *Harness, text: []const u8) Error!usize {
            return h.names.eval(&h.owner, text, &.{}, &h.why);
        }

        fn locate(h: *Harness, name: []const u8, text: []const u8) Located {
            return h.names.locate(&h.owner, name, text, &h.slot, &h.why);
        }

        fn module(h: *Harness, loaded: bool) void {
            moduleChanged(&h.names, .{ .loaded = loaded, .base = 0, .size = 0 });
        }
    };

    test "names are places, through each other and memory, a plugin's own first, till they go with it" {
        var h: Harness = .{};
        defer h.why.deinit();
        try h.names.init(testing.allocator);
        defer h.names.deinit();
        const n = &h.names;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var value: u32 = 7;
        var pointer: usize = @intFromPtr(&value);
        var buf: [64]u8 = undefined;
        try n.put(&h.owner, "Game.through", try std.fmt.bufPrint(&buf, "[0x{x}]", .{@intFromPtr(&pointer)}));
        try n.put(&h.owner, "Game.next", "Game.through + 4");
        try testing.expectEqual(@intFromPtr(&value) + 4, try h.at("Game.next"));
        // It reads memory, so it and anything using it are looked up every time
        pointer += 8;
        try testing.expectEqual(@intFromPtr(&value) + 12, try h.at("Game.next"));
        const k32 = os.module.findBase("kernel32.dll").?;
        try testing.expectEqual(k32 + 0x10, try h.eval("kernel32.dll + 0x10"));
        try testing.expectEqual(k32, n.resolve(&h.owner, "kernel32.dll"));

        try n.put(&h.other, "Game.next", "0x5000");
        try n.put(&h.other, "Game.fixed", "0x1000");
        try testing.expectEqual(0x5000, try n.get(&h.other, "Game.next", &h.why));
        try testing.expectEqual(@intFromPtr(&value) + 12, try h.at("Game.next"));
        try testing.expectEqual(0x1008, try h.eval("Game.fixed + 8"));
        try testing.expectEqual(0x2008, try n.eval(&h.owner, "Game.fixed + 8", &.{.{ .name = .from("Game.fixed"), .address = 0x2000 }}, &h.why));
        try testing.expectEqualStrings("Game.fixed", (try n.nameOf(a, 0x1000)).?);
        try testing.expectEqual(null, try n.nameOf(a, 0x1001));
        try testing.expect(std.ascii.eqlIgnoreCase("kernel32.dll+0x10", (try n.nameOf(a, k32 + 0x10)).?));
        try n.put(&h.other, "Game.fixed", "0x3000");
        try testing.expectEqual(0x3000, try h.at("Game.fixed"));

        n.remove(&h.owner, "Game.next");
        try testing.expectEqual(0x5000, try h.at("Game.next"));
        n.removeOwner(&h.other);
        try testing.expectError(error.UnknownName, h.at("Game.next"));
        try testing.expectEqualStrings("can't find Game.next", h.why.message());
        _ = try h.at("Game.through");
    }

    test "what isn't anywhere says why, through the names on the way" {
        var h: Harness = .{};
        defer h.why.deinit();
        try h.names.init(testing.allocator);
        defer h.names.deinit();
        const n = &h.names;
        try n.put(&h.owner, "Game.bad", "[0x10]");
        try n.put(&h.owner, "Game.worse", "Game.bad + 4");
        try testing.expectError(error.Unreadable, h.at("Game.worse"));
        try testing.expectEqualStrings("Game.bad: can't read [0x10]", h.why.message());
        try n.put(&h.owner, "Game.one", "Game.two + 1");
        try testing.expectError(error.UnknownName, h.at("Game.one"));
        // What it needed came
        try n.put(&h.owner, "Game.two", "0x10");
        try testing.expectEqual(0x11, try h.at("Game.one"));
        try n.put(&h.owner, "Game.two", "Game.one + 1");
        try testing.expectError(error.InvalidAddress, h.at("Game.one"));
        try testing.expectEqualStrings("Game.two: Game.one: Game.one refers to itself", h.why.message());
        try testing.expectError(error.InvalidAddress, h.eval("1 +"));
    }

    test "a slot's kept while it holds: a miss till a module loads, a find till one unloads" {
        var h: Harness = .{};
        defer h.why.deinit();
        try h.names.init(testing.allocator);
        defer h.names.deinit();
        const n = &h.names;
        const Scans = struct {
            var count: u32 = 0;

            fn record(_: *const mem.scans.Record) void {
                count += 1;
            }
        };
        const previous = mem.scans.setRecorder(Scans.record);
        defer _ = mem.scans.setRecorder(previous);
        const sig = "Sig('DE AD BE EF 13 37 C0 DE F0 0D 42 24')";

        try testing.expectEqual(Located{ .at = 0, .lost = true }, h.locate("Game.heal", sig));
        try testing.expectEqual(Addresses.missing, h.slot);
        const scans = Scans.count;
        try testing.expectEqual(Located{ .at = 0 }, h.locate("Game.heal", sig));
        try testing.expectError(error.NotFound, h.eval(sig ++ " + 4"));
        try testing.expectEqual(scans, Scans.count);
        const before = n.changes.load(.acquire);
        h.module(true);
        try testing.expect(n.changes.load(.acquire) != before);
        try testing.expectEqual(0, h.slot);
        // Said once
        try testing.expectEqual(Located{ .at = 0 }, h.locate("Game.heal", sig));
        try testing.expect(Scans.count > scans);

        // Another build's, of the same name
        try testing.expectEqual(Located{ .at = 0x1000 }, h.locate("Game.heal", "0x1000"));
        try testing.expectEqual(0x1000, h.slot);
        h.module(true);
        try testing.expectEqual(0x1000, h.slot);
        h.module(false);
        try testing.expectEqual(0, h.slot);

        // Results that read memory aren't saved
        const pointer: usize = 0x2000;
        var buf: [64]u8 = undefined;
        try testing.expectEqual(Located{ .at = 0x2000 }, h.locate("Game.player", try std.fmt.bufPrint(&buf, "[0x{x}]", .{@intFromPtr(&pointer)})));
        try testing.expectEqual(0, h.slot);

        _ = h.locate("Game.heal", "0x1000");
        n.removeOwner(&h.owner);
        try testing.expectEqual(0, h.slot);
        h.slot = 5;
        h.module(false);
        try testing.expectEqual(5, h.slot);
    }

    test "names are listed by part, each looked for" {
        var h: Harness = .{};
        defer h.why.deinit();
        try h.names.init(testing.allocator);
        defer h.names.deinit();
        const n = &h.names;
        try n.put(&h.owner, "Game.zoom", "0x1000");
        try n.put(&h.other, "Game.camera", "nowhere.dll+0x10");
        try n.put(&h.other, "other", "0x10");
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqual(3, (try n.list(a, "")).len);
        const game = try n.list(a, "game.");
        try testing.expectEqual(2, game.len);
        try testing.expectEqualDeep(Listed{ .name = "Game.camera", .text = "nowhere.dll+0x10", .owner = "example.two", .problem = "can't find nowhere.dll" }, game[0]);
        try testing.expectEqualDeep(Listed{ .name = "Game.zoom", .text = "0x1000", .owner = "example.one", .address = 0x1000 }, game[1]);
    }
};

test {
    _ = tests;
}
