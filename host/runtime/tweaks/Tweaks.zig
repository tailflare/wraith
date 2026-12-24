//! The project's and plugins' tweaks, and their states. Whoever runs the files asks what's `wanted` and reports back. Any thread.
//!
//! A group's shared code runs while its switch or anything in it is on. If that fails, everything in it fails.
//! Failed tweaks turn off, but stay in `on`, so they're tried again as their file changes.
//! Groups with the same name in a plugin share an id and a switch.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const usage = @import("lib_usage");
const copied = @import("lib_memory").copied;
const Chord = @import("host_input").Chord;
const wraith = @import("wraith");
const Log = @import("shared_log");
const Chosen = @import("../player/Chosen.zig");
const Things = @import("../Things.zig");
const Attachment = @import("Attachment.zig");
const Bell = @import("../Bell.zig");
const Field = @import("../settings/Field.zig");
const Definition = @import("Definition.zig");
const Providers = @import("../Providers.zig");
const Checked = @import("../PluginSkry.zig").Checked;
const Saved = @import("Saved.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Unit = lang.Unit;

const Tweaks = @This();

const gpa = usage.heap.named("tweaks");

chosen: *Chosen,
log: *Log,

/// Goes up when anything in `list` changes, except live values.
changes: os.atomic.Value(u32) = .init(1),

/// Held from reading saved choices until they're written, outside `lock`.
editing: os.sync.Mutex = .{},

/// For what follows.
lock: os.sync.Mutex = .{},

/// By path, which for a plugin's is its `ScriptFile.key`.
files: std.ArrayList(*File) = .empty,
saved: Saved,

/// What's on by id, in the order it was turned on.
on: std.array_hash_map.String(On) = .empty,

/// Each file's path and tweak that has been here this run, joined by a 0.
seen: std.hash_map.String(void) = .empty,
runner: ?Runner = null,

/// What code's attached, in order.
attached: std.ArrayList(*Attachment) = .empty,

/// Choices set by code.
choices: std.ArrayList(Choices) = .empty,

/// What a `Provided` one needs, null in tests without plugins.
providers: ?*Providers = null,

/// Told when a file's tweaks may have changed, with no lock held.
pub const Runner = struct {
    ctx: *anyopaque,
    wake: *const fn (ctx: *anyopaque, path: []const u8) void,
};

/// What turned one on, null for the player.
const On = struct { who: ?*const anyopaque = null, name: []const u8 = "" };

const Choices = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    name: []const u8,
    texts: []const []const u8,
};

pub const Error = error{ OutOfMemory, NotFound, Invalid };

/// A file with any, as it last was when right.
const File = struct {
    arena: std.heap.ArenaAllocator,
    checked: *Checked,
    path: []const u8,

    /// Its plugin, or empty for the project.
    plugin: []const u8,
    plugin_title: []const u8,
    unit: *const Unit,
    variant: usize,
    defined: Definition,

    /// By entry.
    states: []State,
    live: ?Live = null,
    stage: Stage,

    fn free(f: *File) void {
        for (f.states) |*s| s.say("") catch {};
        f.arena.deinit();
        f.checked.unref();
        gpa.destroy(f);
    }
};

const State = struct {
    problem: []const u8 = "",

    /// It was on, and couldn't go in.
    is_failed: bool = false,

    /// Its code is running.
    is_up: bool = false,

    /// One that runs once was asked to, and hasn't finished.
    is_asked: bool = false,

    fn say(s: *State, why: []const u8) error{OutOfMemory}!void {
        const copy = if (why.len > 0) try gpa.dupe(u8, why) else "";
        gpa.free(s.problem);
        s.problem = copy;
    }

    fn fail(s: *State, why: []const u8) void {
        s.say(why) catch {};
        s.is_failed = true;
        s.is_asked = false;
    }

    fn clear(s: *State) void {
        s.say("") catch unreachable;
        s.is_failed = false;
    }

    /// Tries it again. A failed one may still be stopping, so it isn't up until the runner says so.
    fn again(s: *State) void {
        if (s.is_failed) s.is_up = false;
        s.clear();
    }
};

/// A running file's values, in the game.
pub const Live = struct {
    /// For the text of set values.
    a: Allocator,
    values: []const Value,

    pub const Value = struct { id: []const u8, field: *const Field, at: dyn.Value };

    fn named(l: *const Live, id: []const u8, name: []const u8) ?*const Value {
        for (l.values) |*v| if (std.mem.eql(u8, v.id, id) and std.mem.eql(u8, v.field.name, name)) return v;
        return null;
    }
};

pub fn init(chosen: *Chosen, log: *Log) Tweaks {
    return .{ .chosen = chosen, .log = log, .saved = .{ .arena = .init(gpa) } };
}

pub fn deinit(t: *Tweaks) void {
    for (t.files.items) |f| f.free();
    t.files.deinit(gpa);
    t.attached.deinit(gpa);
    for (t.choices.items) |*x| x.arena.deinit();
    t.choices.deinit(gpa);
    t.saved.deinit();
    t.forgetOn();
    t.on.deinit(gpa);
    var seen = t.seen.keyIterator();
    while (seen.next()) |k| gpa.free(k.*);
    t.seen.deinit(gpa);
}

fn moved(t: *Tweaks) void {
    _ = t.changes.fetchAdd(1, .release);
}

/// Different once any tweak changed, or who provides what they need.
pub fn changesNow(t: *const Tweaks) u32 {
    return t.changes.load(.acquire) +% if (t.providers) |p| p.changes.load(.acquire) else 0;
}

/// The saved choices changed.
pub fn changed(t: *Tweaks) void {
    var is_right = true;
    var next = Saved.read(gpa, t.chosen, &is_right) catch return t.log.write(.err, "wraith.tweaks", "out of memory to read saved tweaks");
    if (!is_right) t.log.print(.err, "wraith.tweaks", "the saved tweaks are invalid, so using defaults", .{});
    {
        t.lock.lock();
        defer t.lock.unlock();
        std.mem.swap(Saved, &t.saved, &next);
    }
    next.deinit();
    t.moved();
    t.wakeAll();
}

/// Starts active tweaks, using `runner` from now on.
pub fn begin(t: *Tweaks, runner: Runner) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        t.runner = runner;
    }
    t.wakeAll();
}

/// What runs them is going.
pub fn forget(t: *Tweaks) void {
    t.lock.lock();
    defer t.lock.unlock();
    t.runner = null;
}

fn wakeAll(t: *Tweaks) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const paths = t.pathsIn(arena.allocator()) catch return t.log.write(.err, "wraith.tweaks", "out of memory to start the project's tweaks");
    for (paths) |p| t.wake(p);
}

fn pathsIn(t: *Tweaks, a: Allocator) error{OutOfMemory}![]const []const u8 {
    t.lock.lock();
    defer t.lock.unlock();
    const out = try a.alloc([]const u8, t.files.items.len);
    for (t.files.items, out) |f, *p| p.* = try a.dupe(u8, f.path);
    return out;
}

fn wake(t: *Tweaks, path: []const u8) void {
    t.lock.lock();
    const runner = t.runner;
    t.lock.unlock();
    if (runner) |r| r.wake(r.ctx, path);
}

pub const Stage = enum {
    /// Its plugin's files are still starting, so none run yet.
    starting,
    ready,
};

/// Updates the tweaks in the file at `path`. Each keeps its state by id.
pub fn define(t: *Tweaks, path: []const u8, plugin_title: []const u8, checked: *Checked, stage: Stage) error{OutOfMemory}!void {
    const defined = checked.defined;
    const f = try gpa.create(File);
    checked.ref();
    f.* = .{ .arena = .init(gpa), .checked = checked, .path = "", .plugin = "", .plugin_title = "", .unit = &checked.unit.?, .variant = checked.variant.?, .defined = defined, .states = &.{}, .stage = stage };
    errdefer f.free();
    const a = f.arena.allocator();
    f.path = try a.dupe(u8, path);
    f.plugin = f.path[0 .. std.mem.findScalar(u8, f.path, ':') orelse 0];
    f.plugin_title = try a.dupe(u8, plugin_title);
    f.states = try a.alloc(State, defined.entries.len);
    @memset(f.states, .{});
    {
        t.lock.lock();
        defer t.lock.unlock();
        try t.files.ensureUnusedCapacity(gpa, 1);
        if (t.remove(path)) |was| {
            for (defined.entries, f.states) |e, *s| if (was.defined.named(e.id)) |i| std.mem.swap(State, s, &was.states[i]);
            f.live = was.live;
            was.free();
        }
        const at = for (t.files.items, 0..) |x, i| {
            if (std.mem.order(u8, x.path, f.path) == .gt) break i;
        } else t.files.items.len;
        t.files.insertAssumeCapacity(at, f);
        t.launch(f) catch t.log.write(.err, "wraith.tweaks", "out of memory to turn on what's on at launch");
    }
    t.moved();
    t.wake(path);
}

/// The file at `path` has none now, or is gone.
pub fn undefine(t: *Tweaks, path: []const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        const f = t.remove(path) orelse return;
        defer f.free();
        for (f.defined.entries) |e| if (t.find(e.id) == null) t.turnOff(e.id);
    }
    t.moved();
    t.wake(path);
}

/// Nor have any of the plugin's.
pub fn undefineAll(t: *Tweaks, id: []const u8) void {
    while (true) {
        const was = blk: {
            t.lock.lock();
            defer t.lock.unlock();
            for (t.files.items, 0..) |f, i| if (std.mem.startsWith(u8, f.path, id) and f.path.len > id.len and f.path[id.len] == ':') break :blk t.files.orderedRemove(i);
            return;
        };
        defer was.free();
        t.moved();
        t.wake(was.path);
    }
}

/// Off the list. Under the lock.
fn remove(t: *Tweaks, path: []const u8) ?*File {
    for (t.files.items, 0..) |f, i| if (std.mem.eql(u8, f.path, path)) return t.files.orderedRemove(i);
    return null;
}

fn fileOf(t: *Tweaks, path: []const u8) ?*File {
    for (t.files.items) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

const Found = struct {
    file: *File,
    index: u32,

    fn entry(x: Found) *const Definition.Entry {
        return &x.file.defined.entries[x.index];
    }

    fn state(x: Found) *State {
        return &x.file.states[x.index];
    }
};

/// Each file's of one, as a group can be in several.
const Each = struct {
    t: *const Tweaks,
    id: []const u8,
    at: usize = 0,

    fn next(e: *Each) ?Found {
        while (e.at < e.t.files.items.len) {
            const f = e.t.files.items[e.at];
            e.at += 1;
            if (f.defined.named(e.id)) |i| return .{ .file = f, .index = i };
        }
        return null;
    }
};

fn each(t: *const Tweaks, id: []const u8) Each {
    return .{ .t = t, .id = id };
}

/// The first that has a parent, else the first.
fn find(t: *const Tweaks, id: []const u8) ?Found {
    var all = t.each(id);
    const first = all.next() orelse return null;
    var at: ?Found = first;
    while (at) |x| : (at = all.next()) if (x.entry().parent != null) return x;
    return first;
}

/// Its box.
fn boxOf(t: *const Tweaks, f: *const File, i: usize) bool {
    return !f.states[i].is_failed and t.on.contains(f.defined.entries[i].id);
}

fn isWanted(t: *const Tweaks, f: *const File, i: usize) bool {
    return f.stage == .ready and t.isAsked(f, i);
}

/// Whether it should run once its plugin's files have started.
fn isAsked(t: *const Tweaks, f: *const File, i: usize) bool {
    if (f.defined.entries[i].is_handle and !t.isAttached(f.defined.entries[i].id)) return false;
    return switch (f.defined.entries[i].kind) {
        .tweak => switch (f.defined.entries[i].mode) {
            .once => f.states[i].is_asked,
            // It has no code
            .live => false,
            else => t.boxOf(f, i),
        },
        .group => t.boxOf(f, i) or t.isPartOn(f, i),
        else => false,
    };
}

fn isPartOn(t: *const Tweaks, f: *const File, group: usize) bool {
    for (f.defined.entries, 0..) |e, i| if (e.parent) |p| if (p == group and t.isAsked(f, i)) return true;
    return false;
}

fn isAttached(t: *const Tweaks, id: []const u8) bool {
    for (t.attached.items) |x| if (x.leaving == null and std.mem.eql(u8, x.id, id)) return true;
    return false;
}

/// A handle with nothing attached, a live one nobody reads, one with something nobody provides, or a group with only those or, in a plugin, nothing for this game.
fn isHidden(t: *const Tweaks, f: *const File, i: usize) bool {
    const e = &f.defined.entries[i];
    for (e.provided) |name| if (!(t.providers orelse return true).has(name)) return true;
    if (e.is_handle) return !t.isAttached(e.id);
    if (e.component.len > 0) return !(t.providers orelse return true).has(e.component);
    if (e.kind != .group) return false;
    var any = false;
    var all = t.each(e.id);
    while (all.next()) |g| for (g.file.defined.entries, 0..) |x, j| if (x.parent == g.index) {
        if (!t.isHidden(g.file, j)) return false;
        any = true;
    };
    return any or f.plugin.len > 0;
}

// For what shows and changes them

/// Every tweak after its parent, in the player's order, allocated with `a`.
pub fn list(t: *Tweaks, a: Allocator) error{OutOfMemory}![]const W.TweakInfo {
    t.lock.lock();
    defer t.lock.unlock();
    var out: std.ArrayList(W.TweakInfo) = .empty;
    try t.add(a, null, &out);
    return out.items;
}

/// Adds everything directly in `parent`, each followed by its contents.
fn add(t: *Tweaks, a: Allocator, parent: ?Found, out: *std.ArrayList(W.TweakInfo)) error{OutOfMemory}!void {
    for (try t.inside(a, parent)) |x| {
        if (t.isHidden(x.file, x.index)) continue;
        try out.append(a, try t.infoOf(a, x));
        if (x.entry().kind == .group) try t.add(a, x, out);
    }
}

fn inside(t: *Tweaks, a: Allocator, parent: ?Found) error{OutOfMemory}![]const Found {
    var out: std.ArrayList(Found) = .empty;
    if (parent) |p| {
        var all = t.each(p.entry().id);
        while (all.next()) |g| try t.insideOne(a, g.file, g.index, &out);
    } else for (t.files.items) |f| try t.insideOne(a, f, null, &out);
    const By = struct { saved: *const Saved, parent: ?[]const u8 };
    std.mem.sort(Found, out.items, By{ .saved = &t.saved, .parent = if (parent) |p| p.entry().id else null }, struct {
        // Ones the player never moved come last, by their `Order`, then in file order
        fn before(by: By, x: Found, y: Found) bool {
            if (!std.mem.eql(u8, x.file.plugin, y.file.plugin)) return isPluginBefore(x.file, y.file);
            const in = by.parent orelse x.file.plugin;
            const one = by.saved.place(in, x.entry().id);
            const other = by.saved.place(in, y.entry().id);
            if (one != other) return one < other;
            if (x.entry().order != y.entry().order) return x.entry().order < y.entry().order;
            const order = std.mem.order(u8, x.file.path, y.file.path);
            return if (order == .eq) x.entry().line < y.entry().line else order == .lt;
        }
    }.before);
    return out.items;
}

/// Everything directly in `parent` in `f`, without groups already listed for another file.
fn insideOne(t: *Tweaks, a: Allocator, f: *File, parent: ?u32, out: *std.ArrayList(Found)) error{OutOfMemory}!void {
    for (f.defined.entries, 0..) |e, i| {
        if (e.parent != parent or (e.kind == .group and t.find(e.id).?.file != f)) continue;
        try out.append(a, .{ .file = f, .index = @intCast(i) });
    }
}

/// The project's is first, then they're by title.
fn isPluginBefore(x: *const File, y: *const File) bool {
    if (x.plugin.len == 0 or y.plugin.len == 0) return x.plugin.len == 0;
    const order = std.ascii.orderIgnoreCase(x.plugin_title, y.plugin_title);
    return (if (order == .eq) std.mem.order(u8, x.plugin, y.plugin) else order) == .lt;
}

pub fn infoOf(t: *Tweaks, a: Allocator, x: Found) error{OutOfMemory}!W.TweakInfo {
    const e = x.entry();
    const f = x.file;
    const how = t.howIs(e.id);
    const on = e.mode == .toggle and how.box;
    const key = if (e.key_scope == .global) try t.globalKey(a, e.id) else t.saved.key(e.id);
    const values = try t.valuesIn(a, e.id);
    var places: std.ArrayList(W.TweakPlace) = .empty;
    var chord = e.key;
    var all = t.each(e.id);
    while (all.next()) |g| {
        try places.append(a, .{ .file = .from(std.mem.trimStart(u8, g.file.path[g.file.plugin.len..], ":")), .line = g.entry().line });
        if (chord == null) chord = g.entry().key;
    }
    // The rest outlasts this only as copies
    return copied(a, @as(W.TweakInfo, .{
        .id = .from(e.id),
        .parent = .from(if (e.parent) |p| f.defined.entries[p].id else ""),
        .kind = e.kind,
        .mode = e.mode,
        .title = .from(e.title),
        .help = .from(e.help),
        .plugin = .from(f.plugin),
        .pluginTitle = .from(f.plugin_title),
        .places = .from(places.items),
        .key = .from(if (if (key) |k| Chord.parse(k) else chord) |c| c.api() else null),
        .isDefaultKey = key == null,
        .on = on,
        .isPartOn = !on and how.is_part_on,
        .state = if (e.mode == .live) .running else how.state,
        .problem = .from(how.problem),
        .values = .from(values),
        .providers = .from(try t.providersOf(a, e)),
        .atLaunch = t.saved.isAtLaunch(e.id),
        .onBy = .from(if (!on) "" else if (t.on.get(e.id)) |by| by.name else ""),
        .component = .from(e.component),
    }));
}

/// The titles of who provides what `e` needs, each once.
fn providersOf(t: *const Tweaks, a: Allocator, e: *const Definition.Entry) error{OutOfMemory}![]const skry.String {
    const all = t.providers orelse return &.{};
    var out: std.ArrayList(skry.String) = .empty;
    for (e.provided) |name| next: for (try all.list(a, name)) |x| {
        for (out.items) |had| if (std.mem.eql(u8, had.slice(), x.title.slice())) continue :next;
        try out.append(a, x.title);
    };
    return out.items;
}

/// The key saved for `id` in every game, in `a`.
fn globalKey(t: *const Tweaks, a: Allocator, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const text = try t.chosen.read(a, .tweakKey(&.{ "tweakKeys", id })) orelse return null;
    return std.json.parseFromSliceLeaky([]const u8, a, text, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

const How = struct { box: bool = true, is_part_on: bool = false, state: W.TweakState = .off, problem: []const u8 = "" };

/// The overall state of one. If it failed in any file, it failed.
fn howIs(t: *const Tweaks, id: []const u8) How {
    var out: How = .{};
    var any_wanted = false;
    var any_up = false;
    var any_coming = false;
    var has_failed = false;
    var all = t.each(id);
    while (all.next()) |x| {
        const s = x.state();
        out.box = out.box and t.boxOf(x.file, x.index);
        out.is_part_on = out.is_part_on or (x.entry().kind == .group and t.isPartOn(x.file, x.index));
        if (out.problem.len == 0) out.problem = s.problem;
        has_failed = has_failed or s.is_failed;
        any_up = any_up or s.is_up;
        if (!t.isAsked(x.file, x.index)) continue;
        any_wanted = true;
        any_coming = any_coming or !(s.is_up or x.entry().mode == .once);
    }
    out.state = if (has_failed) .failed else if (!any_wanted) (if (any_up) .stopping else .off) else if (any_coming) .starting else .running;
    return out;
}

/// Current values that are shown. Call with the lock held.
fn valuesIn(t: *Tweaks, a: Allocator, id: []const u8) error{OutOfMemory}![]const W.SettingInfo {
    var out: std.ArrayList(W.SettingInfo) = .empty;
    var all = t.each(id);
    while (all.next()) |x| next: for (x.entry().values) |*v| {
        if (v.field.hidden or v.field.kind == null) continue;
        // Two files' of one name in a group are one to the player too
        for (out.items) |had| if (std.mem.eql(u8, had.name.slice(), v.field.name)) continue :next;
        const now = try t.valueOf(a, x.file, id, v) orelse continue;
        const field = try t.fieldOf(a, id, &v.field);
        try out.append(a, try field.info(a, now, !t.saved.hasValue(id, v.field.name), .game));
    };
    return out.items;
}

/// `id`'s values, allocated with `a`. Empty if it doesn't exist.
pub fn valuesOf(t: *Tweaks, a: Allocator, id: []const u8) error{OutOfMemory}![]const W.SettingInfo {
    t.lock.lock();
    defer t.lock.unlock();
    return copied(a, try t.valuesIn(a, id));
}

/// `field` of `id`, with any choices set by code. Valid while the lock is held.
fn fieldOf(t: *const Tweaks, a: Allocator, id: []const u8, field: *const Field) error{OutOfMemory}!Field {
    var out = field.*;
    for (t.choices.items) |*x| if (std.mem.eql(u8, x.id, id) and std.mem.eql(u8, x.name, field.name)) try out.choose(a, x.texts);
    return out;
}

/// Fills `x`, which must be zeroed, with the player's value for `field` of `id`. Allocates with `a`.
pub fn fill(t: *Tweaks, a: Allocator, id: []const u8, field: *const Field, x: dyn.Value) error{OutOfMemory}!void {
    t.lock.lock();
    defer t.lock.unlock();
    return t.fillWith(a, id, field, x, try t.saved.value(a, id, field.name));
}

fn fillWith(t: *const Tweaks, a: Allocator, id: []const u8, field: *const Field, x: dyn.Value, text: ?[]const u8) error{OutOfMemory}!void {
    try field.fill(a, x, text);
    (try t.fieldOf(a, id, field)).settle(x);
}

/// The game's value, else the saved one, else the file's.
fn valueOf(t: *Tweaks, a: Allocator, f: *const File, id: []const u8, v: *const Definition.Value) error{OutOfMemory}!?W.SettingValue {
    // Text could be half written
    if (v.field.kind != .text) if (f.live) |*l| if (l.named(id, v.field.name)) |there| if (there.field.kind == v.field.kind) if (there.field.shown(there.at)) |now| return now;
    const x = try dyn.fill.make(a, f.unit, f.variant, v.type);
    try t.fillWith(a, id, &v.field, x, try t.saved.value(a, id, v.field.name));
    return (try t.fieldOf(a, id, &v.field)).shown(x);
}

pub fn isOn(t: *Tweaks, id: []const u8) bool {
    t.lock.lock();
    defer t.lock.unlock();
    const x = t.find(id) orelse return false;
    return x.entry().mode == .toggle and t.howIs(id).box;
}

/// Changes the saved choices, one change at a time.
const Edit = struct {
    t: *Tweaks,
    arena: std.heap.ArenaAllocator,

    fn begin(t: *Tweaks) Edit {
        t.editing.lock();
        return .{ .t = t, .arena = .init(gpa) };
    }

    fn end(e: *Edit) void {
        e.arena.deinit();
        e.t.editing.unlock();
    }

    fn all(e: *Edit) error{OutOfMemory}!Saved.All {
        var is_right = true;
        return Saved.allIn(e.arena.allocator(), e.t.chosen, &is_right);
    }

    fn write(e: *Edit, all_: Saved.All) error{OutOfMemory}!void {
        return Saved.write(e.arena.allocator(), e.t.chosen, all_);
    }
};

/// A script or plugin that turns one on, till its lifetime's over.
pub const Caller = struct { who: *const anyopaque, name: []const u8 };

/// Clicks its box. `by` is null for the player.
pub fn setOn(t: *Tweaks, id: []const u8, on: bool, by: ?Caller) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return error.NotFound;
        if (x.entry().mode != .toggle) return error.Invalid;
        try t.follow(a, x.entry().id, on, &ids, &paths);
        // Tries its parents again too
        var all = t.each(id);
        if (on) while (all.next()) |y| {
            var at = y.entry().parent;
            while (at) |p| : (at = y.file.defined.entries[p].parent) y.file.states[p].again();
        };
        for (ids.items) |x_id| if (on) try t.turnOn(x_id, by) else t.turnOff(x_id);
    }
    t.moved();
    for (paths.items) |p| t.wake(p);
}

/// Last in the order, unless it's on already. What the player also turned on is the player's. Under the lock.
fn turnOn(t: *Tweaks, id: []const u8, by: ?Caller) error{OutOfMemory}!void {
    if (t.on.getPtr(id)) |is| {
        if (by != null) return;
        gpa.free(is.name);
        is.* = .{};
        return;
    }
    const key = try gpa.dupe(u8, id);
    errdefer gpa.free(key);
    const name = try gpa.dupe(u8, if (by) |b| b.name else "");
    errdefer gpa.free(name);
    try t.on.put(gpa, key, .{ .who = if (by) |b| b.who else null, .name = name });
}

/// Under the lock.
fn turnOff(t: *Tweaks, id: []const u8) void {
    const was = t.on.fetchOrderedRemove(id) orelse return;
    gpa.free(was.key);
    gpa.free(was.value.name);
}

/// `who` is over, so what it turned on goes off.
pub fn turnOffBy(t: *Tweaks, who: *const anyopaque) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        var any = false;
        var i = t.on.count();
        while (i > 0) {
            i -= 1;
            if (t.on.values()[i].who != who) continue;
            const id = t.on.keys()[i];
            var all = t.each(id);
            while (all.next()) |x| x.state().clear();
            t.turnOff(id);
            any = true;
        }
        if (!any) return;
    }
    t.moved();
    t.wakeAll();
}

/// Turns on what's set to as the game starts, the first time each is in `f`. Under the lock.
fn launch(t: *Tweaks, f: *const File) error{OutOfMemory}!void {
    const d = &f.defined;
    const is_new = try gpa.alloc(bool, d.entries.len);
    defer gpa.free(is_new);
    for (d.entries, is_new) |e, *new| {
        const key = try std.mem.concat(gpa, u8, &.{ f.path, "\x00", e.id });
        errdefer gpa.free(key);
        const at = try t.seen.getOrPut(gpa, key);
        new.* = !at.found_existing;
        if (at.found_existing) gpa.free(key);
    }
    for (t.saved.all.atLaunch) |id| if (d.named(id)) |i| if (is_new[i]) try t.launchIn(d, i);
}

fn launchIn(t: *Tweaks, d: *const Definition, i: u32) error{OutOfMemory}!void {
    const e = &d.entries[i];
    if (e.mode != .toggle) return;
    try t.turnOn(e.id, null);
    if (e.kind != .group or (e.follow != .both and e.follow != .on)) return;
    for (d.entries, 0..) |x, k| if (x.parent == i) try t.launchIn(d, @intCast(k));
}

pub fn setAtLaunch(t: *Tweaks, id: []const u8, on: bool) Error!void {
    var edit: Edit = .begin(t);
    defer edit.end();
    {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return error.NotFound;
        if (x.entry().mode != .toggle) return error.Invalid;
    }
    var all = try edit.all();
    all.atLaunch = try with(edit.arena.allocator(), all.atLaunch, &.{id}, on);
    try edit.write(all);
    t.moved();
}

/// The tweak `id` and the contents that follow its switch, with their files. Call with the lock held.
fn follow(t: *Tweaks, a: Allocator, id: []const u8, on: bool, ids: *std.ArrayList([]const u8), paths: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    if (isOneOf(ids.items, id)) return;
    try ids.append(a, try a.dupe(u8, id));
    var all = t.each(id);
    while (all.next()) |x| {
        if (!isOneOf(paths.items, x.file.path)) try paths.append(a, try a.dupe(u8, x.file.path));
        if (on) x.state().again() else x.state().clear();
        const goes = switch (x.entry().follow) {
            .both => true,
            .on => on,
            .off => !on,
            else => false,
        };
        if (x.entry().kind != .group or !goes) continue;
        for (x.file.defined.entries) |e| if (e.parent == x.index and e.mode == .toggle) try t.follow(a, e.id, on, ids, paths);
    }
}

/// `was` with `ids` added or removed.
fn with(a: Allocator, was: Saved.Ids, ids: []const []const u8, on: bool) error{OutOfMemory}!Saved.Ids {
    var out: std.ArrayList([]const u8) = .empty;
    for (was) |id| if (!isOneOf(ids, id)) try out.append(a, id);
    if (on) try out.appendSlice(a, ids);
    return out.items;
}

fn isOneOf(ids: []const []const u8, id: []const u8) bool {
    for (ids) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// Everything off, or all in the file at `path`.
pub fn allOff(t: *Tweaks, path: ?[]const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        for (t.files.items) |f| if (path == null or std.mem.eql(u8, path.?, f.path)) for (f.defined.entries, f.states) |e, *s| {
            s.clear();
            s.is_asked = false;
            t.turnOff(e.id);
        };
        if (path == null) t.forgetOn();
    }
    t.moved();
    t.wakeAll();
}

fn forgetOn(t: *Tweaks) void {
    for (t.on.keys(), t.on.values()) |id, x| {
        gpa.free(id);
        gpa.free(x.name);
    }
    t.on.clearRetainingCapacity();
}

/// Runs one with `once`, unless it's running.
pub fn run(t: *Tweaks, id: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const path = blk: {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return error.NotFound;
        if (x.entry().mode != .once) return error.Invalid;
        if (t.isHidden(x.file, x.index)) return error.NotFound;
        const s = x.state();
        if (s.is_asked) return;
        s.clear();
        s.is_asked = true;
        break :blk try arena.allocator().dupe(u8, x.file.path);
    };
    t.moved();
    t.wake(path);
}

pub fn press(t: *Tweaks, id: []const u8) Error!void {
    const runs_once, const on = blk: {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return error.NotFound;
        break :blk .{ x.entry().mode == .once, t.howIs(id).box };
    };
    return if (runs_once) t.run(id) else t.setOn(id, !on, null);
}

/// Null for its default, and with no `name` for all of its.
pub fn set(t: *Tweaks, id: []const u8, name: []const u8, to: ?W.SettingValue) Error!void {
    var edit: Edit = .begin(t);
    defer edit.end();
    const a = edit.arena.allocator();
    var all = try edit.all();
    const at = try all.values.map.getOrPut(a, try a.dupe(u8, id));
    if (!at.found_existing) at.value_ptr.* = .{};
    {
        t.lock.lock();
        defer t.lock.unlock();
        _ = t.find(id) orelse return error.NotFound;
        var any = false;
        var files = t.each(id);
        while (files.next()) |x| for (x.entry().values) |*v| {
            if (name.len > 0 and !std.mem.eql(u8, name, v.field.name)) continue;
            any = true;
            const there = if (x.file.live) |*l| l.named(id, v.field.name) else null;
            if (to) |given| {
                const made = try dyn.fill.make(a, x.file.unit, x.file.variant, v.type);
                try (try t.fieldOf(a, id, &v.field)).edit(a, made, given);
                const text = try Field.textOf(a, made);
                const json = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.Invalid;
                try at.value_ptr.map.put(a, try a.dupe(u8, v.field.name), json);
                if (there) |l| try l.field.edit(x.file.live.?.a, l.at, given);
            } else {
                _ = at.value_ptr.map.orderedRemove(v.field.name);
                if (there) |l| try refill(x.file.live.?.a, l, null);
            }
        };
        if (!any and name.len > 0) return error.NotFound;
    }
    if (at.value_ptr.map.count() == 0) _ = all.values.map.orderedRemove(id);
    try edit.write(all);
    t.moved();
}

/// Sets it from `text`, or from its file.
fn refill(a: Allocator, v: *const Live.Value, text: ?[]const u8) error{OutOfMemory}!void {
    @memset(v.at.ptr[0..@intCast(v.at.size())], 0);
    try v.field.fill(a, v.at, text);
}

/// Its shortcut: a key, none, or the file's default.
pub const Key = union(enum) { chord: Ui.Chord, none, default };

pub fn setKey(t: *Tweaks, id: []const u8, to: Key) Error!void {
    var edit: Edit = .begin(t);
    defer edit.end();
    const a = edit.arena.allocator();
    const scope = blk: {
        t.lock.lock();
        defer t.lock.unlock();
        const e = (t.find(id) orelse return error.NotFound).entry();
        if (e.mode == .live) return error.Invalid;
        break :blk e.key_scope;
    };
    const text: ?[]const u8 = switch (to) {
        .chord => |c| try std.fmt.allocPrint(a, "{f}", .{Chord.of(c) orelse return error.Invalid}),
        .none => "",
        .default => null,
    };
    if (scope == .global) {
        try t.chosen.write(.tweakKey(&.{ "tweakKeys", id }), if (text) |x| try std.json.Stringify.valueAlloc(a, x, .{}) else null);
        return t.moved();
    }
    var all = try edit.all();
    if (text) |x| try all.keys.map.put(a, id, x) else _ = all.keys.map.orderedRemove(id);
    try edit.write(all);
    t.moved();
}

/// Moves it before `before` in the same group, or last if empty.
pub fn move(t: *Tweaks, id: []const u8, before: []const u8) Error!void {
    var edit: Edit = .begin(t);
    defer edit.end();
    const a = edit.arena.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    const parent = blk: {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return error.NotFound;
        const in: ?Found = if (x.entry().parent) |p| .{ .file = x.file, .index = p } else null;
        var placed = false;
        for (try t.inside(a, in)) |y| {
            if (!std.mem.eql(u8, y.file.plugin, x.file.plugin)) continue;
            const other = y.entry().id;
            if (std.mem.eql(u8, other, before)) {
                try ids.append(a, try a.dupe(u8, id));
                placed = true;
            }
            if (!std.mem.eql(u8, other, id)) try ids.append(a, try a.dupe(u8, other));
        }
        if (!placed and before.len > 0) return error.Invalid;
        if (!placed) try ids.append(a, try a.dupe(u8, id));
        break :blk try a.dupe(u8, if (in) |p| p.entry().id else x.file.plugin);
    };
    var all = try edit.all();
    try all.order.map.put(a, parent, ids.items);
    try edit.write(all);
    t.moved();
}

// For what runs them

/// Whether each of `ids` should be running. Null asks about the file's shared code.
pub fn wanted(t: *Tweaks, path: []const u8, entries: []const Definition.Entry, out: []bool) bool {
    t.lock.lock();
    defer t.lock.unlock();
    @memset(out, false);
    const f = t.fileOf(path) orelse return false;
    for (entries, out) |e, *is| if (f.defined.named(e.id)) |i| {
        is.* = t.isWanted(f, i);
    };
    return t.isAnyWanted(f);
}

/// When each of `d`'s entries starts: in the order they were turned on, each after its groups.
pub fn turnsOf(t: *Tweaks, a: Allocator, d: *const Definition) error{OutOfMemory}![]const u32 {
    const turns = try a.alloc(u32, d.entries.len);
    @memset(turns, std.math.maxInt(u32));
    var next: u32 = 0;
    {
        t.lock.lock();
        defer t.lock.unlock();
        for (t.on.keys()) |id| if (d.named(id)) |i| takeTurn(d, turns, i, &next);
    }
    for (0..turns.len) |i| takeTurn(d, turns, @intCast(i), &next);
    return turns;
}

fn takeTurn(d: *const Definition, turns: []u32, i: u32, next: *u32) void {
    if (turns[i] != std.math.maxInt(u32)) return;
    if (d.entries[i].parent) |p| takeTurn(d, turns, p, next);
    turns[i] = next.*;
    next.* += 1;
}

pub fn anyWanted(t: *Tweaks, path: []const u8) bool {
    t.lock.lock();
    defer t.lock.unlock();
    return t.isAnyWanted(t.fileOf(path) orelse return false);
}

fn isAnyWanted(t: *const Tweaks, f: *const File) bool {
    for (f.defined.entries, 0..) |e, i| if (e.parent == null and t.isWanted(f, i)) return true;
    return false;
}

pub fn has(t: *Tweaks, path: []const u8) bool {
    t.lock.lock();
    defer t.lock.unlock();
    return t.fileOf(path) != null;
}

/// Says which are running, from `wanted`.
pub fn setUp(t: *Tweaks, path: []const u8, entries: []const Definition.Entry, up: []const bool) void {
    var any = false;
    {
        t.lock.lock();
        defer t.lock.unlock();
        const f = t.fileOf(path) orelse return;
        for (entries, up) |e, is| if (f.defined.named(e.id)) |i| {
            any = any or f.states[i].is_up != is;
            f.states[i].is_up = is;
        };
    }
    if (any) t.moved();
}

/// `id` failed to start, along with anything in it that should have. Null means the whole file at `path`.
pub fn failed(t: *Tweaks, path: []const u8, id: ?[]const u8, why: []const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        const f = t.fileOf(path) orelse return;
        const of: ?u32 = if (id) |x| f.defined.named(x) orelse return else null;
        // What's wanted changes with each failure
        var i = f.states.len;
        while (i > 0) {
            i -= 1;
            const in = if (of) |g| g == i or f.defined.isIn(@intCast(i), g) else true;
            if (in and t.isWanted(f, i)) f.states[i].fail(why);
        }
        if (of) |g| f.states[g].fail(why);
    }
    t.moved();
}

/// One with `once` has run, and can again.
pub fn finished(t: *Tweaks, path: []const u8, id: []const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        const f = t.fileOf(path) orelse return;
        f.states[f.defined.named(id) orelse return].is_asked = false;
    }
    t.moved();
}

/// What failed in the file at `path` is tried again.
pub fn retry(t: *Tweaks, path: []const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        for ((t.fileOf(path) orelse return).states) |*s| s.clear();
    }
    t.moved();
}

/// The file's values are at `live` until `detach`. Sets each to its saved value.
pub fn attach(t: *Tweaks, path: []const u8, live: Live) error{OutOfMemory}!void {
    t.lock.lock();
    defer t.lock.unlock();
    for (live.values) |*v| try t.fillIn(live.a, v);
    if (t.fileOf(path)) |f| f.live = live;
}

/// Resets the data of `id` to its saved values.
pub fn restart(t: *Tweaks, live: Live, id: []const u8) error{OutOfMemory}!void {
    t.lock.lock();
    defer t.lock.unlock();
    for (live.values) |*v| if (std.mem.eql(u8, v.id, id)) try t.fillIn(live.a, v);
}

fn fillIn(t: *Tweaks, a: Allocator, v: *const Live.Value) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try refill(a, v, try t.saved.value(arena.allocator(), v.id, v.field.name));
}

/// Nothing of the file's in any more.
pub fn detach(t: *Tweaks, path: []const u8) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        const f = t.fileOf(path) orelse return;
        f.live = null;
        for (f.states) |*s| s.is_up = false;
    }
    t.moved();
}

// For attached code

/// Adds it to the list, and to its plugin's things, unless that's closing.
pub fn addAttachment(t: *Tweaks, x: *Attachment) error{ OutOfMemory, Closing }!void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        try t.attached.ensureUnusedCapacity(gpa, 1);
        try x.thing.things.addProviding(&x.thing, .{ .kind = .tweak, .name = switch (x.code.func) {
            .any => x.id,
            .typed => |one| one.handle.name,
        } });
        t.attached.appendAssumeCapacity(x);
    }
    t.moved();
    t.wakeFor(x.id);
}

pub fn removeAttachment(t: *Tweaks, x: *Attachment) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        _ = t.attached.orderedRemove(std.mem.findScalar(*Attachment, t.attached.items, x).?);
        // Another that's attached later doesn't run what was asked of this one
        if (!t.isAttached(x.id)) if (t.find(x.id)) |f| if (f.entry().is_handle) {
            f.state().is_asked = false;
        };
    }
    t.moved();
    t.wakeFor(x.id);
}

/// What runs the file `id`'s in looks at it again.
fn wakeFor(t: *Tweaks, id: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const path = blk: {
        t.lock.lock();
        defer t.lock.unlock();
        const x = t.find(id) orelse return;
        break :blk arena.allocator().dupe(u8, x.file.path) catch return t.log.print(.err, "wraith.tweaks", "out of memory for {s}", .{id});
    };
    t.wake(path);
}

/// Everything attached to `id`, in order, with references. The list is in `a`.
pub fn attachedTo(t: *Tweaks, a: Allocator, id: []const u8) error{OutOfMemory}![]const *Attachment {
    t.lock.lock();
    defer t.lock.unlock();
    var out: std.ArrayList(*Attachment) = .empty;
    for (t.attached.items) |x| if (x.leaving == null and std.mem.eql(u8, x.id, id)) try out.append(a, x);
    for (out.items) |x| x.thing.ref();
    return out.items;
}

/// Whether it's still to hear of its tweak.
pub fn isLeaving(t: *Tweaks, x: *const Attachment) bool {
    t.lock.lock();
    defer t.lock.unlock();
    return x.leaving != null or std.mem.findScalar(*Attachment, t.attached.items, @constCast(x)) == null;
}

/// Starts `c` as a task in its plugin. False if that's gone, or ending and this isn't its `stop`.
pub fn serve(t: *Tweaks, c: *Attachment.Call) bool {
    t.lock.lock();
    defer t.lock.unlock();
    // Its plugin stays while it's listed
    if (std.mem.findScalar(*Attachment, t.attached.items, c.of) == null or (c.what != .stop and c.of.leaving != null)) return false;
    return c.of.thing.things.tasks.serve(c, Attachment.Call.run);
}

/// Marks `x` as being told it's on, or having been told it's off. False if it's ending.
pub fn setTold(t: *Tweaks, x: *Attachment, on: bool) bool {
    t.lock.lock();
    defer t.lock.unlock();
    if (on and x.leaving != null) return false;
    x.told = on;
    if (x.leaving) |bell| bell.ring();
    return true;
}

/// Turns off what `things` has attached, ringing `bell` for each, until `hasLeft`.
pub fn leave(t: *Tweaks, things: *const Things, bell: *Bell) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ids: std.ArrayList([]const u8) = .empty;
    {
        t.lock.lock();
        defer t.lock.unlock();
        for (t.attached.items) |x| if (x.thing.things == things) {
            x.leaving = bell;
            if (x.told) try ids.append(arena.allocator(), try arena.allocator().dupe(u8, x.id));
        };
    }
    if (ids.items.len == 0) return;
    t.moved();
    for (ids.items) |id| t.wakeFor(id);
}

/// Whether none of `things` still has to be told its tweak is off.
pub fn hasLeft(t: *Tweaks, things: *const Things) bool {
    t.lock.lock();
    defer t.lock.unlock();
    for (t.attached.items) |x| if (x.thing.things == things and x.told) return false;
    return true;
}

/// Tells attachments from `things`, which is ending, that their tweaks are off. Parks until they've run.
pub fn release(t: *Tweaks, things: *const Things) error{OutOfMemory}!void {
    var bell: Bell = .{ .fibers = things.tasks.fibers };
    try t.leave(things, &bell);
    while (true) {
        const seen = bell.seen();
        if (t.hasLeft(things)) break;
        bell.wait(seen, null);
    }
}

/// A hash of `id`'s values, to see if they changed.
pub fn hashOf(t: *Tweaks, a: Allocator, id: []const u8) error{OutOfMemory}!u64 {
    t.lock.lock();
    defer t.lock.unlock();
    const values = t.saved.all.values.map.getPtr(id) orelse return 0;
    return std.hash.Wyhash.hash(1, try std.json.Stringify.valueAlloc(a, values.*, .{}));
}

/// Sets the options for `name` of `id`, as in `Choices`.
pub fn setChoices(t: *Tweaks, id: []const u8, name: []const u8, texts: []const skry.String) error{OutOfMemory}!void {
    var x: Choices = .{ .arena = .init(gpa), .id = undefined, .name = undefined, .texts = undefined };
    errdefer x.arena.deinit();
    const a = x.arena.allocator();
    x.id = try a.dupe(u8, id);
    x.name = try a.dupe(u8, name);
    const copies = try a.alloc([]const u8, texts.len);
    for (texts, copies) |from, *to| to.* = try a.dupe(u8, from.slice());
    x.texts = copies;
    {
        t.lock.lock();
        defer t.lock.unlock();
        for (t.choices.items) |*was| {
            if (!std.mem.eql(u8, was.id, id) or !std.mem.eql(u8, was.name, name)) continue;
            was.arena.deinit();
            was.* = x;
            break;
        } else try t.choices.append(gpa, x);
    }
    t.moved();
}

/// They're as `id`'s file says.
pub fn forgetChoices(t: *Tweaks, id: []const u8) void {
    t.lock.lock();
    defer t.lock.unlock();
    var i = t.choices.items.len;
    while (i > 0) {
        i -= 1;
        if (!std.mem.eql(u8, t.choices.items[i].id, id)) continue;
        t.choices.items[i].arena.deinit();
        _ = t.choices.orderedRemove(i);
    }
}

test {
    _ = @import("tests.zig");
}
