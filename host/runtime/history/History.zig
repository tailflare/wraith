//! The player's undo history, in one order. Each `System` undoes its own changes.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const Log = @import("shared_log");
const wraith = @import("wraith");
const differences = @import("differences.zig");
const Stored = @import("../scene/Stored.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const History = @This();

a: Allocator,
log: *Log,

/// Taken before any system's. Never call plugin code with it held.
lock: os.sync.Mutex = .{},

/// Newest last.
done: std.ArrayList(Step) = .empty,

undone: std.ArrayList(Step) = .empty,

/// Set aside for any plugin, newest last.
aside: std.ArrayList(Step) = .empty,

count: u64 = 0,

revision: u64 = 0,

watches: std.ArrayList(*Watch) = .empty,

pub const Way = enum { undo, redo };

/// Something whose changes can be undone, like the scene's state.
pub const System = struct {
    /// Null for no value. Call without locks, between `begin` and `end`.
    set: *const fn (s: *System, of: Of, from: ?*Stored, to: ?*Stored) void,

    isThere: *const fn (s: *System, of: Of) bool,

    /// Its type's name, like `Wraith.HideHud`.
    kind: *const fn (s: *System, of: Of) []const u8,

    /// Holds it in place until `end`. Null if it always stays.
    begin: ?*const fn (s: *System) void = null,
    end: ?*const fn (s: *System) void = null,
};

/// Told of each undo and redo, with no locks held.
pub const Watch = struct {
    tell: *const fn (w: *Watch, x: *const W.HistoryStep) void,
    begin: *const fn (w: *Watch) void,
    end: *const fn (w: *Watch) void,
};

/// What changed: an entity's component, or a plugin's own value.
pub const Of = union(enum) {
    component: struct { kind: *anyopaque, entity: W.EntityId },
    value: *Stored,
};

pub const What = struct {
    system: *System,
    of: Of,

    fn ref(w: What) void {
        if (w.of == .value) w.of.value.ref();
    }

    fn unref(w: What) void {
        if (w.of == .value) w.of.value.unref();
    }

    const Context = struct {
        pub fn hash(_: @This(), w: What) u32 {
            var h: std.hash.Wyhash = .init(@intFromPtr(w.system));
            switch (w.of) {
                .component => |x| std.hash.autoHash(&h, .{ @intFromPtr(x.kind), x.entity }),
                // Types with padding can't be compared by their bytes
                .value => {},
            }
            return @truncate(h.final());
        }

        pub fn eql(_: @This(), x: What, y: What, _: usize) bool {
            if (x.system != y.system or std.meta.activeTag(x.of) != std.meta.activeTag(y.of)) return false;
            return switch (x.of) {
                .component => |c| c.kind == y.of.component.kind and c.entity == y.of.component.entity,
                .value => |v| Stored.same(v, y.of.value),
            };
        }
    };
};

/// Null for no value.
pub const Ends = struct {
    before: ?*Stored,
    after: ?*Stored,

    pub fn ref(e: Ends) void {
        for ([_]?*Stored{ e.before, e.after }) |one| if (one) |s| s.ref();
    }

    pub fn unref(e: Ends) void {
        for ([_]?*Stored{ e.before, e.after }) |one| if (one) |s| s.unref();
    }
};

const Change = struct {
    what: What,
    ends: Ends,

    fn ref(c: Change) void {
        c.what.ref();
        c.ends.ref();
    }

    fn unref(c: Change) void {
        c.what.unref();
        c.ends.unref();
    }
};

pub const Tool = struct {
    plugin: []const u8,
    key: []const u8,
    title: []const u8,

    fn copy(t: Tool, a: Allocator) error{OutOfMemory}!Tool {
        return .{ .plugin = try a.dupe(u8, t.plugin), .key = try a.dupe(u8, t.key), .title = try a.dupe(u8, t.title) };
    }
};

const Step = struct {
    /// Owns everything except the values' references.
    arena: std.heap.ArenaAllocator,

    id: u64,

    /// By `Time.real`.
    at: f64,

    title: []const u8,
    plugin: []const u8,
    tool: ?Tool,

    /// Empty for a mark.
    changes: []Change,

    /// Plugin that set it aside. Points to one of this step's two.
    aside_for: []const u8 = "",

    /// Already undone when set aside.
    was_undone: bool = false,

    fn deinit(x: *Step) void {
        for (x.changes) |c| c.unref();
        x.arena.deinit();
    }

    fn isMark(x: *const Step) bool {
        return x.changes.len == 0;
    }

    /// `plugin`, if it or its tool made this.
    fn madeBy(x: *const Step, plugin: []const u8) ?[]const u8 {
        if (x.isMark()) return null;
        if (std.mem.eql(u8, x.plugin, plugin)) return x.plugin;
        const t = x.tool orelse return null;
        return if (std.mem.eql(u8, t.plugin, plugin)) t.plugin else null;
    }

    /// Merges `more` in, with each first old value. Unchanged if out of memory.
    fn add(x: *Step, more: []const Change) error{OutOfMemory}!void {
        var all: std.ArrayList(Change) = try .initCapacity(x.arena.allocator(), x.changes.len + more.len);
        all.appendSliceAssumeCapacity(x.changes);
        for (more) |c| {
            c.ref();
            for (all.items) |*was| {
                if (!What.Context.eql(undefined, was.what, c.what, 0)) continue;
                const before = was.*;
                was.ends = .{ .before = before.ends.before, .after = c.ends.after };
                if (before.ends.after) |s| s.unref();
                if (c.ends.before) |s| s.unref();
                c.what.unref();
                break;
            } else all.appendAssumeCapacity(c);
        }
        var n: usize = 0;
        for (all.items) |c| if (Stored.same(c.ends.before, c.ends.after)) c.unref() else {
            all.items[n] = c;
            n += 1;
        }
        x.changes = all.items[0..n];
    }

    fn described(x: *const Step, a: Allocator, is_undone: bool) error{OutOfMemory}!W.HistoryStep {
        const out = try a.alloc(W.HistoryChange, x.changes.len);
        for (out, x.changes) |*to, c| to.* = .{
            .kind = .from(try a.dupe(u8, c.what.system.kind(c.what.system, c.what.of))),
            .entity = if (c.what.of == .component) .from(c.what.of.component.entity) else .none,
            .of = .from(if (c.what.of == .value) try json(a, c.what.of.value) else null),
            .had = c.ends.before != null,
            .has = c.ends.after != null,
        };
        return .{ .id = x.id, .at = x.at, .title = .from(try a.dupe(u8, x.title)), .isUndone = is_undone, .plugin = .from(try a.dupe(u8, x.plugin)), .tool = .from(if (x.tool) |t| tool: {
            const its = try t.copy(a);
            break :tool @as(?W.HistoryTool, .{ .plugin = .from(its.plugin), .key = .from(its.key), .title = .from(its.title) });
        } else null), .changes = .from(out) };
    }

    fn json(a: Allocator, of: *const Stored) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        dyn.json.write(&out.writer, of.value, .{}) catch |err| if (err == error.WriteFailed) return error.OutOfMemory;
        return out.written();
    }

    fn changedAny(x: *const Step, names: []const skry.String) bool {
        for (x.changes) |c| for (names) |name| if (std.mem.eql(u8, c.what.system.kind(c.what.system, c.what.of), name.slice())) return true;
        return false;
    }

    fn isThere(x: *const Step) bool {
        return for (x.changes) |c| {
            if (c.what.system.isThere(c.what.system, c.what.of)) break true;
        } else false;
    }
};

/// A plugin's changes since its last step. Its lock is taken under any other.
pub const Pending = struct {
    a: Allocator,
    lock: os.sync.Mutex = .{},
    all: std.array_hash_map.Custom(What, Ends, What.Context, false) = .empty,

    /// Changes to collect before looking for dead ones.
    most: usize = 1024,

    pub fn deinit(p: *Pending) void {
        p.clear();
        p.all.deinit(p.a);
    }

    fn clear(p: *Pending) void {
        for (p.all.keys(), p.all.values()) |w, e| {
            w.unref();
            e.unref();
        }
        p.all.clearRetainingCapacity();
    }

    pub fn forgetAll(p: *Pending) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.clear();
    }

    /// The change to `what` so far, with references.
    pub fn get(p: *Pending, what: What) ?Ends {
        p.lock.lock();
        defer p.lock.unlock();
        const e = p.all.get(what) orelse return null;
        e.ref();
        return e;
    }

    /// If `what` already changed, its first old value stays, unless `anew`.
    pub fn note(p: *Pending, what: What, ends: Ends, anew: bool) error{OutOfMemory}!void {
        p.lock.lock();
        defer p.lock.unlock();
        const at = try p.all.getOrPut(p.a, what);
        ends.ref();
        if (!at.found_existing) {
            what.ref();
            at.value_ptr.* = ends;
            return;
        }
        const was = at.value_ptr.*;
        at.value_ptr.* = if (anew) ends else .{ .before = was.before, .after = ends.after };
        if (anew) {
            was.unref();
        } else {
            if (was.after) |s| s.unref();
            if (ends.before) |s| s.unref();
        }
    }

    /// Removes changes of `system` that `isGone`.
    pub fn forget(p: *Pending, system: *System, ctx: anytype, comptime isGone: fn (@TypeOf(ctx), Of) bool) void {
        p.lock.lock();
        defer p.lock.unlock();
        var i = p.all.count();
        while (i > 0) {
            i -= 1;
            const w = p.all.keys()[i];
            if (w.system != system or !isGone(ctx, w.of)) continue;
            const e = p.all.values()[i];
            p.all.swapRemoveAt(i);
            e.unref();
            w.unref();
        }
    }

    /// Whether to look for dead ones now. Waits for twice as many next time.
    pub fn isMany(p: *Pending) bool {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.all.count() < p.most) return false;
        p.most = p.all.count() * 2;
        return true;
    }
};

/// Call after every system is gone, except ones whose values remain.
pub fn deinit(h: *History) void {
    std.debug.assert(h.watches.items.len == 0);
    h.watches.deinit(h.a);
    for ([_]*std.ArrayList(Step){ &h.done, &h.undone, &h.aside }) |list| {
        drop(list);
        list.deinit(h.a);
    }
}

fn drop(list: *std.ArrayList(Step)) void {
    for (list.items) |*x| x.deinit();
    list.clearRetainingCapacity();
}

/// Makes a step from `p`'s changes, or adds to the last if `joins`. False if nothing changed.
pub fn step(h: *History, p: *Pending, plugin: []const u8, tool: ?Tool, title: []const u8, joins: bool) error{OutOfMemory}!bool {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    h.lock.lock();
    defer h.lock.unlock();
    p.lock.lock();
    defer p.lock.unlock();
    var changes: std.ArrayList(Change) = .empty;
    for (p.all.keys(), p.all.values()) |w, e| if (!Stored.same(e.before, e.after)) try changes.append(a, .{ .what = w, .ends = e });
    if (changes.items.len == 0) {
        arena.deinit();
        p.clear();
        return false;
    }
    const now = timeNow();
    if (joins and h.undone.items.len == 0 and h.done.items.len > 0) {
        const last = &h.done.items[h.done.items.len - 1];
        if (!last.isMark() and std.mem.eql(u8, last.title, title) and std.mem.eql(u8, last.plugin, plugin)) {
            try last.add(changes.items);
            last.at = now;
            h.revision += 1;
            if (last.changes.len == 0) {
                last.deinit();
                h.done.items.len -= 1;
            }
            arena.deinit();
            p.clear();
            return true;
        }
    }
    const said = try a.dupe(u8, title);
    const id = try a.dupe(u8, plugin);
    const in = if (tool) |t| try t.copy(a) else null;
    try h.done.append(h.a, .{ .arena = arena, .id = h.count + 1, .at = now, .title = said, .plugin = id, .tool = in, .changes = changes.items });
    h.count += 1;
    h.revision += 1;
    for (changes.items) |c| c.ref();
    p.clear();
    drop(&h.undone);
    return true;
}

fn timeNow() f64 {
    return @as(f64, @floatFromInt(os.time.nanos())) / std.time.ns_per_s;
}

/// A step with no changes. Replaces a mark just before it, and leaves redo as it is.
pub fn mark(h: *History, plugin: []const u8, tool: ?Tool, title: []const u8) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    const said = try a.dupe(u8, title);
    const id = try a.dupe(u8, plugin);
    const in = if (tool) |t| try t.copy(a) else null;
    h.lock.lock();
    defer h.lock.unlock();
    try h.done.append(h.a, .{ .arena = arena, .id = h.count + 1, .at = timeNow(), .title = said, .plugin = id, .tool = in, .changes = &.{} });
    h.count += 1;
    h.revision += 1;
    h.tidy();
}

/// Drops marks right before another. Under the lock.
fn tidy(h: *History) void {
    const all = h.done.items;
    var n: usize = 0;
    for (all, 0..) |*x, i| {
        if (x.isMark() and i + 1 < all.len and all[i + 1].isMark()) {
            x.deinit();
            continue;
        }
        all[n] = x.*;
        n += 1;
    }
    h.done.items.len = n;
}

pub fn leave(h: *History, system: *System) void {
    h.lock.lock();
    defer h.lock.unlock();
    h.takeOut(&.{system});
}

/// Undoes `systems`' changes and removes them for good, including ones undone or set aside.
pub fn undoAll(h: *History, systems: []const *System) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    defer arena.deinit();
    var changes: std.ArrayList(Change) = .empty;
    {
        h.lock.lock();
        defer h.lock.unlock();
        for (h.done.items) |*x| for (x.changes) |c| if (std.mem.findScalar(*System, systems, c.what.system) != null) try changes.append(arena.allocator(), c);
        begin(changes.items);
        h.takeOut(systems);
    }
    change(changes.items, .undo);
}

/// Whether any step, done or undone, changed something `has` accepts.
pub fn anyChanged(h: *History, ctx: anytype, comptime has: fn (@TypeOf(ctx), What) bool) bool {
    h.lock.lock();
    defer h.lock.unlock();
    for ([_]*std.ArrayList(Step){ &h.done, &h.undone, &h.aside }) |list| {
        for (list.items) |*x| for (x.changes) |c| if (has(ctx, c.what)) return true;
    }
    return false;
}

/// Under the lock.
fn takeOut(h: *History, systems: []const *System) void {
    h.revision += 1;
    for ([_]*std.ArrayList(Step){ &h.done, &h.undone, &h.aside }) |list| {
        var n: usize = 0;
        for (list.items) |*x| {
            if (x.isMark()) {
                list.items[n] = x.*;
                n += 1;
                continue;
            }
            var left: usize = 0;
            for (x.changes) |c| if (std.mem.findScalar(*System, systems, c.what.system) != null) c.unref() else {
                x.changes[left] = c;
                left += 1;
            }
            x.changes.len = left;
            if (left == 0) {
                x.arena.deinit();
                continue;
            }
            list.items[n] = x.*;
            n += 1;
        }
        list.shrinkRetainingCapacity(n);
    }
    h.tidy();
}

/// The next step that still applies. Drops dead ones before it, except marks. Under the lock.
fn find(h: *History, way: Way) ?usize {
    const from = h.listOf(way);
    var i = from.items.len;
    while (i > 0) {
        i -= 1;
        const x = &from.items[i];
        if (x.isMark()) continue;
        if (x.isThere()) return i;
        x.deinit();
        _ = from.orderedRemove(i);
        h.revision += 1;
    }
    return null;
}

fn listOf(h: *History, way: Way) *std.ArrayList(Step) {
    return if (way == .undo) &h.done else &h.undone;
}

/// The next step's title, allocated with `a`.
pub fn next(h: *History, a: Allocator, way: Way) error{OutOfMemory}!?[]const u8 {
    h.lock.lock();
    defer h.lock.unlock();
    return try a.dupe(u8, h.listOf(way).items[h.find(way) orelse return null].title);
}

/// Undoes or redoes until step `id` is the last done. 0 undoes all.
pub fn goTo(h: *History, id: u64) error{OutOfMemory}!void {
    while (try h.wayTo(id)) |way| if (!try h.go(way)) return;
}

/// Null once reached, or if `id` doesn't exist.
fn wayTo(h: *History, id: u64) error{OutOfMemory}!?Way {
    h.lock.lock();
    defer h.lock.unlock();
    // Skip what `go` would drop, or it could pass its target
    const last = h.find(.undo);
    const coming = h.find(.redo);
    if (id == 0) return if (last == null) null else .undo;
    for (h.done.items, 0..) |*x, i| if (x.id == id) return if (last != null and last.? > i) .undo else null;
    for (h.undone.items, 0..) |*x, i| {
        if (x.id != id) continue;
        if (coming != null and coming.? >= i) return .redo;
        // A mark with only marks before it
        try h.pass(.redo, i);
        return null;
    }
    return null;
}

/// Moves steps from `at` on to the other list. Under the lock.
fn pass(h: *History, way: Way, at: usize) error{OutOfMemory}!void {
    const from = h.listOf(way);
    const to = h.listOf(if (way == .undo) .redo else .undo);
    try to.ensureUnusedCapacity(h.a, from.items.len - at);
    while (from.items.len > at) to.appendAssumeCapacity(from.pop().?);
    h.revision += 1;
}

/// False if there's no next step.
pub fn go(h: *History, way: Way) error{OutOfMemory}!bool {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    defer arena.deinit();
    var said: W.HistoryStep = undefined;
    var watches: []*Watch = &.{};
    const changes = blk: {
        h.lock.lock();
        defer h.lock.unlock();
        const at = h.find(way) orelse return false;
        const x = &h.listOf(way).items[at];
        said = try x.described(arena.allocator(), way == .undo);
        watches = try arena.allocator().dupe(*Watch, h.watches.items);
        const copy = try arena.allocator().dupe(Change, x.changes);
        try h.pass(way, at);
        for (watches) |w| w.begin(w);
        begin(copy);
        break :blk copy;
    };
    change(changes, way);
    for (watches) |w| {
        w.tell(w, &said);
        w.end(w);
    }
    return true;
}

/// Holds the systems until `change`. Under the lock.
fn begin(changes: []const Change) void {
    for (changes) |c| {
        c.ref();
        if (c.what.system.begin) |f| f(c.what.system);
    }
}

/// Oldest first. Call without the lock.
fn change(changes: []Change, way: Way) void {
    if (way == .undo) std.mem.reverse(Change, changes);
    for (changes) |c| {
        const s = c.what.system;
        if (way == .undo) s.set(s, c.what.of, c.ends.after, c.ends.before) else s.set(s, c.what.of, c.ends.before, c.ends.after);
        c.unref();
        if (s.end) |end| end(s);
    }
}

/// Undoes `plugin`'s steps and its tools', until `restore`. Skips any that changed a type in `but`, or that another's step is over.
pub fn setAside(h: *History, plugin: []const u8, but: []const skry.String) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    defer arena.deinit();
    const a = arena.allocator();
    var changes: std.ArrayList(Change) = .empty;
    {
        h.lock.lock();
        defer h.lock.unlock();
        const goes = try a.alloc(bool, h.done.items.len);
        for (h.done.items, goes, 0..) |*x, *to, i| {
            const by = x.madeBy(plugin);
            to.* = by != null and !x.changedAny(but) and !h.isUnder(i, plugin);
            if (!to.*) continue;
            x.aside_for = by.?;
            try changes.appendSlice(a, x.changes);
        }
        try h.aside.ensureUnusedCapacity(h.a, h.done.items.len + h.undone.items.len);
        begin(changes.items);
        var n: usize = 0;
        for (h.done.items, goes) |x, goes_now| if (goes_now) h.aside.appendAssumeCapacity(x) else {
            h.done.items[n] = x;
            n += 1;
        }
        h.done.items.len = n;
        n = 0;
        for (h.undone.items) |x| if (if (x.changedAny(but)) null else x.madeBy(plugin)) |by| {
            var one = x;
            one.was_undone = true;
            one.aside_for = by;
            h.aside.appendAssumeCapacity(one);
        } else {
            h.undone.items[n] = x;
            n += 1;
        }
        h.undone.items.len = n;
        h.tidy();
        h.revision += 1;
    }
    change(changes.items, .undo);
}

/// Whether a later step of another plugin changed the same things. Under the lock.
fn isUnder(h: *const History, i: usize, plugin: []const u8) bool {
    const x = &h.done.items[i];
    for (h.done.items[i + 1 ..]) |*later| {
        if (later.madeBy(plugin) != null) continue;
        for (later.changes) |l| for (x.changes) |c| if (What.Context.eql(undefined, l.what, c.what, 0)) return true;
    }
    return false;
}

/// Redoes what `plugin` set aside, as the latest steps.
pub fn restore(h: *History, plugin: []const u8) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(h.a);
    defer arena.deinit();
    const a = arena.allocator();
    var changes: std.ArrayList(Change) = .empty;
    {
        h.lock.lock();
        defer h.lock.unlock();
        var undone: usize = 0;
        var count: usize = 0;
        for (h.aside.items) |*x| {
            if (!std.mem.eql(u8, x.aside_for, plugin)) continue;
            count += 1;
            if (x.was_undone) undone += 1 else try changes.appendSlice(a, x.changes);
        }
        if (count == 0) return;
        try h.done.ensureUnusedCapacity(h.a, count - undone);
        try h.undone.ensureUnusedCapacity(h.a, undone);
        begin(changes.items);
        // Under other plugins' steps, so theirs are still next
        var at: usize = 0;
        var n: usize = 0;
        for (h.aside.items) |x| {
            if (!std.mem.eql(u8, x.aside_for, plugin)) {
                h.aside.items[n] = x;
                n += 1;
                continue;
            }
            var one = x;
            one.was_undone = false;
            if (x.was_undone) {
                h.undone.insertAssumeCapacity(at, one);
                at += 1;
                continue;
            }
            h.count += 1;
            one.id = h.count;
            h.done.appendAssumeCapacity(one);
        }
        h.aside.items.len = n;
        h.revision += 1;
    }
    change(changes.items, .redo);
}

pub fn forgetAside(h: *History, plugin: []const u8) void {
    h.lock.lock();
    defer h.lock.unlock();
    var n: usize = 0;
    for (h.aside.items) |*x| if (std.mem.eql(u8, x.aside_for, plugin)) x.deinit() else {
        h.aside.items[n] = x.*;
        n += 1;
    }
    h.aside.items.len = n;
}

/// Allocated with `a`.
pub fn differencesOf(h: *History, a: Allocator, id: u64) error{OutOfMemory}![]const W.HistoryDifference {
    var out: std.ArrayList(W.HistoryDifference) = .empty;
    h.lock.lock();
    defer h.lock.unlock();
    for ([_]Way{ .undo, .redo }) |way| for (h.listOf(way).items) |*x| {
        if (x.id != id) continue;
        for (x.changes, 0..) |c, i| try differences.add(a, &out, @intCast(i), c.ends.before, c.ends.after);
        return out.items;
    }
    return out.items;
}

/// Every step, the next one each way first. Allocated with `a`.
pub fn steps(h: *History, a: Allocator) error{OutOfMemory}![]const W.HistoryStep {
    h.lock.lock();
    defer h.lock.unlock();
    var out: std.ArrayList(W.HistoryStep) = .empty;
    for ([_]Way{ .undo, .redo }) |way| {
        const list = h.listOf(way).items;
        var i = list.len;
        while (i > 0) {
            i -= 1;
            try out.append(a, try list[i].described(a, way == .redo));
        }
    }
    return out.items;
}
