//! Writes down what a game's list does until it's run. `l` is the API's own of one, and `u` its `Uses`.

const std = @import("std");
const gpu = @import("lib_gpu");
const root = @import("root.zig");
const Frame = @import("Frame.zig");
const Program = @import("Program.zig");
const W = @import("wraith").Wraith;

const none = Frame.none;

pub const Noted = struct {
    it: W.DrawnCommand,

    /// Its place in the list's `targets`, or `none`.
    targets: u32 = none,

    textures: Frame.Span = .{},
    name: []const u8 = "",
    program: []const *const Program = &.{},
    begin: u32 = none,
    end: u32 = none,

    /// As `Frame.Command` has it.
    copies: []const Frame.Copy = &.{},

    spots: Frame.Spots = .{},

    fn isLike(n: *const Noted, o: *const Noted) bool {
        return n.targets == o.targets and std.mem.eql(*const Program, n.program, o.program) and n.it.kind == o.it.kind;
    }
};

/// What's known of a target.
pub const About = struct { width: u32, height: u32, format: []const u8 };

/// It's out of memory, so what's written down isn't all of it.
pub fn lose(l: anytype) void {
    l.taken_in = 0;
}

/// A place for `all`, in its arena.
pub fn addInto(l: anytype, all: std.meta.Elem(@TypeOf(l.targets.items))) !u32 {
    if (all.len == 0) return none;
    try l.targets.append(l.arena.allocator(), all);
    return @intCast(l.targets.items.len - 1);
}

/// Before it's done, so what `l.mark(list)` marks is where it starts.
pub fn note(l: anytype, list: anytype, given: Noted, textures: []const std.meta.Elem(@TypeOf(l.textures.items))) !void {
    const arena = l.arena.allocator();
    var n = given;
    n.textures = .{ .first = @intCast(l.textures.items.len), .count = @intCast(textures.len) };
    n.name = l.names.getLastOrNull() orelse "";
    n.begin = none;
    n.end = none;
    try l.commands.ensureUnusedCapacity(arena, 1);
    try l.textures.appendSlice(arena, textures);
    if (l.canMark() and (l.run == none or !l.commands.items[l.run].isLike(&n))) {
        n.begin = l.mark(list);
        if (l.run != none) l.commands.items[l.run].end = n.begin;
        l.run = @intCast(l.commands.items.len);
    }
    l.commands.appendAssumeCapacity(n);
}

pub fn endRun(l: anytype, list: anytype) void {
    if (l.clock == null) return;
    if (l.run != none) l.commands.items[l.run].end = l.mark(list);
    l.run = none;
}

/// What `n` draws into, if it does.
pub fn intoOf(l: anytype, n: *const Noted) std.meta.Elem(@TypeOf(l.targets.items)) {
    return if (n.targets != none and (n.it.kind == .draw or n.it.kind == .clear)) l.targets.items[n.targets] else &.{};
}

/// Whether `n` is in the last one's pass.
pub fn goesOn(l: anytype, n: *const Noted) bool {
    if (l.last == none) return false;
    const was = &l.commands.items[l.last];
    return Frame.goesOn(was.it.kind, intoOf(l, was), n.it.kind, intoOf(l, n));
}

/// Has `t` copied as the pass it's in ends.
pub fn addWrote(l: anytype, t: std.meta.Elem(@TypeOf(l.wrote.items))) !void {
    for (l.wrote.items) |*x| if (x.handle == t.handle) {
        x.* = t;
        return;
    };
    try l.wrote.append(l.arena.allocator(), t);
}

/// Whether what's to be copied has `handle`.
pub fn isDue(l: anytype, handle: u64) bool {
    if (l.due == none) return false;
    for (intoOf(l, &l.commands.items[l.due])) |*t| if (t.handle == handle) return true;
    for (l.wrote.items) |*t| if (t.handle == handle) return true;
    return false;
}

/// Copies what its pass has written, which is copied over if the pass goes on.
pub fn copyDue(u: anytype, list: anytype, l: anytype) void {
    if (l.due == none) return;
    const n = &l.commands.items[l.due];
    l.due = none;
    const into = intoOf(l, n);
    if (into.len == 0 and l.wrote.items.len == 0) return;
    if (!u.isWhole(l)) return;
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const s = if (u.taking.saving) |*x| x else return;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    // So copying isn't in its time
    endRun(l, list);
    for (into) |*t| if (!isTested(t)) copyOne(u, list, l, s, t) catch return lose(l);
    for (l.wrote.items) |*t| copyOne(u, list, l, s, t) catch return lose(l);
    l.wrote.clearRetainingCapacity();
    n.copies = l.arena.allocator().dupe(Frame.Copy, l.copies.items) catch return lose(l);
}

/// Whether it's a depth that's only tested against, so it's copied as what's read is.
fn isTested(t: anytype) bool {
    return @hasField(@TypeOf(t.*), "is_read_only") and t.is_read_only;
}

fn testedBy(l: anytype, n: *const Noted) ?Frame.Tested {
    for (intoOf(l, n)) |*t| if (isTested(t) and t.level == 0) return .{ .handle = t.handle, .layer = t.layer };
    return null;
}

fn copyOne(u: anytype, list: anytype, l: anytype, s: anytype, t: anytype) !void {
    if (t.handle == 0) return;
    const had = for (l.copies.items) |*c| {
        if (c.isOf(t)) break c.number;
    } else null;
    try l.copies.ensureUnusedCapacity(l.arena.allocator(), 1);
    var copy: @TypeOf(u.taking).Copy = .{ .it = undefined };
    const old = if (had) |i| s.copies.get(i) else null;
    copy.it = if (if (old == null) @TypeOf(s.*).room() else {}) u.copyOf(list, l, s, t, old, &copy.why) else |err| err;
    if (had) |i| return s.copies.replace(i, copy);
    l.copies.appendAssumeCapacity(.{ .handle = t.handle, .level = t.level, .layer = t.layer, .number = s.add(u.a, copy) });
}

/// Adds what `given` does to the frame, as it's run on `queue`. Under the taking's lock.
pub fn ran(u: anytype, f: *Frame, queue: anytype, given: anytype, call: []const u8, rate: u64) void {
    if (given) |l| if (u.isWhole(l)) {
        const on = if (u.taking.saving != null) u.taking.deviceOn(queue) catch return lost(u, f, call) else null;
        if (on) |d| u.ranOn(l, d) catch return lost(u, f, call);
        const first = f.commands.items.len;
        if (give(u, f, l, rate)) return copyReads(u, f, on orelse return, first) catch {
            f.missed += 1;
        } else |_| {}
    };
    lost(u, f, call);
}

/// What's run isn't known.
fn lost(_: anytype, f: *Frame, call: []const u8) void {
    f.missed += 1;
    f.commands.append(f.arena.allocator(), .{ .it = .{ .kind = .unknown, .name = .from(call) } }) catch {};
}

/// Before the game's are run, as what they read can be written by others since.
fn copyReads(u: anytype, f: *Frame, on: anytype, first: usize) error{OutOfMemory}!void {
    const s = &u.taking.saving.?;
    if (s.device != on) {
        if (!@TypeOf(u.*).waits_first) return;
        // Ones that only compute can't copy in every state. The device's queue has waited for what it reads of these
        if (!on.canDraw()) for (f.commands.items[first..]) |*c| {
            for (f.textures.items[c.textures.first..][0..c.textures.count]) |*t| if (t.written) {
                _ = s.fresh.remove(t.handle);
            };
            if (c.targets != none) for (f.targets.items[c.targets]) |*t| {
                _ = s.fresh.remove(t.handle);
            };
        };
        if (!on.canDraw()) return;
    }
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    try s.copyReads(u.a, f, first, &u.of().seen, Reads(@TypeOf(u), @TypeOf(on)){ .u = u, .on = on });
    u.sendReads(on);
}

fn Reads(comptime U: type, comptime Device: type) type {
    return struct {
        u: U,
        on: Device,

        pub fn copy(r: @This(), _: *@TypeOf(r.u.taking).Saving, handle: u64, level: u32, layer: u32, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
            return r.u.copyRead(r.on, handle, level, layer, why);
        }
    };
}

fn give(u: anytype, f: *Frame, l: anytype, rate: u64) !void {
    const d = u.of();
    const a = f.arena.allocator();
    d.lock.lock();
    defer d.lock.unlock();
    try f.commands.ensureUnusedCapacity(a, l.commands.items.len);
    const into = try a.alloc(u32, l.targets.items.len);
    for (into, l.targets.items) |*to, all| {
        const targets = try a.alloc(W.DrawnTarget, all.len);
        for (targets, all) |*x, *t| {
            // A swap chain's can be unknown
            const about: About = u.aboutTarget(t.handle) orelse .{ .width = 0, .height = 0, .format = "" };
            x.* = .{ .handle = t.handle, .size = .{ .width = 0, .height = 0 }, .level = t.level, .layer = t.layer, .format = .from(about.format), .depth = t.is_depth };
            const level: u5 = @intCast(@min(t.level, 31));
            if (about.width != 0) x.size = .{ .width = @max(about.width >> level, 1), .height = @max(about.height >> level, 1) };
        }
        to.* = try f.intoOf(targets);
    }
    for (l.commands.items) |*c| {
        const first: u32 = @intCast(f.textures.items.len);
        for (l.textures.items[c.textures.first..][0..c.textures.count]) |*r| {
            const it = u.readNow(r) orelse continue;
            if (d.textures.contains(@intCast(it.handle))) try f.textures.append(a, it);
        }
        f.commands.appendAssumeCapacity(.{
            .it = c.it,
            .targets = if (c.targets != none) into[c.targets] else none,
            .textures = .{ .first = first, .count = @intCast(f.textures.items.len - first) },
            .program = try f.programOf(c.program),
            .state = if (c.program.len != 0) c.program[0].state else null,
            .name = try a.dupe(u8, c.name),
            .begin = c.begin,
            .end = c.end,
            .rate = rate,
            .copies = try a.dupe(Frame.Copy, c.copies),
            .spots = c.spots,
            .tests = if (c.it.kind == .draw) testedBy(l, c) else null,
        });
    }
}
