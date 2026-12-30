//! Places code and its data in reach of each other: `near`, `far` with a small relay, in a `cave`, then `anywhere`.

const Placement = @This();

const std = @import("std");
const arch = @import("host_asm");
const sys = @import("lib_os");
const usage = @import("lib_usage");

const pages = @import("pages.zig");
const caves = @import("caves.zig");
const claims = @import("claims.zig");

/// In the order they're tried.
pub const Tier = enum { near, far, cave, anywhere };

pub const Tiers = std.EnumSet(Tier);

/// How the target gets to the code.
pub const Jump = enum {
    /// `jmp rel32`.
    near,

    /// `jmp rel32` to a `jmp [pointer]` near the target, each in a cave.
    relay,

    /// An absolute jump, which takes more bytes at the target.
    absolute,
};

pub const Request = struct {
    /// Where the jump to the code is, or what the data's for. 0 is anywhere.
    target: usize = 0,

    /// Bytes of code.
    code: usize = 0,

    /// Bytes of data, after the code.
    data: usize = 0,

    data_align: usize = 16,

    /// Data placed before that the code reads, so it has to be in reach of it.
    reach: []const usize = &.{},

    /// More code near and cave spots have to reach, like other jumps to it or in place readers.
    points: []const usize = &.{},

    /// Near spots try to reach the whole module first, since code all over it reads the data.
    wide: bool = false,

    /// Whether the target jumps to the code. Slot stubs don't.
    jump: bool = true,

    /// Fails if it can't be in reach of the target.
    only_near: bool = false,

    /// The plugin it's claimed for. Empty for Wraith's own.
    owner: []const u8 = "",
};

/// One of the things `placeGroup` puts side by side.
pub const Part = struct {
    /// What jumps to it. 0 for data.
    target: usize = 0,

    len: usize,
    alignment: usize = 16,
};

pub const Group = struct {
    parts: []const Part,

    /// What it should be near if no part jumps to it, like `Request.target`. 0 means its first reader.
    near: usize = 0,

    /// Data placed before that its code reads.
    reach: []const usize = &.{},

    /// Code that reads its data in place, which near and cave spots have to reach too.
    readers: []const usize = &.{},

    /// Like `Request.owner`.
    owner: []const u8 = "",
};

/// Empty if it didn't ask for any.
code: []u8 = &.{},

data: []u8 = &.{},
tier: Tier,
jump: Jump = .near,

/// The cave for a `.relay` jump.
relay: usize = 0,

/// The code's arena, shared with the data if they fit together, then the data's, the relay's and its pointer's.
held: [4]?*Arena = @splat(null),

linked: bool = false,

/// Of its code and data. A relay's and a cave's are their arenas'.
claimed: [2]?*claims.Claim = @splat(null),

/// Tiers it may use. Tests narrow it to force one.
pub var tiers: Tiers = .full;

/// Whether far code may get a relay. Tests turn it off for an absolute jump.
pub var relays: bool = true;

/// `error.OutOfReach` if no tier it may use has room.
pub fn place(request: Request) !Placement {
    lock.lock();
    defer lock.unlock();
    var p = try placeLocked(request);
    errdefer p.drop();
    try p.claim(request.owner);
    return p;
}

/// Bytes `parts` take side by side.
pub fn groupSize(parts: []const Part) usize {
    var at: usize = 0;
    for (parts) |part| at = std.mem.alignForward(usize, at, part.alignment) + part.len;
    return at;
}

/// Places `group`'s parts together, one Placement each in `out`. They can be freed separately.
pub fn placeGroup(group: Group, out: []Placement) !void {
    std.debug.assert(out.len == group.parts.len);
    if (group.parts.len == 0) return;
    var points: std.ArrayList(usize) = .empty;
    defer points.deinit(gpa);
    var first: usize = 0;
    var has_data = false;
    var alignment: usize = 16;
    for (group.parts) |part| {
        alignment = @max(alignment, part.alignment);
        if (part.target == 0) {
            has_data = true;
        } else if (first == 0) {
            first = part.target;
        } else try points.append(gpa, part.target);
    }
    try points.appendSlice(gpa, group.readers);
    const total = groupSize(group.parts);
    const has_code = first != 0;
    const for_data = if (group.near != 0 or group.readers.len == 0) group.near else group.readers[0];

    lock.lock();
    defer lock.unlock();
    const base = try placeLocked(.{
        .target = if (has_code) first else for_data,
        .code = if (has_code) total else 0,
        .data = if (has_code) 0 else total,
        .data_align = alignment,
        .reach = group.reach,
        .points = points.items,
        .wide = has_data,
        .jump = false,
        .owner = group.owner,
    });
    const arena = base.held[0].?;
    const start = @intFromPtr(if (has_code) base.code.ptr else base.data.ptr);
    const jump: Jump = switch (base.tier) {
        .near, .cave => .near,
        .far, .anywhere => .absolute,
    };
    var at: usize = 0;
    for (group.parts, out) |part, *p| {
        at = std.mem.alignForward(usize, at, part.alignment);
        const bytes = bytesAt(start + at, part.len);
        p.* = .{ .tier = base.tier, .held = .{ arena, null, null, null } };
        if (part.target == 0) {
            p.data = bytes;
        } else {
            p.code = bytes;
            p.jump = jump;
        }
        at += part.len;
    }
    arena.refs += @intCast(group.parts.len - 1);
    errdefer for (out) |*o| o.drop();
    for (group.parts, out) |part, *p| {
        try p.claim(group.owner);
        if (part.target != 0 and base.tier == .far and relays) try p.addRelay(part.target, group.owner);
    }
}

fn placeLocked(request: Request) !Placement {
    for (std.enums.values(Tier)) |tier| {
        if (!tiers.contains(tier) or (request.only_near and (tier == .far or tier == .anywhere))) continue;
        const found = switch (tier) {
            .near => try placeNear(request),
            .cave => try placeCave(request),
            .far => try placeFar(request),
            .anywhere => try placeAnywhere(request),
        };
        if (found) |p| return p;
    }
    return error.OutOfReach;
}

/// Bytes at `target` that jump to `entry`, somewhere in the code. Fills in the relay.
pub fn link(self: *Placement, target: usize, entry: usize) !arch.Jmp {
    var out: arch.Jmp = .{ .bytes = @splat(0xCC), .len = arch.near_jmp_len };
    switch (self.jump) {
        .near => out.bytes[0..arch.near_jmp_len].* = arch.encodeNearJmp(target, entry) orelse return error.OutOfReach,
        .relay => {
            out.bytes[0..arch.near_jmp_len].* = arch.encodeNearJmp(target, self.relay) orelse return error.OutOfReach;
            const pointer = self.held[3].?.start;
            const through = arch.encodeJmpThrough(self.relay, pointer) orelse return error.OutOfReach;
            self.linked = true;
            try sys.memory.writeCode(pointer, std.mem.asBytes(&entry));
            try sys.memory.writeCode(self.relay, &through);
        },
        .absolute => {
            out.bytes[0..arch.abs_jmp_len].* = arch.encodeAbsJmp(entry);
            out.len = arch.abs_jmp_len;
        },
    }
    return out;
}

/// How many bytes `link` writes at the target.
pub fn jumpLen(self: *const Placement) u8 {
    return if (self.jump == .absolute) arch.abs_jmp_len else arch.near_jmp_len;
}

/// Whether the relay's jump is as `link` wrote it, if it has one.
pub fn isRelayIntact(self: *const Placement) bool {
    if (!self.linked) return true;
    const through = arch.encodeJmpThrough(self.relay, self.held[3].?.start).?;
    return std.mem.eql(u8, bytesAt(self.relay, through.len), &through);
}

/// Puts the relay's caves back. Takes no locks, so it's fine with threads frozen.
pub fn unlink(self: *Placement) bool {
    if (!self.linked) return true;
    self.linked = false;
    var restored = true;
    for (self.held[2..]) |held| {
        const arena = held.?;
        sys.memory.writeCode(arena.start, arena.what.relay[0..arena.len]) catch {
            restored = false;
        };
    }
    return restored;
}

/// Unlinks it too. Code there mustn't be running.
pub fn free(self: *Placement) void {
    _ = self.unlink();
    lock.lock();
    defer lock.unlock();
    self.drop();
}

fn claim(self: *Placement, owner: []const u8) !void {
    for ([_][]u8{ self.code, self.data }, [_]claims.Kind{ .code, .memory }, &self.claimed) |bytes, kind, *c| {
        if (bytes.len > 0) c.* = try claims.add(kind, @intFromPtr(bytes.ptr), bytes.len, .of(owner));
    }
}

fn drop(self: *Placement) void {
    for (self.claimed) |c| if (c) |x| claims.drop(x);
    self.claimed = @splat(null);
    for (self.held) |a| if (a) |arena| arena.drop();
    self.held = @splat(null);
}

/// Only a relay near `from` that jumps to `to`. `free` puts its caves back.
pub fn placeRelay(from: usize, to: usize, owner: []const u8) !Placement {
    var p: Placement = .{ .tier = .far };
    {
        lock.lock();
        defer lock.unlock();
        try p.addRelay(from, owner);
    }
    if (p.jump != .relay) return error.OutOfReach;
    errdefer p.free();
    _ = try p.link(from, to);
    return p;
}

/// Whether we placed something there, like data that code has to reach.
pub fn holds(addr: usize) bool {
    lock.lock();
    defer lock.unlock();
    for (arenas.items) |a| if (a.what != .relay and addr >= a.start and addr < a.start + a.len) return true;
    return false;
}

/// A page or cave that's shared by several placements. Freed with the last one.
const Arena = struct {
    start: usize,
    len: usize,
    used: usize = 0,
    refs: u32 = 0,
    tier: Tier,

    /// A far page's zone, see `pages.zoneKey`.
    zone: usize = 0,

    /// Null for a page, which only its parts claim.
    claimed: ?*claims.Claim = null,

    what: union(enum) {
        page: pages.Slice,

        /// Writable, with its old contents.
        cave: struct { saved: []u8, was: sys.memory.Protection = .read_execute },

        /// What a relay's jump or pointer replaced. Written with `writeCode`, so protection doesn't change.
        relay: [max_relay]u8,
    },

    fn take(self: *Arena, len: usize, alignment: usize) ?usize {
        const at = std.mem.alignForward(usize, self.start + self.used, alignment);
        if (at + len > self.start + self.len) return null;
        self.used = at + len - self.start;
        self.refs += 1;
        return at;
    }

    fn drop(self: *Arena) void {
        self.refs -= 1;
        if (self.refs == 0) self.release();
    }

    fn holdsAny(self: *const Arena, list: []const usize) bool {
        for (list) |at| if (at >= self.start and at < self.start + self.len) return true;
        return false;
    }

    fn overlaps(self: *const Arena, at: usize, len: usize) bool {
        return self.start < at + len and at < self.start + self.len;
    }

    fn release(self: *Arena) void {
        for (arenas.items, 0..) |a, i| if (a == self) {
            _ = arenas.swapRemove(i);
            if (arenas.items.len == 0) arenas.clearAndFree(gpa);
            break;
        };
        switch (self.what) {
            .page => |p| pages.free(p),
            .cave => |c| {
                @memcpy(@as([*]u8, @ptrFromInt(self.start))[0..self.len], c.saved);
                restoreProtection(self.start, self.len, c.was);
                gpa.free(c.saved);
            },
            .relay => {},
        }
        if (self.claimed) |c| claims.drop(c);
        gpa.destroy(self);
    }
};

const gpa = usage.heap.named("memory");
var lock: sys.sync.Mutex = .{};
var arenas: std.ArrayList(*Arena) = .empty;

/// Caves are padding, so only small things go in one.
const max_cave = 1024;

/// The longer of a relay's jump and pointer. They're apart, as some games only have short padding.
const max_relay = @max(arch.jmp_through_len, @sizeOf(usize));

/// What a spot has to be in rel32 reach of, all of it.
const Span = struct {
    lo: usize = std.math.maxInt(usize),
    hi: usize = 0,

    fn add(self: *Span, at: usize) void {
        self.lo = @min(self.lo, at);
        self.hi = @max(self.hi, at);
    }

    fn empty(self: Span) bool {
        return self.hi < self.lo;
    }

    fn reachedBy(self: Span, start: usize, len: usize) bool {
        if (arch.near_reaches_all or self.empty()) return true;
        const end = start + len;
        return close(start, self.lo) and close(start, self.hi) and close(end, self.lo) and close(end, self.hi);
    }

    fn close(a: usize, b: usize) bool {
        return (if (a > b) a - b else b - a) < arch.near_range;
    }

    fn page(self: Span, len: usize) !?pages.Slice {
        // Windows gives each its own 64 KB of space, so the rest is for what's placed later
        const whole = std.mem.alignForward(usize, len, 1 << 16);
        return try pages.allocNearSpan(self.lo, self.hi +| 1, whole) orelse pages.allocNearSpan(self.lo, self.hi +| 1, len);
    }
};

fn reachSpan(r: Request) Span {
    var span: Span = .{};
    for (r.reach) |at| span.add(at);
    return span;
}

/// Its reach, the target and its points.
fn targetSpan(r: Request) Span {
    var span = reachSpan(r);
    span.add(r.target);
    for (r.points) |at| span.add(at);
    return span;
}

/// Data near a module's base is often read by code much further in.
fn imageSpan(r: Request) ?Span {
    const base = sys.module.containingBase(r.target) orelse return null;
    const size = sys.module.imageSize(base) catch return null;
    var span = targetSpan(r);
    span.add(base);
    span.add(base + size);
    return span;
}

fn wide(r: Request) bool {
    return r.code == 0 or r.wide;
}

const Layout = struct { total: usize, data_at: usize, alignment: usize };

fn layoutOf(r: Request) Layout {
    const data_at = if (r.data == 0) r.code else std.mem.alignForward(usize, r.code, r.data_align);
    return .{ .total = @max(data_at + r.data, 1), .data_at = data_at, .alignment = @max(16, r.data_align) };
}

fn bytesAt(at: usize, len: usize) []u8 {
    if (len == 0) return &.{};
    return @as([*]u8, @ptrFromInt(at))[0..len];
}

/// Code then data at `at`.
fn together(r: Request, at: usize, arena: *Arena, tier: Tier) Placement {
    const layout = layoutOf(r);
    return .{ .code = bytesAt(at, r.code), .data = bytesAt(at + layout.data_at, r.data), .tier = tier, .held = .{ arena, null, null, null } };
}

const Filter = struct {
    cave: bool = false,
    tier: ?Tier = null,
    zone: ?usize = null,
};

/// Room in something we already hold that reaches `span`. Beside the data it reads first.
fn reuse(r: Request, span: Span, filter: Filter) ?struct { *Arena, usize } {
    const layout = layoutOf(r);
    for ([_]bool{ true, false }) |beside| for (arenas.items) |a| {
        if (a.what == .relay or (a.what == .cave) != filter.cave) continue;
        if (filter.tier) |t| if (a.tier != t) continue;
        if (filter.zone) |z| if (a.zone != z) continue;
        if (beside != a.holdsAny(r.reach) or !span.reachedBy(a.start, a.len)) continue;
        if (a.take(layout.total, layout.alignment)) |at| return .{ a, at };
    };
    return null;
}

fn addPage(page: pages.Slice, tier: Tier, zone: usize) !*Arena {
    errdefer pages.free(page);
    const arena = try gpa.create(Arena);
    errdefer gpa.destroy(arena);
    arena.* = .{ .start = @intFromPtr(page.ptr), .len = page.len, .tier = tier, .zone = zone, .what = .{ .page = page } };
    try arenas.append(gpa, arena);
    return arena;
}

/// Finds one with `findCave` and claims it, looking again if someone else just did.
fn claimCave(kind: claims.Kind, near: usize, len: usize, span: *const Span, target: usize, owner: []const u8) !?*claims.Claim {
    while (findCave(near, len, span, target)) |at| {
        return claims.add(kind, at, len, .of(owner)) catch |err| switch (err) {
            error.Claimed => continue,
            error.OutOfMemory => |e| return e,
        };
    }
    return null;
}

/// Takes over `claimed`, even if it fails.
fn addCave(claimed: *claims.Claim) !*Arena {
    errdefer claims.drop(claimed);
    const at = claimed.start;
    const len = claimed.len;
    const relay = claimed.kind == .relay;
    const arena = try gpa.create(Arena);
    errdefer gpa.destroy(arena);
    const there: [*]const u8 = @ptrFromInt(at);
    if (relay) {
        arena.* = .{ .start = at, .len = len, .refs = 1, .tier = .far, .claimed = claimed, .what = .{ .relay = undefined } };
        @memcpy(arena.what.relay[0..len], there[0..len]);
    } else {
        const saved = try gpa.dupe(u8, there[0..len]);
        errdefer gpa.free(saved);
        arena.* = .{ .start = at, .len = len, .tier = .cave, .claimed = claimed, .what = .{ .cave = .{ .saved = saved } } };
        arena.what.cave.was = try makeWritable(at, len);
    }
    errdefer if (!relay) restoreProtection(at, len, arena.what.cave.was);
    try arenas.append(gpa, arena);
    return arena;
}

/// Protection is per page, so skip ones another cave already made writable.
fn makeWritable(at: usize, len: usize) !sys.memory.Protection {
    var was: ?sys.memory.Protection = null;
    var page = std.mem.alignBackward(usize, at, pages.size);
    while (page < at + len) : (page += pages.size) {
        if (writableOn(page)) |other| {
            was = was orelse other;
            continue;
        }
        const old = try sys.memory.protect(page, pages.size, .read_write_execute);
        was = was orelse old;
    }
    return was.?;
}

/// Pages none of our other caves are on.
fn restoreProtection(at: usize, len: usize, was: sys.memory.Protection) void {
    var page = std.mem.alignBackward(usize, at, pages.size);
    while (page < at + len) : (page += pages.size) {
        if (writableOn(page) == null) _ = sys.memory.protect(page, pages.size, was) catch {};
    }
}

fn writableOn(page: usize) ?sys.memory.Protection {
    for (arenas.items) |a| if (a.what == .cave and a.overlaps(page, pages.size)) return a.what.cave.was;
    return null;
}

/// One in reach of `span` that isn't claimed, and not where the jump at `target` goes.
fn findCave(near: usize, len: usize, span: *const Span, target: usize) ?usize {
    const Wanted = struct { span: *const Span, target: usize };
    const wanted: Wanted = .{ .span = span, .target = target };
    return caves.findCodeCave(near, len, .{ .context = &wanted, .accept = struct {
        fn accept(context: ?*const anyopaque, at: usize, n: usize) bool {
            const w: *const Wanted = @ptrCast(@alignCast(context.?));
            const in_jump = at < w.target + arch.relocate.max_stolen_bytes and w.target < at + n;
            return !in_jump and w.span.reachedBy(at, n) and claims.isFree(at, n);
        }
    }.accept });
}

fn placeNear(r: Request) !?Placement {
    if (r.target == 0) return null;
    if (wide(r)) if (imageSpan(r)) |span| if (try nearPage(r, span)) |p| return p;
    return nearPage(r, targetSpan(r));
}

fn nearPage(r: Request, span: Span) !?Placement {
    const layout = layoutOf(r);
    if (reuse(r, span, .{})) |t| return together(r, t[1], t[0], .near);
    const page = (try span.page(layout.total)) orelse return null;
    const arena = try addPage(page, .near, 0);
    return together(r, arena.take(layout.total, layout.alignment).?, arena, .near);
}

/// Uses one cave for both if possible, or two near each other.
fn placeCave(r: Request) !?Placement {
    if (r.target == 0 or sys.module.containingBase(r.target) == null) return null;
    const layout = layoutOf(r);
    if (layout.total > max_cave) return null;
    const span = if (wide(r)) imageSpan(r) orelse targetSpan(r) else targetSpan(r);
    if (reuse(r, span, .{ .cave = true })) |t| return together(r, t[1], t[0], .cave);
    if (try newCave(r.target, layout.total, layout.alignment, span, r.owner)) |t| return together(r, t[1], t[0], .cave);
    if (r.code == 0 or r.data == 0) return null;

    const code = (try newCave(r.target, r.code, 16, span, r.owner)) orelse return null;
    var p: Placement = .{ .code = bytesAt(code[1], r.code), .tier = .cave, .held = .{ code[0], null, null, null } };
    errdefer p.drop();
    var near_code: Span = .{};
    near_code.add(code[1]);
    near_code.add(code[1] + r.code);
    const data = (try newCave(r.target, r.data, r.data_align, near_code, r.owner)) orelse {
        p.drop();
        return null;
    };
    p.held[1] = data[0];
    p.data = bytesAt(data[1], r.data);
    return p;
}

fn newCave(near: usize, len: usize, alignment: usize, span: Span, owner: []const u8) !?struct { *Arena, usize } {
    const room = len + alignment - 1;
    const arena = try addCave(try claimCave(.cave, near, room, &span, near, owner) orelse return null);
    return .{ arena, arena.take(len, alignment).? };
}

fn placeFar(r: Request) !?Placement {
    if (r.target == 0) return null;
    var p = (try pageFor(r, .far, pages.zoneKey(r.target))) orelse return null;
    errdefer p.drop();
    if (r.code == 0 or !r.jump) return p;
    p.jump = .absolute;
    if (!relays) return p;
    try p.addRelay(r.target, r.owner);
    return p;
}

/// Gives far code a relay near `target`, if there are caves for one.
fn addRelay(p: *Placement, target: usize, owner: []const u8) !void {
    const none: Span = .{};
    const jump = try addCave(try claimCave(.relay, target, arch.jmp_through_len, &none, target, owner) orelse return);
    errdefer jump.drop();
    var span: Span = .{};
    span.add(jump.start);
    p.held[3] = try addCave(try claimCave(.relay, jump.start, @sizeOf(usize), &span, target, owner) orelse return jump.drop());
    p.held[2] = jump;
    p.relay = jump.start;
    p.jump = .relay;
}

fn placeAnywhere(r: Request) !?Placement {
    var p = (try pageFor(r, .anywhere, 0)) orelse return null;
    if (r.code > 0 and r.jump and r.target != 0) p.jump = .absolute;
    return p;
}

/// A page in reach of its data, else in its zone.
fn pageFor(r: Request, tier: Tier, zone: usize) !?Placement {
    const layout = layoutOf(r);
    const span = reachSpan(r);
    const filter: Filter = if (span.empty()) .{ .tier = tier, .zone = zone } else .{};
    if (reuse(r, span, filter)) |t| return together(r, t[1], t[0], tier);
    const page = if (!span.empty())
        (try span.page(layout.total)) orelse return null
    else if (tier == .far)
        try pages.allocFar(r.target, layout.total)
    else
        try pages.allocAny(layout.total);
    const arena = try addPage(page, tier, zone);
    return together(r, arena.take(layout.total, layout.alignment).?, arena, tier);
}

const tests = struct {
    const testing = std.testing;
    const builtin = @import("builtin");

    noinline fn target(a: u32) callconv(.c) u32 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x + 1;
    }

    noinline fn otherTarget(a: u32) callconv(.c) u32 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x + 2;
    }

    fn only(tier: Tier) void {
        tiers = .initOne(tier);
    }

    fn reset() void {
        tiers = .full;
        relays = true;
    }

    fn reaches(a: usize, b: usize) bool {
        const s: Span = .{ .lo = b, .hi = b };
        return s.reachedBy(a, 1);
    }

    /// `mov eax, [rip+data]` then `ret`, on x64. A plain `mov eax, [data]` on x86.
    fn writeReader(code: []u8, data: usize) void {
        const at = @intFromPtr(code.ptr);
        if (builtin.cpu.arch == .x86_64) {
            const rel: i32 = @intCast(@as(isize, @bitCast(data -% (at + 6))));
            code[0..2].* = .{ 0x8B, 0x05 };
            std.mem.writeInt(i32, code[2..6], rel, .little);
            code[6] = 0xC3;
        } else {
            code[0] = 0xA1;
            std.mem.writeInt(u32, code[1..5], @intCast(data), .little);
            code[5] = 0xC3;
        }
    }

    test "code and its data reach each other in every tier" {
        defer reset();
        const at = @intFromPtr(&target);
        for (std.enums.values(Tier), 0..) |tier, i| {
            only(tier);
            var p = place(.{ .target = at, .code = 16, .data = 4 }) catch |err| {
                // The test exe might have no padding to spare
                if (tier == .cave and err == error.OutOfReach) continue;
                return err;
            };
            defer p.free();
            try testing.expectEqual(tier, p.tier);
            const data = @intFromPtr(p.data.ptr);
            try testing.expect(reaches(@intFromPtr(p.code.ptr), data));
            try testing.expect(holds(data));
            switch (tier) {
                .near, .cave => try testing.expectEqual(Jump.near, p.jump),
                .far => try testing.expect(p.jump != .near),
                .anywhere => try testing.expectEqual(Jump.absolute, p.jump),
            }
            if (tier == .near or tier == .cave) try testing.expect(reaches(@intFromPtr(p.code.ptr), at));

            std.mem.writeInt(u32, p.data[0..4], 0x1234 + @as(u32, @intCast(i)), .little);
            writeReader(p.code, data);
            const read: *const fn () callconv(.c) u32 = @ptrCast(p.code.ptr);
            try testing.expectEqual(0x1234 + @as(u32, @intCast(i)), read());
        }
    }

    test "data on its own near a module reaches all of it" {
        if (arch.near_reaches_all) return error.SkipZigTest;
        defer reset();
        only(.near);
        const base = sys.module.mainBase();
        const image = try sys.module.imageSize(base);
        var p = try place(.{ .target = base, .data = 64 });
        defer p.free();
        const at = @intFromPtr(p.data.ptr);
        for ([_]usize{ base, base + image - 8 }) |from| try testing.expect(reaches(from, at) and reaches(from, at + 63));
    }

    test "a group's parts land together, in reach of each other and their targets, in every tier" {
        defer reset();
        const at = @intFromPtr(&target);
        const other = @intFromPtr(&otherTarget);
        for (std.enums.values(Tier)) |tier| {
            only(tier);
            var out: [3]Placement = undefined;
            const parts = [_]Part{ .{ .len = 8, .alignment = 8 }, .{ .target = at, .len = 32 }, .{ .target = other, .len = 48 } };
            placeGroup(.{ .parts = &parts }, &out) catch |err| {
                // The test exe might have no padding to spare
                if (tier == .cave and err == error.OutOfReach) continue;
                return err;
            };
            defer for (&out) |*p| p.free();
            const data = @intFromPtr(out[0].data.ptr);
            try testing.expect(holds(data));
            for (out[1..], [_]usize{ at, other }) |p, from| {
                try testing.expectEqual(tier, p.tier);
                try testing.expectEqual(out[0].held[0], p.held[0]);
                try testing.expect(reaches(@intFromPtr(p.code.ptr), data));
                switch (tier) {
                    .near, .cave => {
                        try testing.expectEqual(Jump.near, p.jump);
                        try testing.expect(reaches(@intFromPtr(p.code.ptr), from));
                    },
                    .far => try testing.expect(p.jump != .near),
                    .anywhere => try testing.expectEqual(Jump.absolute, p.jump),
                }
            }
            std.mem.writeInt(u32, out[0].data[0..4], 77, .little);
            writeReader(out[2].code, data);
            const read: *const fn () callconv(.c) u32 = @ptrCast(out[2].code.ptr);
            try testing.expectEqual(77, read());
        }
    }

    test "a group too big for a cave goes far as one" {
        defer reset();
        tiers = .initMany(&.{ .cave, .far });
        const at = @intFromPtr(&target);
        var out: [2]Placement = undefined;
        const parts = [_]Part{ .{ .len = 600 }, .{ .target = at, .len = 600 } };
        try placeGroup(.{ .parts = &parts }, &out);
        defer for (&out) |*p| p.free();
        try testing.expectEqual(Tier.far, out[1].tier);
        try testing.expect(reaches(@intFromPtr(out[1].code.ptr), @intFromPtr(out[0].data.ptr) + 599));
    }

    test "far comes before a cave, unless it has to be near" {
        defer reset();
        tiers = .initMany(&.{ .cave, .far });
        var out: [2]Placement = undefined;
        try placeGroup(.{ .parts = &.{ .{ .len = 8 }, .{ .len = 8 } }, .near = @intFromPtr(&target) }, &out);
        defer for (&out) |*p| p.free();
        for (out) |p| try testing.expectEqual(Tier.far, p.tier);
        try testing.expectEqual(out[0].held[0], out[1].held[0]);
        var cave = place(.{ .target = @intFromPtr(&target), .data = 8, .only_near = true }) catch return error.SkipZigTest;
        defer cave.free();
        try testing.expectEqual(Tier.cave, cave.tier);
    }

    test "a group's cave goes back when its last part does" {
        defer reset();
        only(.cave);
        const at = @intFromPtr(&target);
        var out: [2]Placement = undefined;
        const parts = [_]Part{ .{ .len = 16 }, .{ .target = at, .len = 16 } };
        placeGroup(.{ .parts = &parts }, &out) catch return error.SkipZigTest;
        const arena = out[0].held[0].?;
        const start = arena.start;
        const before = try testing.allocator.dupe(u8, arena.what.cave.saved);
        defer testing.allocator.free(before);
        const data = @intFromPtr(out[0].data.ptr);
        @memset(out[0].data, 0x5A);
        @memset(out[1].code, 0xCC);
        out[0].free();
        try testing.expect(holds(data));
        out[1].free();
        try testing.expect(!holds(data));
        try testing.expectEqualSlices(u8, before, @as([*]const u8, @ptrFromInt(start))[0..before.len]);
    }

    test "code placed after its data lands in reach of it" {
        defer reset();
        const at = @intFromPtr(&target);
        for ([_]Tier{ .near, .far, .anywhere }) |tier| {
            only(tier);
            var data = try place(.{ .target = if (tier == .anywhere) 0 else at, .data = 8 });
            defer data.free();
            const where = @intFromPtr(data.data.ptr);
            var code = try place(.{ .target = at, .code = 32, .reach = &.{where} });
            defer code.free();
            try testing.expect(reaches(@intFromPtr(code.code.ptr), where));
            // Beside it, in the room its page had left
            try testing.expectEqual(data.held[0], code.held[0]);
        }
    }

    test "far code goes through a relay, or jumps absolutely" {
        defer reset();
        const at = @intFromPtr(&target);
        only(.far);
        {
            var p = try place(.{ .target = at, .code = 16 });
            defer p.free();
            if (p.jump != .relay) return error.SkipZigTest;
            try testing.expect(reaches(p.relay, at));
            const there: *const [arch.jmp_through_len]u8 = @ptrFromInt(p.relay);
            const pointer: *const [@sizeOf(usize)]u8 = @ptrFromInt(p.held[3].?.start);
            const before = there.*;
            const pointer_before = pointer.*;
            const jmp = try p.link(at, @intFromPtr(p.code.ptr));
            try testing.expectEqual(arch.near_jmp_len, jmp.len);
            try testing.expectEqualSlices(u8, &arch.encodeJmpThrough(p.relay, @intFromPtr(pointer)).?, there);
            try testing.expectEqual(@intFromPtr(p.code.ptr), std.mem.readInt(usize, pointer, .little));
            try testing.expect(p.unlink());
            try testing.expectEqualSlices(u8, &before, there);
            try testing.expectEqualSlices(u8, &pointer_before, pointer);
        }
        relays = false;
        var p = try place(.{ .target = at, .code = 16 });
        defer p.free();
        try testing.expectEqual(Jump.absolute, p.jump);
        try testing.expectEqual(arch.abs_jmp_len, (try p.link(at, @intFromPtr(p.code.ptr))).len);
    }

    test "a relay stays out of what its jump goes over" {
        defer reset();
        const gap = findCave(@intFromPtr(&target), arch.jmp_through_len, &.{}, 0) orelse return error.SkipZigTest;
        var p = placeRelay(gap, @intFromPtr(&target), "") catch return error.SkipZigTest;
        defer p.free();
        for (p.held[2..]) |held| try testing.expect(!held.?.overlaps(gap, arch.near_jmp_len));
    }

    test "nothing goes where it's claimed" {
        defer reset();
        const at = @intFromPtr(&target);
        const gap = findCave(at, arch.jmp_through_len, &.{}, at) orelse return error.SkipZigTest;
        const claimed = try claims.add(.reserved, gap, arch.jmp_through_len, .of("a"));
        defer claims.drop(claimed);
        var p = placeRelay(at, at, "a") catch return error.SkipZigTest;
        defer p.free();
        for (p.held[2..]) |held| try testing.expect(!held.?.overlaps(gap, arch.jmp_through_len));
        try testing.expect(!claims.isFree(p.relay, 1));
    }

    test "caves are held, writable while ours, and put back" {
        defer reset();
        only(.cave);
        const at = @intFromPtr(&target);
        var p = place(.{ .target = at, .data = 16 }) catch return error.SkipZigTest;
        const data = @intFromPtr(p.data.ptr);
        const arena = p.held[0].?;
        const start = arena.start;
        const before = try testing.allocator.dupe(u8, arena.what.cave.saved);
        defer testing.allocator.free(before);
        try testing.expect(holds(data));
        try testing.expect(sys.memory.regionFrom(data).?.writable);
        @memset(p.data, 0x5A);

        // It's reserved for us, and our own don't overlap
        if (findCave(at, 16, &.{}, at)) |other| try testing.expect(other + 16 <= start or other >= start + before.len);
        if (place(.{ .target = at, .data = 16 })) |placed| {
            var second = placed;
            const second_at = @intFromPtr(second.data.ptr);
            try testing.expect(second_at + 16 <= data or second_at >= data + 16);
            second.free();
        } else |_| {}

        p.free();
        try testing.expectEqualSlices(u8, before, @as([*]const u8, @ptrFromInt(start))[0..before.len]);
        try testing.expect(!sys.memory.regionFrom(data).?.writable);
        try testing.expect(!holds(data));
    }
};

test {
    _ = tests;
}
