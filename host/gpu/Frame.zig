//! What a game drew in one frame, as its lists were given to the graphics card.

const std = @import("std");
const Point = @import("Point.zig");
const Program = @import("Program.zig");
const W = @import("wraith").Wraith;

const Frame = @This();

arena: std.heap.ArenaAllocator,
commands: std.ArrayList(Command) = .empty,

/// Of every command.
textures: std.ArrayList(W.DrawnTexture) = .empty,

/// What was drawn into, each once.
targets: std.ArrayList([]const W.DrawnTarget) = .empty,

programs: std.ArrayList(Drawer) = .empty,

/// Their places by handle.
known: std.hash_map.Auto(u64, u32) = .empty,

/// Lists begun before it was taken.
missed: u32 = 0,

/// Once it's `finish`ed.
passes: []W.DrawnPass = &.{},

given: []W.DrawnCommand = &.{},

/// Whatever there's none of.
pub const none = std.math.maxInt(u32);

pub const Span = struct { first: u32 = 0, count: u32 = 0 };

pub const Command = struct {
    it: W.DrawnCommand,

    /// Its place in `targets`, or `none`.
    targets: u32 = none,

    /// In `textures`.
    textures: Span = .{},

    /// Its place in `programs`, or `none`.
    program: u32 = none,

    /// Null for what doesn't draw, or if it isn't known.
    state: ?W.DrawState = null,

    /// The game's name for what it's part of.
    name: []const u8 = "",

    /// Marks of the clock around it and those like it after it, or `none`.
    begin: u32 = none,

    end: u32 = none,

    /// How many of its queue's ticks are a second.
    rate: u64 = 0,

    /// Made right after it.
    copies: []const Copy = &.{},

    /// Of what it reads, made right before it. Only what's changed since the last.
    before: []const Copy = &.{},

    spots: Spots = .{},

    /// A depth it's only tested against.
    tests: ?Tested = null,
};

pub const Tested = struct { handle: u64, layer: u32 };

/// Which pixels it wrote.
pub const Spots = struct {
    /// Its number in their lists, or `none`.
    draw: u32 = none,

    /// Of what it was drawn into.
    size: [2]u32 = .{ 0, 0 },

    /// Where it was drawn to.
    view: Point.Viewport = undefined,

    /// Its rows start at the bottom.
    is_up: bool = false,
};

/// Of what's in a target, and its number.
pub const Copy = struct {
    handle: u64,
    level: u32,
    layer: u32,
    number: u32,

    /// How often it had been written, for one that's only read, if every write's told of.
    writes: ?u32 = null,

    pub fn isOf(c: *const Copy, target: anytype) bool {
        return c.handle == target.handle and c.level == target.level and c.layer == target.layer;
    }
};

/// What something's drawn with, whose shaders can each be by themselves.
pub const Drawer = struct { handle: u64, shaders: []const W.SeenShader };

pub fn create(a: std.mem.Allocator) error{OutOfMemory}!*Frame {
    const f = try a.create(Frame);
    f.* = .{ .arena = .init(a) };
    return f;
}

pub fn destroy(f: *Frame) void {
    const a = f.arena.child_allocator;
    f.arena.deinit();
    a.destroy(f);
}

/// Empty again, to take the next.
pub fn clear(f: *Frame) void {
    _ = f.arena.reset(.retain_capacity);
    f.* = .{ .arena = f.arena };
}

/// The place of `parts` in `programs`, or `none` for none.
pub fn programOf(f: *Frame, parts: []const *const Program) error{OutOfMemory}!u32 {
    if (parts.len == 0) return none;
    var key = parts[0].handle;
    for (parts[1..]) |p| key = std.hash.int(key) ^ p.handle;
    const a = f.arena.allocator();
    const entry = try f.known.getOrPut(a, key);
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = @intCast(f.programs.items.len);
    var shaders: std.ArrayList(W.SeenShader) = .empty;
    for (parts) |p| for (p.stages) |s| try shaders.append(a, p.seen(s));
    try f.programs.append(a, .{ .handle = parts[0].handle, .shaders = shaders.items });
    return entry.value_ptr.*;
}

/// Adds all of `o`'s commands after its own.
pub fn append(f: *Frame, o: *const Frame) error{OutOfMemory}!void {
    const a = f.arena.allocator();
    try f.commands.ensureUnusedCapacity(a, o.commands.items.len);
    const targets = try a.alloc(u32, o.targets.items.len);
    for (targets, o.targets.items) |*to, all| to.* = try f.intoOf(all);
    const programs = try a.alloc(u32, o.programs.items.len);
    var it = o.known.iterator();
    while (it.next()) |kv| {
        const entry = try f.known.getOrPut(a, kv.key_ptr.*);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(f.programs.items.len);
            const one = &o.programs.items[kv.value_ptr.*];
            try f.programs.append(a, .{ .handle = one.handle, .shaders = try a.dupe(W.SeenShader, one.shaders) });
        }
        programs[kv.value_ptr.*] = entry.value_ptr.*;
    }
    const first: u32 = @intCast(f.textures.items.len);
    try f.textures.appendSlice(a, o.textures.items);
    for (o.commands.items) |*c| {
        var x = c.*;
        if (x.targets != none) x.targets = targets[x.targets];
        if (x.program != none) x.program = programs[x.program];
        x.textures.first += first;
        x.name = try a.dupe(u8, x.name);
        x.copies = try a.dupe(Copy, x.copies);
        x.before = try a.dupe(Copy, x.before);
        f.commands.appendAssumeCapacity(x);
    }
    f.missed += o.missed;
}

/// The place of `targets`, copied if they're new.
pub fn intoOf(f: *Frame, targets: []const W.DrawnTarget) error{OutOfMemory}!u32 {
    if (targets.len == 0) return none;
    var i = f.targets.items.len;
    while (i != 0) {
        i -= 1;
        if (isSame(f.targets.items[i], targets)) return @intCast(i);
    }
    const a = f.arena.allocator();
    try f.targets.append(a, try a.dupe(W.DrawnTarget, targets));
    return @intCast(f.targets.items.len - 1);
}

fn isSame(x: []const W.DrawnTarget, y: []const W.DrawnTarget) bool {
    if (x.len != y.len) return false;
    for (x, y) |*i, *j| if (!isSamePart(i, j)) return false;
    return true;
}

fn isSamePart(x: *const W.DrawnTarget, y: *const W.DrawnTarget) bool {
    return x.handle == y.handle and x.level == y.level and x.layer == y.layer;
}

fn has(f: *const Frame, targets: u32, one: *const W.DrawnTarget) bool {
    if (targets == none) return false;
    for (f.targets.items[targets]) |*t| if (isSamePart(t, one)) return true;
    return false;
}

/// What a command does decides which pass it's in, if that isn't what it draws into.
const Apart = enum {
    into,
    compute,
    copies,
    unknown,

    fn of(kind: W.DrawnKind, has_targets: bool) Apart {
        return switch (kind) {
            .draw => .into,
            .clear => if (has_targets) .into else .compute,
            .dispatch, .rays => .compute,
            .copy, .resolve => .copies,
            else => .unknown,
        };
    }
};

/// Whether what draws into `had` is in the same pass as `next`, which draws into `into`.
pub fn goesOn(kind: W.DrawnKind, had: anytype, next: W.DrawnKind, into: @TypeOf(had)) bool {
    const was: Apart = .of(kind, had.len != 0);
    const is: Apart = .of(next, into.len != 0);
    if (was != .into or is != .into) return was == is and is != .unknown;
    if (had.len == 0 or had.len > into.len) return false;
    // It may have been cleared for that, or have been a pass of its own
    if (next != .draw and !(next == .clear and kind == .clear)) return false;
    if (!(next == .draw and kind == .clear) and had.len != into.len) return false;
    for (had) |*x| for (into) |*y| {
        if (x.handle == y.handle and x.level == y.level and x.layer == y.layer) break;
    } else return false;
    return true;
}

fn intoAt(f: *const Frame, i: usize) []const W.DrawnTarget {
    const c = &f.commands.items[i];
    return if (c.targets == none) &.{} else f.targets.items[c.targets];
}

/// Whether the command after `i` is in its pass.
fn goesOnAfter(f: *const Frame, i: usize) bool {
    const all = f.commands.items;
    return goesOn(all[i].it.kind, f.intoAt(i), all[i + 1].it.kind, f.intoAt(i + 1));
}

/// What the pass that ended before the last `after` commands wrote. Empty if it hasn't ended, or that's been copied.
pub fn ended(f: *Frame, after: usize) error{OutOfMemory}![]const W.DrawnTarget {
    const all = f.commands.items;
    if (all.len <= after) return &.{};
    const last = all.len - after - 1;
    if (all[last].copies.len != 0 or (after != 0 and f.goesOnAfter(last))) return &.{};
    var out: std.ArrayList(W.DrawnTarget) = .empty;
    const a = f.arena.allocator();
    if (Apart.of(all[last].it.kind, all[last].targets != none) == .into) try out.appendSlice(a, f.intoAt(last));
    var i = last;
    while (true) : (i -= 1) {
        const span = all[i].textures;
        for (f.textures.items[span.first..][0..span.count]) |*t| if (isLeft(t)) {
            for (out.items) |*o| {
                if (o.handle == t.handle) break;
            } else try out.append(a, .{ .handle = t.handle, .size = .{ .width = 0, .height = 0 }, .format = .from("") });
        };
        if (i == 0 or all[i - 1].copies.len != 0 or !f.goesOnAfter(i - 1)) return out.items;
    }
}

/// Whether there's a copy of it as its pass ends. Only the biggest level's shown.
pub fn isLeft(t: *const W.DrawnTexture) bool {
    return t.written and t.level == 0;
}

/// The last copy of what's in `handle` in `count` commands from `first` on.
pub fn copyOf(f: *const Frame, first: u32, count: u32, handle: u64) ?u32 {
    var i = first + count;
    while (i > first) {
        i -= 1;
        const c = &f.commands.items[i];
        for ([_][]const Copy{ c.copies, c.before }) |all| for (all) |*x| if (x.handle == handle) return x.number;
    }
    return null;
}

/// The copy of what `handle` had as pass `pass` ended. Null if it isn't known.
pub fn copyAfter(f: *const Frame, pass: u32, handle: u64) ?u32 {
    if (pass >= f.passes.len) return null;
    const end = f.passes[pass].first + f.passes[pass].count;
    if (f.copyOf(0, end, handle)) |n| return n;
    // It's still as the first to use it finds it, unless that writes it
    for (f.commands.items[end..]) |*c| {
        for (c.before) |*x| if (x.handle == handle) return x.number;
        for (c.copies) |*x| if (x.handle == handle) return null;
    }
    return null;
}

/// The numbers `copyAfter` can give, in `a`.
pub fn shown(f: *const Frame, a: std.mem.Allocator) error{OutOfMemory}!std.hash_map.Auto(u32, void) {
    var out: std.hash_map.Auto(u32, void) = .empty;
    errdefer out.deinit(a);
    var parts = f.eachPass();
    while (parts.next()) |p| for (f.commands.items[p.first..][0..p.count]) |*one| for ([_][]const Copy{ one.before, one.copies }) |all| for (all) |x| {
        if (f.copyOf(p.first, p.count, x.handle)) |n| try out.put(a, n, {});
    };
    // What passes before the first use show
    var used: std.hash_map.Auto(u64, void) = .empty;
    defer used.deinit(a);
    for (f.commands.items) |*c| {
        for (c.before) |*x| if (!(try used.getOrPut(a, x.handle)).found_existing) try out.put(a, x.number, {});
        for (c.copies) |*x| try used.put(a, x.handle, {});
    }
    return out;
}

/// Every mark the clock has to tell, in order. In `a`.
pub fn marks(f: *const Frame, a: std.mem.Allocator) error{OutOfMemory}![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(a);
    for (f.commands.items) |c| {
        if (c.begin != none and c.end != none) try out.appendSlice(a, &.{ c.begin, c.end });
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    // One run's end is often the next one's start
    var n: usize = 0;
    for (out.items) |x| if (n == 0 or out.items[n - 1] != x) {
        out.items[n] = x;
        n += 1;
    };
    out.items.len = n;
    return out.toOwnedSlice(a);
}

/// What it does decides which pass it's in.
const Group = union(enum) { into: u32, compute, copies, unknown };

fn groupOf(f: *const Frame, i: usize) Group {
    const c = &f.commands.items[i];
    return switch (c.it.kind) {
        .draw => .{ .into = c.targets },
        .clear => clear: {
            if (c.targets == none) break :clear .compute;
            // With what it's cleared for, if that's next
            const cleared = &f.targets.items[c.targets][0];
            const next = for (f.commands.items[i + 1 ..]) |*x| {
                if (x.it.kind != .clear or x.targets == none) break x;
            } else break :clear .{ .into = c.targets };
            break :clear .{ .into = if (next.it.kind == .draw and f.has(next.targets, cleared)) next.targets else c.targets };
        },
        else => |kind| switch (Apart.of(kind, false)) {
            .compute => .compute,
            .copies => .copies,
            else => .unknown,
        },
    };
}

/// The commands of one pass, and its place in `targets` or `none`.
pub const Part = struct { first: u32, count: u32, into: u32 };

/// Its passes in order.
pub const Parts = struct {
    f: *const Frame,
    at: u32 = 0,

    pub fn next(p: *Parts) ?Part {
        const all = p.f.commands.items;
        if (p.at >= all.len) return null;
        const first = p.at;
        const group = p.f.groupOf(first);
        p.at += 1;
        while (p.at < all.len) : (p.at += 1) {
            const c = &all[p.at];
            // What's cleared as it's drawn into
            const is_cleared = c.it.kind == .clear and c.targets != none and group == .into and p.f.has(group.into, &p.f.targets.items[c.targets][0]);
            if (!is_cleared and !std.meta.eql(p.f.groupOf(p.at), group)) break;
        }
        return .{ .first = first, .count = p.at - first, .into = if (group == .into) group.into else none };
    }
};

pub fn eachPass(f: *const Frame) Parts {
    return .{ .f = f };
}

/// Splits it into passes, with what `times` says of each mark. Nothing's added after.
pub fn finish(f: *Frame, times: []const u64) error{OutOfMemory}!void {
    const a = f.arena.allocator();
    var out: std.ArrayList(W.DrawnPass) = .empty;
    var parts = f.eachPass();
    while (parts.next()) |p| {
        const its = f.commands.items[p.first..][0..p.count];
        const pass = try out.addOne(a);
        pass.* = .{ .name = .from(its[0].name), .first = p.first, .count = p.count, .targets = .from(if (p.into != none) f.targets.items[p.into] else &.{}) };
        for (its) |*c| {
            const nanos = nanosOf(c, times) orelse continue;
            c.it.nanos = .from(nanos);
            pass.nanos = .from((pass.nanos.get() orelse 0) + nanos);
        }
    }
    f.passes = out.items;
    f.given = try a.alloc(W.DrawnCommand, f.commands.items.len);
    for (f.given, f.commands.items) |*to, *c| to.* = c.it;
}

/// Null if it wasn't told, or can't be right.
fn nanosOf(c: *const Command, times: []const u64) ?u64 {
    if (c.begin >= times.len or c.end >= times.len or c.rate == 0) return null;
    const ticks = std.math.sub(u64, times[c.end], times[c.begin]) catch return null;
    const nanos = @as(u128, ticks) * std.time.ns_per_s / c.rate;
    // It was never marked, as nothing takes this long
    if (nanos > 10 * std.time.ns_per_s) return null;
    return @intCast(nanos);
}

const tests = struct {
    const testing = std.testing;

    test "every copy a pass shows is kept, also of what it's before the first use of" {
        const f: *Frame = try .create(testing.allocator);
        defer f.destroy();
        const a = f.arena.allocator();
        const color = [_]W.DrawnTarget{.{ .handle = 1, .size = .{ .width = 8, .height = 8 }, .format = .from("") }};
        const into = try f.intoOf(&color);
        // One pass reads 5, writes it, then reads it again
        try f.commands.append(a, .{ .it = .{ .kind = .draw, .name = .from("") }, .targets = into, .copies = &.{.{ .handle = 1, .level = 0, .layer = 0, .number = 0 }} });
        try f.commands.append(a, .{ .it = .{ .kind = .dispatch, .name = .from("") }, .before = &.{.{ .handle = 5, .level = 0, .layer = 0, .number = 1 }} });
        try f.commands.append(a, .{ .it = .{ .kind = .dispatch, .name = .from("") }, .before = &.{.{ .handle = 5, .level = 0, .layer = 0, .number = 2 }} });
        try f.commands.append(a, .{ .it = .{ .kind = .dispatch, .name = .from("") }, .copies = &.{.{ .handle = 5, .level = 0, .layer = 0, .number = 3 }} });
        try f.finish(&.{});
        try testing.expectEqual(2, f.passes.len);

        var all = try f.shown(testing.allocator);
        defer all.deinit(testing.allocator);
        try testing.expectEqual(1, f.copyAfter(0, 5));
        for (0..2) |pass| for ([_]u64{ 1, 5 }) |handle| try testing.expect(all.contains(f.copyAfter(@intCast(pass), handle).?));
        try testing.expect(!all.contains(2));
    }

    test "commands are split into passes by what they draw into, with clears going with what's next" {
        const f: *Frame = try .create(testing.allocator);
        defer f.destroy();
        const a = f.arena.allocator();
        const Of = struct {
            fn target(handle: u64) W.DrawnTarget {
                return .{ .handle = handle, .size = .{ .width = 4, .height = 4 }, .format = .from("R8_UNORM") };
            }
        };
        const both = [_]W.DrawnTarget{ Of.target(1), Of.target(2) };
        const add = struct {
            fn add(x: *Frame, kind: W.DrawnKind, targets: []const W.DrawnTarget) !void {
                try x.commands.append(x.arena.allocator(), .{ .it = .{ .kind = kind, .name = .from("") }, .targets = try x.intoOf(targets) });
            }
        }.add;
        try add(f, .clear, both[0..1]);
        try add(f, .clear, both[1..]);
        try add(f, .draw, &both);
        try add(f, .clear, both[1..]);
        try add(f, .draw, &both);
        try add(f, .dispatch, &.{});
        try add(f, .dispatch, &.{});
        try add(f, .copy, &.{});
        try add(f, .clear, &.{Of.target(3)});
        try add(f, .dispatch, &.{});
        try add(f, .draw, both[0..1]);
        f.commands.items[2].begin = 0;
        f.commands.items[2].end = 1;
        f.commands.items[2].rate = 1_000_000;
        f.commands.items[4].begin = 1;
        f.commands.items[4].end = 3;
        f.commands.items[4].rate = 1_000_000;
        // Its queue never got there
        f.commands.items[5].begin = 3;
        f.commands.items[5].end = 2;
        f.commands.items[5].rate = 1_000_000;
        try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, try f.marks(a));
        try f.finish(&.{ 100, 105, 0, 115 });
        var got: std.ArrayList([3]u32) = .empty;
        for (f.passes) |p| try got.append(a, .{ p.first, p.count, @intCast(p.targets.len) });
        try testing.expectEqualSlices([3]u32, &.{ .{ 0, 5, 2 }, .{ 5, 2, 0 }, .{ 7, 1, 0 }, .{ 8, 1, 1 }, .{ 9, 1, 0 }, .{ 10, 1, 1 } }, got.items);
        try testing.expectEqual(15_000, f.passes[0].nanos.get());
        try testing.expectEqual(5_000, f.commands.items[2].it.nanos.get());
        try testing.expectEqual(null, f.passes[1].nanos.get());
    }

    test "what a pass draws into or writes is copied as it ends, and it has the last" {
        const a = testing.allocator;
        const f: *Frame = try .create(a);
        defer f.destroy();
        const color = [_]W.DrawnTarget{.{ .handle = 1, .size = .{ .width = 4, .height = 4 }, .format = .from("R8_UNORM") }};
        const depth = [_]W.DrawnTarget{.{ .handle = 2, .size = .{ .width = 4, .height = 4 }, .format = .from("D32_FLOAT"), .depth = true }};
        const both = color ++ depth;
        const Step = struct { W.DrawnKind, []const W.DrawnTarget, ?usize };

        // How many are copied of the one before it
        const steps = [_]Step{
            .{ .clear, &depth, null },
            .{ .draw, &both, null },
            .{ .draw, &both, null },
            .{ .clear, &depth, 2 },
            .{ .draw, &color, 1 },
            .{ .dispatch, &.{}, 1 },
            .{ .draw, &both, null },
            .{ .copy, &.{}, 2 },
            .{ .resolve, &.{}, null },
            .{ .dispatch, &.{}, 1 },
        };
        var number: u32 = 0;
        for (steps, 0..) |s, i| {
            const arena = f.arena.allocator();
            const first: u32 = @intCast(f.textures.items.len);
            // The smaller level isn't what's shown
            if (s[0] == .copy or s[0] == .resolve) try f.textures.appendSlice(arena, &.{ .{ .handle = 1 }, .{ .handle = 3, .written = true }, .{ .handle = 4, .level = 1, .written = true } });
            try f.commands.append(arena, .{ .it = .{ .kind = s[0], .name = .from("") }, .targets = try f.intoOf(s[1]), .textures = .{ .first = first, .count = @intCast(f.textures.items.len - first) } });
            const had = try f.ended(1);
            try testing.expectEqual(s[2] orelse 0, had.len);
            const its = try arena.alloc(Copy, had.len);
            for (its, 0..) |*c, n| {
                c.* = .{ .handle = had[n].handle, .level = 0, .layer = 0, .number = number };
                number += 1;
            }
            if (i != 0) f.commands.items[i - 1].copies = its;
        }
        try testing.expectEqual(0, (try f.ended(0)).len);
        try f.finish(&.{});
        try testing.expectEqual(6, f.passes.len);

        // The first's depth is cleared again as it ends
        for ([_]struct { usize, u64, ?u32 }{ .{ 0, 1, 0 }, .{ 0, 2, 2 }, .{ 1, 1, 3 }, .{ 1, 2, null }, .{ 3, 1, 4 }, .{ 3, 2, 5 }, .{ 4, 3, 6 }, .{ 4, 1, null } }) |x| {
            const pass, const handle, const wanted = x;
            try testing.expectEqual(wanted, f.copyOf(f.passes[pass].first, f.passes[pass].count, handle));
        }
    }
};

test {
    _ = tests;
}
