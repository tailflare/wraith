//! Families of games from `targets`, and which game this is: the player's pick, or the detected one. Any thread.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const games = @import("shared_plugins").games;
const W = @import("wraith").Wraith;
const Log = @import("shared_log");
const Chosen = @import("Chosen.zig");
const Project = @import("Project.zig");

const atomic = os.atomic;
const Allocator = std.mem.Allocator;

const Targets = @This();

a: Allocator,
project: *Project,
chosen: *Chosen,
log: *Log,

/// The running game. Set before anything is looked up, and its data outlasts this.
here: games.Here = .{},

/// Goes up when anything else here changes.
changes: atomic.Value(u32) = .init(1),

/// Told after that, with no lock held.
listener: ?Listener = null,

/// For what follows.
lock: os.sync.Mutex = .{},

/// Each plugin's, till it's withdrawn.
offered: std.ArrayList([]const games.Set) = .empty,

now: Found,

pub const Listener = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque) void,
};

/// The chosen game, by family.
const Picks = std.json.ArrayHashMap([]const u8);

const Found = struct {
    arena: std.heap.ArenaAllocator,
    sets: []const Set = &.{},
};

const Set = struct {
    name: []const u8,

    /// The games on this platform.
    tags: []const []const u8,

    current: ?[]const u8,
    found: ?[]const u8,

    /// It's in the project, so list it even if it's not for this game.
    in_project: bool,

    /// What `current`'s `Packed` says.
    packed_until: ?[]const u8,

    fn same(x: Set, y: Set) bool {
        if (!std.mem.eql(u8, x.name, y.name) or x.tags.len != y.tags.len or !alike(x.current, y.current) or !alike(x.found, y.found) or x.in_project != y.in_project or !alike(x.packed_until, y.packed_until)) return false;
        for (x.tags, y.tags) |p, q| if (!std.mem.eql(u8, p, q)) return false;
        return true;
    }
};

fn alike(x: ?[]const u8, y: ?[]const u8) bool {
    return if (x == null or y == null) x == null and y == null else std.mem.eql(u8, x.?, y.?);
}

pub fn init(a: Allocator, project: *Project, chosen: *Chosen, log: *Log) Targets {
    return .{ .a = a, .project = project, .chosen = chosen, .log = log, .now = .{ .arena = .init(a) } };
}

pub fn deinit(t: *Targets) void {
    t.offered.deinit(t.a);
    t.now.arena.deinit();
}

/// A plugin's, used till they're withdrawn.
pub fn offer(t: *Targets, sets: []const games.Set) error{OutOfMemory}!void {
    if (sets.len == 0) return;
    {
        t.lock.lock();
        defer t.lock.unlock();
        try t.offered.append(t.a, sets);
    }
    t.find();
}

/// Those `offer` was given, before they're freed.
pub fn withdraw(t: *Targets, sets: []const games.Set) void {
    if (sets.len == 0) return;
    {
        t.lock.lock();
        defer t.lock.unlock();
        for (t.offered.items, 0..) |x, i| if (x.ptr == sets.ptr) {
            _ = t.offered.orderedRemove(i);
            break;
        };
    }
    t.find();
}

/// Removes plugins and their families.
pub fn forget(t: *Targets) void {
    t.listener = null;
    t.lock.lock();
    defer t.lock.unlock();
    t.offered.clearRetainingCapacity();
}

/// Call when the project's `file` changed, or with null if all of it or a choice did.
pub fn changed(t: *Targets, file: ?[]const u8) void {
    if (file) |f| if (!hasSkry(f)) return;
    t.find();
}

/// When this game's packed code is there, as `games.Tag` has it, in `a`. Any other counts over `auto`.
pub fn packedUntil(t: *Targets, a: Allocator) error{OutOfMemory}!?[]const u8 {
    t.lock.lock();
    defer t.lock.unlock();
    var best: ?[]const u8 = null;
    for (t.now.sets) |set| if (set.packed_until) |until| {
        if (best == null or std.mem.eql(u8, best.?, "auto")) best = until;
    };
    return if (best) |b| try a.dupe(u8, b) else null;
}

fn hasSkry(file: []const u8) bool {
    return std.mem.endsWith(u8, file, ".skry") or std.mem.endsWith(u8, file, ".wrs");
}

/// Updates the families, and tells listeners if any changed.
fn find(t: *Targets) void {
    const moved = t.read() catch blk: {
        t.say("out of memory for the families of games", .{});
        break :blk false;
    };
    if (!moved) return;
    _ = t.changes.fetchAdd(1, .release);
    if (t.listener) |l| l.changed(l.ctx);
}

fn read(t: *Targets) error{OutOfMemory}!bool {
    t.lock.lock();
    defer t.lock.unlock();
    var next: Found = .{ .arena = .init(t.a) };
    errdefer next.arena.deinit();
    const a = next.arena.allocator();
    const picks = try t.picksIn(a);
    var all: std.ArrayList(games.Set) = .empty;
    for (t.offered.items) |sets| try all.appendSlice(a, sets);
    const offered = all.items.len;
    for (try t.project.list(a, "", "")) |file| {
        if (!hasSkry(file)) continue;
        try all.appendSlice(a, try games.in(a, a, t.project.read(a, file) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue));
    }
    var out: std.ArrayList(Set) = .empty;
    for (all.items, 0..) |set, i| {
        const mine = i >= offered;
        for (out.items) |*x| {
            if (!std.mem.eql(u8, x.name, set.name)) continue;
            x.in_project = x.in_project or mine;
            break;
        } else try out.append(a, try t.of(a, set, picks.map.get(set.name), mine));
    }
    next.sets = out.items;
    const same = next.sets.len == t.now.sets.len and for (next.sets, t.now.sets) |x, y| {
        if (!x.same(y)) break false;
    } else true;
    if (same) {
        next.arena.deinit();
        return false;
    }
    t.now.arena.deinit();
    t.now = next;
    return true;
}

fn of(t: *const Targets, a: Allocator, set: games.Set, picked: ?[]const u8, in_project: bool) error{OutOfMemory}!Set {
    var tags: std.ArrayList([]const u8) = .empty;
    var found: ?[]const u8 = null;
    var found_by: games.Match = .engine;
    var several = false;
    var last: ?games.Tag = null;
    var picked_tag: ?games.Tag = null;
    var found_tag: ?games.Tag = null;
    for (set.tags) |tag| {
        if (!tag.platforms.contains(dyn.platform.?)) continue;
        try tags.append(a, try a.dupe(u8, tag.name));
        last = tag;
        if (picked) |p| if (std.mem.eql(u8, p, tag.name)) {
            picked_tag = tag;
        };
        const by = tag.match(t.here) orelse continue;
        if (found != null and @backingInt(by) > @backingInt(found_by)) continue;
        several = found != null and by == found_by;
        found = tags.getLast();
        found_tag = tag;
        found_by = by;
    }
    // Two as good are for the player
    if (several) found = null;
    // One that names nothing is this game's, but not one naming another
    if (found == null and tags.items.len == 1 and last.?.namesNothing()) found = tags.items[0];
    const pick_ = if (picked) |p| named(tags.items, p) else null;
    return .{ .name = try a.dupe(u8, set.name), .tags = tags.items, .found = found, .current = pick_ orelse found, .in_project = in_project, .packed_until = if (picked_tag orelse if (found != null) found_tag else null) |tag| if (tag.packed_until) |until| try a.dupe(u8, until) else null else null };
}

fn named(tags: []const []const u8, name: []const u8) ?[]const u8 {
    for (tags) |t| if (std.mem.eql(u8, t, name)) return t;
    return null;
}

/// The player's choices, or none if they can't be read.
fn picksIn(t: *Targets, a: Allocator) error{OutOfMemory}!Picks {
    const text = try t.chosen.read(a, .games) orelse return .{};
    return std.json.parseFromSliceLeaky(Picks, a, text, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        t.say("the selected game isn't valid", .{});
        return .{};
    };
}

/// Chooses `tag` in family `set`, or with null goes back to the detected one.
pub fn pick(t: *Targets, set: []const u8, tag: ?[]const u8) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(t.a);
    defer arena.deinit();
    const a = arena.allocator();
    var picks = try t.picksIn(a);
    if (tag) |x| try picks.map.put(a, set, x) else _ = picks.map.orderedRemove(set);
    // It says it's changed, which is when they're read
    return t.chosen.write(.games, if (picks.map.count() == 0) null else try std.json.Stringify.valueAlloc(a, picks, .{}));
}

/// The project's families and the ones this game is in, allocated with `a`.
pub fn list(t: *Targets, a: Allocator) error{OutOfMemory}![]W.TargetSet {
    t.lock.lock();
    defer t.lock.unlock();
    var out: std.ArrayList(W.TargetSet) = .empty;
    for (t.now.sets) |s| {
        if (!s.in_project and s.current == null) continue;
        const tags = try a.alloc(@import("wraith").skry.String, s.tags.len);
        for (s.tags, tags) |x, *y| y.* = .from(try a.dupe(u8, x));
        try out.append(a, .{
            .name = .from(try a.dupe(u8, s.name)),
            .tags = .from(tags),
            .current = .from(if (s.current) |x| try a.dupe(u8, x) else null),
            .found = .from(if (s.found) |x| try a.dupe(u8, x) else null),
        });
    }
    return out.items;
}

/// This game's tag in the family `set`, allocated with `a`. Null if unknown.
pub fn current(t: *Targets, a: Allocator, set: []const u8) error{OutOfMemory}!?[]const u8 {
    t.lock.lock();
    defer t.lock.unlock();
    return try a.dupe(u8, t.currentIn(set) orelse return null);
}

fn currentIn(t: *const Targets, set: []const u8) ?[]const u8 {
    for (t.now.sets) |s| if (std.mem.eql(u8, s.name, set)) return s.current;
    return null;
}

/// A number for which game this is in each of `sets`. Null if it isn't in one of them.
pub fn mark(t: *Targets, sets: []const games.Set) ?u64 {
    t.lock.lock();
    defer t.lock.unlock();
    var h: std.hash.Wyhash = .init(0);
    for (sets) |s| {
        h.update(t.currentIn(s.name) orelse return null);
        h.update("\n");
    }
    return h.final();
}

/// Which variant of a unit is for this game.
pub const Variant = union(enum) {
    of: usize,

    /// The family it has no game of here.
    unknown: []const u8,
};

pub fn variantOf(t: *Targets, unit: *const lang.Unit) error{OutOfMemory}!Variant {
    const tags = try t.a.alloc([]const u8, unit.targets.len);
    defer t.a.free(tags);
    t.lock.lock();
    defer t.lock.unlock();
    for (unit.targets, tags) |set, *tag| tag.* = t.currentIn(set.name) orelse return .{ .unknown = set.name };
    return if (unit.variant(dyn.platform.?, tags)) |v| .{ .of = v } else .{ .unknown = if (unit.targets.len > 0) unit.targets[0].name else "" };
}

fn say(t: *Targets, comptime fmt: []const u8, args: anytype) void {
    t.log.print(.err, "wraith.project", fmt, args);
}

const tests = struct {
    const builtin = @import("builtin");

    const testing = std.testing;

    test "a family's game is the one picked, else the one found, and the project's as it was" {
        var h: @import("Player.zig").Harness = undefined;
        try h.init();
        defer h.deinit();
        const t = &h.player.targets;
        const here = @tagName(builtin.cpu.arch);
        const arch = if (std.mem.eql(u8, here, "x86_64")) "x64" else here;
        const other = if (std.mem.eql(u8, arch, "x64")) "x86" else "x64";
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        t.here.exe = "kuro.exe";
        try h.player.project.write("a.skry", try std.fmt.allocPrint(a, "targets Trails {{ [Exes(\"kai.exe\")] Kai: {s}, [Exes(\"Kuro.exe\")] Kuro: {s}, Cs2: {s} }}", .{ arch, arch, other }));
        var sets = try t.list(a);
        try testing.expectEqual(1, sets.len);
        // One for another platform doesn't count
        try testing.expectEqual(2, sets[0].tags.len);
        try testing.expectEqualStrings("Kuro", sets[0].current.slice());

        var heard: u32 = 0;
        t.listener = .{ .ctx = &heard, .changed = struct {
            fn f(ctx: *anyopaque) void {
                @as(*u32, @ptrCast(@alignCast(ctx))).* += 1;
            }
        }.f };
        try t.pick("Trails", "Kai");
        try testing.expectEqualStrings("Kai", (try t.current(a, "Trails")).?);
        sets = try t.list(a);
        try testing.expectEqualStrings("Kuro", sets[0].found.slice());
        try testing.expectEqual(1, heard);
        try testing.expectEqual(1, (try h.player.project.list(a, "", "")).len);
        // A change to what isn't about them
        try h.player.project.write("a.txt", "x");
        try testing.expectEqual(1, heard);

        try t.pick("Trails", null);
        try testing.expectEqualStrings("Kuro", (try t.current(a, "Trails")).?);
        try testing.expectEqual(null, try h.player.chosen.read(a, .games));

        // If two match without saying which, the player has to choose
        try h.player.project.write("b.wrs", "targets Two { A, B }\ntargets One { Only }\ntargets Far { [Exes(\"far.exe\")] There }");
        try testing.expectEqual(null, try t.current(a, "Two"));
        try testing.expectEqualStrings("Only", (try t.current(a, "One")).?);
        try testing.expectEqual(null, try t.current(a, "Far"));
        try t.pick("Far", "There");
        try testing.expectEqualStrings("There", (try t.current(a, "Far")).?);
        try testing.expectEqual(null, try t.packedUntil(a));
        // By the store's id, else the engine
        t.here = .{ .exe = "x.exe", .ids = &.{"steam.2"}, .engine = "unity" };
        try h.player.project.write("c.skry", "targets Ids { [GameId(\"steam.1\")] First, [Engine(unity)] Made, [GameId(\"steam.2\")] Second }\ntargets Same { [GameId(\"steam.2\")] A, [GameId(\"steam.2\")] B }\ntargets Unreal { [Engine(unreal)] Any }");
        try testing.expectEqualStrings("Second", (try t.current(a, "Ids")).?);
        try testing.expectEqual(null, try t.current(a, "Same"));
        try h.player.project.write("d.skry", "targets Packs { [Packed, GameId(\"steam.1\")] Other, [GameId(\"steam.2\")] This }");
        try testing.expectEqual(null, try t.packedUntil(a));
        try t.pick("Packs", "Other");
        try testing.expectEqualStrings("auto", (try t.packedUntil(a)).?);
        try t.pick("Packs", null);
        try h.player.project.write("d.skry", "targets Packs { [Packed, GameId(\"steam.2\")] This }\ntargets Also { [Packed(graphics), GameId(\"steam.2\")] This }");
        try testing.expectEqualStrings("graphics", (try t.packedUntil(a)).?);
        try testing.expectEqual(null, try t.current(a, "Unreal"));
        try testing.expectEqual(0, h.log.entries.len);
        try h.player.chosen.write(.games, "[]");
        try testing.expectEqual(1, h.log.entries.len);
        try testing.expectEqual(null, try t.current(a, "Far"));
    }
};

test {
    _ = tests;
}
