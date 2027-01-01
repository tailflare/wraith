//! What a game drew in one frame, in the order the GPU got it.

const std = @import("std");
const Point = @import("Point.zig");
const Program = @import("Program.zig");
const W = @import("wraith").Wraith;

const Frame = @This();

arena: std.heap.ArenaAllocator,
commands: std.ArrayList(Command) = .empty,

textures: std.ArrayList(W.DrawnTexture) = .empty,

targets: std.ArrayList([]const W.DrawnTarget) = .empty,

programs: std.ArrayList(Drawer) = .empty,

/// Indices into `programs`, by a hash of the handles.
known: std.hash_map.Auto(u64, u32) = .empty,

/// Command lists begun before the capture, or that couldn't be recorded.
missed: u32 = 0,

/// Set by `finish`.
passes: []W.DrawnPass = &.{},

given: []W.DrawnCommand = &.{},

pub const none = std.math.maxInt(u32);

pub const Span = struct { first: u32 = 0, count: u32 = 0 };

pub const Command = struct {
    it: W.DrawnCommand,

    /// Index into `targets`, or `none`.
    targets: u32 = none,

    textures: Span = .{},

    /// Index into `programs`, or `none`.
    program: u32 = none,

    state: ?W.DrawState = null,

    name: []const u8 = "",

    /// Clock marks around it and the alike commands after it, or `none`.
    begin: u32 = none,

    end: u32 = none,

    /// Clock ticks per second.
    rate: u64 = 0,

    copies: []const Copy = &.{},

    /// Copies of what it reads, made right before it if changed since the last.
    before: []const Copy = &.{},

    spots: Spots = .{},

    /// A depth target it tests against but doesn't write.
    tests: ?Tested = null,
};

pub const Tested = struct { handle: u64, layer: u32 };

pub const Spots = struct {
    /// The draw's number in the pixel lists, or `none`.
    draw: u32 = none,

    size: [2]u32 = .{ 0, 0 },

    view: Point.Viewport = undefined,

    /// Rows start at the bottom.
    is_up: bool = false,
};

pub const Copy = struct {
    handle: u64,
    level: u32,
    layer: u32,
    number: u32,

    /// How often it had been written, if it's only read and every write is known.
    writes: ?u32 = null,

    pub fn isOf(c: *const Copy, target: anytype) bool {
        return c.handle == target.handle and c.level == target.level and c.layer == target.layer;
    }
};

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

pub fn clear(f: *Frame) void {
    _ = f.arena.reset(.retain_capacity);
    f.* = .{ .arena = f.arena };
}

/// Added if new. `none` if empty.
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

/// Copied in if new.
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

/// What decides a command's pass if its targets don't.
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

/// `next`, drawing into `into`, continues the pass of a `kind` that drew into `had`.
pub fn goesOn(kind: W.DrawnKind, had: anytype, next: W.DrawnKind, into: @TypeOf(had)) bool {
    const was: Apart = .of(kind, had.len != 0);
    const is: Apart = .of(next, into.len != 0);
    if (was != .into or is != .into) return was == is and is != .unknown;
    if (had.len == 0 or had.len > into.len) return false;
    // The clear may be for this draw, or a pass of its own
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

fn goesOnAfter(f: *const Frame, i: usize) bool {
    const all = f.commands.items;
    return goesOn(all[i].it.kind, f.intoAt(i), all[i + 1].it.kind, f.intoAt(i + 1));
}

/// Empty if the pass hasn't ended, or was already copied.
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
        }
        if (i == 0 or all[i - 1].copies.len != 0 or !f.goesOnAfter(i - 1)) return out.items;
    }
}

/// Copied when its pass ends. Only the largest level is shown.
pub fn isLeft(t: *const W.DrawnTexture) bool {
    return t.written and t.level == 0;
}

/// The last copy of `handle` in the `count` commands from `first` on.
pub fn copyOf(f: *const Frame, first: u32, count: u32, handle: u64) ?u32 {
    var i = first + count;
    while (i > first) {
        i -= 1;
        const c = &f.commands.items[i];
        for ([_][]const Copy{ c.copies, c.before }) |all| for (all) |*x| if (x.handle == handle) return x.number;
    }
    return null;
}

/// `handle` as it was when `pass` ended.
pub fn copyAfter(f: *const Frame, pass: u32, handle: u64) ?u32 {
    if (pass >= f.passes.len) return null;
    const end = f.passes[pass].first + f.passes[pass].count;
    if (f.copyOf(0, end, handle)) |n| return n;
    // Otherwise it's unchanged until its next use, unless that writes it
    for (f.commands.items[end..]) |*c| {
        for (c.before) |*x| if (x.handle == handle) return x.number;
        for (c.copies) |*x| if (x.handle == handle) return null;
    }
    return null;
}

/// What `copyAfter` can return, allocated with `a`.
pub fn shown(f: *const Frame, a: std.mem.Allocator) error{OutOfMemory}!std.hash_map.Auto(u32, void) {
    var out: std.hash_map.Auto(u32, void) = .empty;
    errdefer out.deinit(a);
    var parts = f.eachPass();
    while (parts.next()) |p| for (f.commands.items[p.first..][0..p.count]) |*one| for ([_][]const Copy{ one.before, one.copies }) |all| for (all) |x| {
        if (f.copyOf(p.first, p.count, x.handle)) |n| try out.put(a, n, {});
    }
    var used: std.hash_map.Auto(u64, void) = .empty;
    defer used.deinit(a);
    for (f.commands.items) |*c| {
        for (c.before) |*x| if (!(try used.getOrPut(a, x.handle)).found_existing) try out.put(a, x.number, {});
        for (c.copies) |*x| try used.put(a, x.handle, {});
    }
    return out;
}

/// Every clock mark to read, in order, allocated with `a`.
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
    }
    out.items.len = n;
    return out.toOwnedSlice(a);
}

const Group = union(enum) { into: u32, compute, copies, unknown };

fn groupOf(f: *const Frame, i: usize) Group {
    const c = &f.commands.items[i];
    return switch (c.it.kind) {
        .draw => .{ .into = c.targets },
        .clear => clear: {
            if (c.targets == none) break :clear .compute;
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

/// The commands of one pass, and its index in `targets` or `none`.
pub const Part = struct { first: u32, count: u32, into: u32 };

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
            const is_cleared = c.it.kind == .clear and c.targets != none and group == .into and p.f.has(group.into, &p.f.targets.items[c.targets][0]);
            if (!is_cleared and !std.meta.eql(p.f.groupOf(p.at), group)) break;
        }
        return .{ .first = first, .count = p.at - first, .into = if (group == .into) group.into else none };
    }
};

pub fn eachPass(f: *const Frame) Parts {
    return .{ .f = f };
}

/// Splits it into passes. Add nothing after this.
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

/// Null if the time can't be right.
fn nanosOf(c: *const Command, times: []const u64) ?u64 {
    if (c.begin >= times.len or c.end >= times.len or c.rate == 0) return null;
    const ticks = std.math.sub(u64, times[c.end], times[c.begin]) catch return null;
    const nanos = @as(u128, ticks) * std.time.ns_per_s / c.rate;
    // The mark was never written, as nothing takes this long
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
        // The queue never got to this mark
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

        for ([_]struct { usize, u64, ?u32 }{ .{ 0, 1, 0 }, .{ 0, 2, 2 }, .{ 1, 1, 3 }, .{ 1, 2, null }, .{ 3, 1, 4 }, .{ 3, 2, 5 }, .{ 4, 3, 6 }, .{ 4, 1, null } }) |x| {
            const pass, const handle, const wanted = x;
            try testing.expectEqual(wanted, f.copyOf(f.passes[pass].first, f.passes[pass].count, handle));
        }
    }
};

test {
    _ = tests;
}
