//! The game's plugins. Each starts after its dependencies and stops before them, in its own task. Call `step` when `wake` is set.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const wraith = @import("wraith");
const folders = @import("shared_plugins");
const crash = @import("shared_crash");
const lang = @import("skry_lang");
const W = wraith.Wraith;
const skry = wraith.skry;
const Log = @import("shared_log");
const Api = @import("shared_units");
const Fibers = @import("host_fibers").Fibers;
const Manifest = @import("player/Manifest.zig");
const Packages = @import("Packages.zig");
const Link = @import("shared_link").Link;
const Plugin = @import("Plugin.zig");
const entry = @import("entry.zig");
const Answers = @import("game/Answers.zig");
const Tasks = @import("Tasks.zig");
const ScriptFile = @import("ScriptFile.zig");
const ProjectCheck = @import("ProjectCheck.zig");
const Consoles = @import("Consoles.zig");
const Script = @import("Script.zig");
const ScriptFiles = @import("ScriptFiles.zig");
const Session = @import("Sessions.zig").Session;
const PluginSettings = @import("settings/PluginSettings.zig");
const PluginSkry = @import("PluginSkry.zig");
const ScriptSource = @import("ScriptSource.zig");
const jobs = @import("jobs.zig");
const rt = @import("skry_rt_zig");

const Plugins = @This();

a: std.mem.Allocator,

/// What makes `control`'s promises.
runtime: rt.Runtime,

/// What each is loaded with.
host: Plugin.Host,

/// In the order they start, once `start` has ordered them, the project after all but those that need it.
list: std.ArrayList(*Entry) = .empty,

/// What runs the project's files and plugins' scripts.
files: ScriptFiles = undefined,

consoles: Consoles = undefined,

/// The loaded code of plugins and files, under the lock.
scripts: std.ArrayList(*Script) = .empty,

/// Of the project's Skry, which sees theirs.
checks: ProjectCheck = undefined,

/// The project, whose files are in memory. Starts after the rest, as it can use them all, and stops first, but for those that need it.
project: *Entry = undefined,

/// The plugin the project is, in place of an installed one with its id. Null without a `plugin.skry`. Under the lock.
is: ?Identity = null,

/// What it's to be, once what that changes has stopped. Under the lock.
turns: union(enum) { stays, into: ?Identity } = .stays,

/// The project's Skry that bridges are made with, till it's stopped. Under the lock.
bridged: std.ArrayList(*PluginSkry.Checked) = .empty,

/// Whether they're all stopping, last first.
stopping: bool = false,

/// Whether the last `step` left nothing starting or stopping. Only whoever runs `step` reads it.
settled: bool = true,

/// Reads and installs them.
packages: Fibers.Group = .{},

/// New ones from the daemon's last list, added once nothing's starting or stopping. Under the lock.
added: std.ArrayList(*Entry) = .empty,

/// Whether the daemon has sent a list since the first, which is out of date then. Under the lock.
is_relisted: bool = false,

/// One needs others now, as the game's another, so `order` is to run again. Under the lock.
is_out_of_order: bool = false,

/// Who's told once the daemon's last lists are in effect. Under the lock.
changed_answers: std.ArrayList(rt.Resolver) = .empty,

/// Held for entries' states, never while a plugin's code runs or a task waits.
lock: os.sync.Mutex = .{},

/// Set when one is turned on or off, or finishes starting or stopping, so `step` has work.
wake: Fibers.Signal,

/// Hears a plugin turned off or on, from `step`, to keep it for next time.
on_set: ?Hook = null,

/// Hears that what `Control.list` gives has changed, from `step`.
on_listed: ?Told = null,

/// How many there were when `on_listed` last heard. Under the lock.
heard_count: usize = 0,

control: Control = undefined,

const scope = "wraith.plugins";
pub const project_title = "Project";

pub const State = W.PluginState;

/// What a `plugin.skry` says a plugin is.
const Identity = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    id: []const u8,
    name: []const u8,
    version: []const u8,

    /// The ids of those it depends on.
    depends: []const skry.String,

    fn copy(x: Identity, gpa: std.mem.Allocator) error{OutOfMemory}!Identity {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const depends = try a.alloc(skry.String, x.depends.len);
        for (depends, x.depends) |*to, d| to.* = .from(try a.dupe(u8, d.slice()));
        var out: Identity = .{ .id = try a.dupe(u8, x.id), .name = try a.dupe(u8, x.name), .version = try a.dupe(u8, x.version), .depends = depends };
        out.arena = arena.state;
        return out;
    }

    fn free(x: Identity, gpa: std.mem.Allocator) void {
        x.arena.promote(gpa).deinit();
    }

    fn eql(x: ?Identity, y: ?Identity) bool {
        const s = x orelse return y == null;
        const t = y orelse return false;
        if (s.depends.len != t.depends.len) return false;
        for (s.depends, t.depends) |d, e| if (!std.mem.eql(u8, d.slice(), e.slice())) return false;
        return std.mem.eql(u8, s.id, t.id) and std.mem.eql(u8, s.name, t.name) and std.mem.eql(u8, s.version, t.version);
    }
};

pub const Hook = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque, id: []const u8, on: bool) void,
};

pub const Told = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque) void,
};

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,

    /// Where it's read from, a copy if it has code, and where it's installed or built.
    folder: []const u8,

    from: []const u8,
    definition: folders.Definition,

    skry: PluginSkry,
    source: W.PluginSource,

    /// The address of the repository it's installed from, if it is. In `arena`.
    repository: ?[]const u8 = null,

    /// Turned off in this game.
    off: bool,

    /// What `on_set` last heard.
    saved_off: bool,

    /// The copy a dev build loads in place of.
    replaces: ?W.PluginSource = null,

    /// Why the site turned this version off, so it doesn't start, if it did. In `arena`.
    disabled: ?[]const u8 = null,

    /// What it depends on in the game it's in, from when `order` last saw it stopped. In `arena`, but for the text.
    depends: []const W.Dependency = &.{},

    /// The game that's for, as `Targets.mark` has it.
    depends_for: ?u64 = null,

    /// Its dependencies, as indexes in `list`.
    needs: []const u32 = &.{},

    /// What has to run its code, by language, as plugins' `runs` has them.
    languages: []const []const u8 = &.{},

    /// The index in `list` of what runs its .NET code. One of `needs`.
    runner: ?u32 = null,

    state: State = .found,

    /// Why it isn't running, if it should be.
    problem: ?[]const u8 = null,

    plugin: ?*Plugin = null,

    /// Its start or stop.
    task: Fibers.Group = .{},

    /// Which of its games it started for.
    game: ?u64 = null,

    /// It started with its code on fibers.
    on_fibers: bool = false,

    /// Told to give up starting, so it's no failure if it does.
    told: bool = false,

    /// Files and consoles using it, which keep it loaded.
    users: u32 = 0,

    /// What files and consoles last heard it's doing.
    heard: struct { state: State, wanted: bool } = .{ .state = .found, .wanted = false },

    /// What the daemon's last list has for it. Under the lock.
    next: Next = .stays,

    pub const Next = union(enum) {
        stays,

        /// It's not on the list, so it stops and goes.
        goes,

        /// It's at a new folder, which this entry has read, so it stops and starts again from there.
        moves: *Entry,
    };

    pub fn id(e: *const Entry) []const u8 {
        return e.definition.id;
    }
};

/// Don't move it after this, as `control` points at it. Sets `host`'s `plugins`.
pub fn init(p: *Plugins, runtime: rt.Runtime, host: Plugin.Host) error{OutOfMemory}!void {
    p.* = .{ .a = host.a, .runtime = runtime, .host = host, .wake = .{ .fibers = host.fibers } };
    p.control = .{ .plugins = p };
    p.files = .{ .plugins = p };
    p.consoles = .{ .plugins = p };
    p.host.plugins = .from(&p.control);
    p.host.scripts = p;
    host.player.tweaks.providers = &host.display.providers;
    host.player.targets.listener = .{ .ctx = p, .changed = retarget };
    const e = try p.a.create(Entry);
    errdefer p.a.destroy(e);
    var arena: std.heap.ArenaAllocator = .init(p.a);
    errdefer arena.deinit();
    const m = try arena.allocator().create(W.Plugin);
    m.* = .{ .title = .from(project_title) };
    const id = ScriptFile.Place.project;
    e.* = .{ .arena = arena, .folder = "", .from = "", .definition = .{ .id = id, .name = id, .version = "", .plugin = m }, .skry = .{ .id = id, .api = host.api, .bridges = host.bridges, .targets = &host.player.targets }, .source = .dev, .off = false, .saved_off = false };
    try p.list.append(p.a, e);
    p.project = e;
    p.checks = .{ .plugins = p };
    p.checks.listen();
    host.fibers.on_disabled = &p.wake;
}

/// The chosen game of a family changed, so plugins for one restart or stop.
fn retarget(ctx: *anyopaque) void {
    const p: *Plugins = @ptrCast(@alignCast(ctx));
    p.files.retarget();
    p.checks.ask();
    p.wake.set();
}

/// Once stopped, and `idle`.
pub fn deinit(p: *Plugins) void {
    p.host.fibers.on_disabled = null;
    p.packages.wait(p.host.fibers);
    p.host.player.targets.forget();
    p.host.player.tweaks.forget();
    p.checks.deinit();
    p.files.deinit();
    p.consoles.deinit();
    std.debug.assert(p.scripts.items.len == 0);
    p.scripts.deinit(p.a);
    for (p.list.items) |e| {
        e.task.wait(p.host.fibers);
        std.debug.assert(e.plugin == null);
        if (e.next == .moves) p.drop(e.next.moves);
        p.drop(e);
    }
    p.list.deinit(p.a);
    std.debug.assert(p.bridged.items.len == 0);
    p.bridged.deinit(p.a);
    p.turn(.stays);
    if (p.is) |x| x.free(p.a);
    for (p.added.items) |e| p.drop(e);
    p.added.deinit(p.a);
    for (p.changed_answers.items) |r| r.fail(.gone);
    p.changed_answers.deinit(p.a);
}

/// An entry that isn't running, and isn't in `list`.
fn drop(p: *Plugins, e: *Entry) void {
    e.skry.deinit();
    e.arena.deinit();
    p.a.destroy(e);
}

pub const Read = struct {
    source: W.PluginSource = .dev,
    off: bool = false,

    /// Where it's installed or built, if `folder` is a copy.
    from: ?[]const u8 = null,

    /// Started again even if it's where it was.
    restart: bool = false,

    /// The copy a dev build loads in place of.
    replaces: ?W.PluginSource = null,

    /// Why the site turned this version off, if it did.
    disabled: ?[]const u8 = null,

    /// The address of the repository it's installed from, if it is.
    repository: ?[]const u8 = null,
};

/// Reads the plugin in `folder`, of the daemon's first list, if there is one. Skips it if its id is taken or there's a newer list.
pub fn read(p: *Plugins, io: std.Io, folder: []const u8, how: Read) std.mem.Allocator.Error!void {
    const e = try p.entryOf(io, folder, how) orelse return;
    p.lock.lock();
    defer p.lock.unlock();
    if (p.is_relisted) return p.drop(e);
    for (p.list.items) |x| if (std.mem.eql(u8, x.id(), e.id())) {
        p.print(.warn, "{s}: {s} is already at {s}", .{ e.from, e.id(), x.from });
        return p.drop(e);
    };
    errdefer p.drop(e);
    try p.host.player.targets.offer(e.definition.games);
    try p.list.append(p.a, e);
}

/// An entry for the plugin in `folder`, not yet in `list`. Null if there's none or it's wrong, which is logged.
fn entryOf(p: *Plugins, io: std.Io, folder: []const u8, how: Read) std.mem.Allocator.Error!?*Entry {
    var arena: std.heap.ArenaAllocator = .init(p.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    const from = how.from orelse folder;
    // The launcher says so, as nobody can do anything about it here
    if (how.source == .installed) if (try folders.levels.levelIn(p.a, io, folder)) |level| if (level != W.api_level) {
        p.print(.info, "{s} is for {s}, so it isn't loaded", .{ from, if (level < W.api_level) "an older Wraith" else "a newer Wraith" });
        arena.deinit();
        return null;
    };
    const r = try folders.read(a, p.a, p.host.api, io, folder) orelse {
        p.print(.err, "{s}: no {s}", .{ from, folders.file_name });
        arena.deinit();
        return null;
    };
    const definition = switch (r) {
        .ok => |d| d,
        .bad => |problem| {
            p.print(.err, "{s}: {f}", .{ from, problem });
            arena.deinit();
            return null;
        },
    };
    const e = try p.a.create(Entry);
    e.* = .{ .arena = undefined, .folder = try a.dupe(u8, folder), .from = try a.dupe(u8, from), .definition = definition, .skry = .{ .id = definition.id, .api = p.host.api, .bridges = p.host.bridges, .targets = &p.host.player.targets }, .source = how.source, .off = how.off, .saved_off = how.off, .replaces = how.replaces, .disabled = if (how.disabled) |why| try a.dupe(u8, why) else null, .repository = if (how.repository) |address| try a.dupe(u8, address) else null };
    e.arena = arena;
    return e;
}

/// A plugin folder from the daemon, as `Read` has it.
pub const Found = struct { folder: []const u8, read: Read };

/// The daemon's new list for this game. A plugin that's gone or moved stops after what needs it. `answer` is resolved once that's in effect.
pub fn change(p: *Plugins, io: std.Io, found: []const Found, answer: ?rt.Resolver) std.mem.Allocator.Error!void {
    var fresh: std.ArrayList(*Entry) = .empty;
    defer fresh.deinit(p.a);
    errdefer for (fresh.items) |e| p.drop(e);
    for (found) |f| {
        // One where it was stays as it is, unless it's to start again
        if (!f.read.restart and p.isAt(f.folder)) continue;
        try fresh.append(p.a, try p.entryOf(io, f.folder, f.read) orelse continue);
    }
    p.lock.lock();
    defer p.lock.unlock();
    try p.changed_answers.ensureUnusedCapacity(p.a, 1);
    p.is_relisted = true;
    for (p.list.items) |e| if (e != p.project) {
        if (e.next == .moves) p.drop(e.next.moves);
        e.next = for (found) |f| {
            if (!std.mem.eql(u8, f.folder, e.folder)) continue;
            e.replaces = f.read.replaces;
            try redisable(e, f.read.disabled);
            break .stays;
        } else .goes;
    };
    for (p.added.items) |e| p.drop(e);
    p.added.clearRetainingCapacity();
    while (fresh.pop()) |n| {
        if (p.named(n.id())) |e| {
            if (e == p.project or e.next == .moves) {
                p.drop(n);
                continue;
            }
            e.next = .{ .moves = n };
            continue;
        }
        const twice = for (p.added.items) |x| {
            if (std.mem.eql(u8, x.id(), n.id())) break true;
        } else false;
        if (twice) {
            p.drop(n);
            continue;
        }
        p.added.append(p.a, n) catch |err| {
            p.drop(n);
            return err;
        };
    }
    if (answer) |r| p.changed_answers.appendAssumeCapacity(r);
    p.wake.set();
}

/// Takes the site's word on `e`, copying a new reason into its arena. Under the lock.
fn redisable(e: *Entry, why: ?[]const u8) std.mem.Allocator.Error!void {
    const now = why orelse {
        e.disabled = null;
        return;
    };
    if (e.disabled) |was| if (std.mem.eql(u8, was, now)) return;
    e.disabled = try e.arena.allocator().dupe(u8, now);
}

/// Whether one's read from `folder`. Takes the lock.
fn isAt(p: *Plugins, folder: []const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.list.items) |e| if (std.mem.eql(u8, e.folder, folder)) return true;
    return false;
}

/// Whether the daemon's last list hasn't taken effect yet. Under the lock.
fn changing(p: *const Plugins) bool {
    if (p.is_out_of_order or p.added.items.len > 0 or p.changed_answers.items.len > 0 or p.turns == .into) return true;
    for (p.list.items) |e| if (e.next != .stays) return true;
    return false;
}

/// Puts the daemon's last list in effect, once those it changes have stopped. Under the lock.
fn apply(p: *Plugins) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < p.list.items.len) {
        const e = p.list.items[i];
        switch (e.next) {
            .stays => i += 1,
            .goes => {
                _ = p.list.orderedRemove(i);
                p.print(.info, "{s} was taken out", .{e.id()});
                p.host.player.targets.withdraw(e.definition.games);
                p.drop(e);
            },
            .moves => |n| {
                p.host.player.targets.withdraw(e.definition.games);
                e.skry.deinit();
                e.arena.deinit();
                const now: Entry = .{ .arena = n.arena, .folder = n.folder, .from = n.from, .definition = n.definition, .skry = n.skry, .source = n.source, .off = e.off, .saved_off = e.saved_off, .replaces = n.replaces, .disabled = n.disabled, .repository = n.repository };
                // Its last task may still be leaving its group
                inline for (@typeInfo(Entry).@"struct".field_names) |name| if (comptime !std.mem.eql(u8, name, "task")) {
                    @field(e, name) = @field(now, name);
                };
                p.a.destroy(n);
                p.print(.info, "{s} {s} is from {s} now", .{ e.id(), e.definition.version, e.from });
                try p.host.player.targets.offer(e.definition.games);
                i += 1;
            },
        }
    }
    try p.list.ensureUnusedCapacity(p.a, p.added.items.len);
    for (p.added.items) |e| {
        try p.host.player.targets.offer(e.definition.games);
        p.list.appendAssumeCapacity(e);
    }
    p.added.clearRetainingCapacity();
    if (p.turns == .into) {
        if (p.is) |x| x.free(p.a);
        p.is = p.turns.into;
        p.turns = .stays;
        if (p.is) |x| p.print(.info, "the project is {s} now", .{x.id});
    }
    for (p.list.items) |e| {
        if (e == p.project or e.state == .running) continue;
        // What it needed may be here now
        if (e.state == .skipped) {
            e.state = .found;
            e.problem = null;
        }
        // Its checks may have read folders that changed
        e.skry.deinit();
        e.skry = .{ .id = e.id(), .api = p.host.api, .bridges = p.host.bridges, .targets = &p.host.player.targets };
    }
    try p.order();
    for (p.changed_answers.items) |r| rt.resolve(r, {});
    p.changed_answers.clearRetainingCapacity();
}

/// Sorts them by dependencies, then starts the ready ones.
pub fn start(p: *Plugins) std.mem.Allocator.Error!void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        try p.order();
    }
    // Its files can run before its turn to start
    const project = p.project;
    project.plugin = Plugin.load(p.host, .{ .id = project.id(), .title = project_title, .code = .none }) catch return error.OutOfMemory;
    try p.identify();
    p.checks.ask();
    p.host.player.tweaks.begin(.{ .ctx = p, .wake = wakeFile });
    p.step();
}

/// Reads which plugin the project is, as its `plugin.skry` may have changed. One that's wrong changes nothing.
pub fn identify(p: *Plugins) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(p.a);
    defer arena.deinit();
    const now: ?Identity = if (try Manifest.read(arena.allocator(), p.host.api, &p.host.player.project)) |r| switch (r) {
        .ok => |d| blk: {
            const here = try p.dependsHere(arena.allocator(), d);
            const depends = try arena.allocator().alloc(skry.String, here.len);
            for (depends, here) |*to, x| to.* = x.id;
            break :blk .{ .id = d.id, .name = d.name, .version = d.version, .depends = depends };
        },
        .bad => return,
    } else null;
    p.lock.lock();
    defer p.lock.unlock();
    if (p.turns == .into and Identity.eql(p.turns.into, now)) return;
    p.turn(if (Identity.eql(p.is, now)) .stays else .{ .into = if (now) |x| try x.copy(p.a) else null });
    p.wake.set();
}

/// Under the lock.
fn turn(p: *Plugins, to: @FieldType(Plugins, "turns")) void {
    if (p.turns == .into) if (p.turns.into) |x| x.free(p.a);
    p.turns = to;
}

/// Whether the project's in place of `e`, or is about to be.
fn isTaken(p: *const Plugins, e: *const Entry) bool {
    if (e == p.project) return false;
    if (p.is) |x| if (std.mem.eql(u8, x.id, e.id())) return true;
    if (p.turns == .into) if (p.turns.into) |x| return std.mem.eql(u8, x.id, e.id());
    return false;
}

/// Whether it depends on the project, through others too.
fn needsProject(p: *const Plugins, e: *const Entry) bool {
    for (e.needs) |at| if (p.list.items[at] == p.project or p.needsProject(p.list.items[at])) return true;
    return false;
}

/// The index of what a plugin that depends on `id` gets.
fn neededAt(p: *const Plugins, id: []const u8) ?usize {
    if (p.is) |x| if (std.mem.eql(u8, x.id, id)) return std.mem.findScalar(*Entry, p.list.items, p.project);
    return p.indexOf(id);
}

/// A file's tweaks may have been turned on or off.
fn wakeFile(ctx: *anyopaque, path: []const u8) void {
    const p: *Plugins = @ptrCast(@alignCast(ctx));
    p.files.wake(path) catch p.print(.err, "out of memory to run {s}", .{path});
}

/// Sorts plugins after their dependencies. Skips ones with missing, outdated or circular dependencies.
fn order(p: *Plugins) std.mem.Allocator.Error!void {
    const n = p.list.items.len;
    var sorted: std.ArrayList(*Entry) = try .initCapacity(p.a, n);
    defer sorted.deinit(p.a);
    const placed = try p.a.alloc(bool, n);
    defer p.a.free(placed);
    @memset(placed, false);
    p.is_out_of_order = false;
    for (p.list.items) |e| {
        // One that's running stops before what it started with
        if (e.state != .running and !busy(e.state)) {
            // It may have what it needs in this one
            if (p.isOutdated(e) and e.state == .skipped) e.state = .found;
            e.depends_for = p.host.player.targets.mark(e.definition.games);
            e.depends = try p.dependsHere(e.arena.allocator(), e.definition);
        }
        for (e.depends) |dep| {
            const other = p.list.items[
                p.neededAt(dep.id.slice()) orelse {
                    p.skip(e, "{s} needs {s}, which isn't installed", .{ e.id(), dep.id.slice() });
                    break;
                }
            ];
            const version = if (other == p.project) p.is.?.version else other.definition.version;
            if (dep.min.optional()) |min| if (folders.older(version, min)) {
                p.skip(e, "{s} needs {s} {s} or later, not {s}", .{ e.id(), dep.id.slice(), min, version });
                break;
            };
        }
        e.languages = try folders.runBy(e.arena.allocator(), e.definition.plugin);
        for (e.languages) |language| if (p.runnerOf(language) == null) {
            p.skip(e, "{s} is written in {s}, and no plugin here runs it", .{ e.id(), language });
            break;
        };
    }
    // Whatever's left when nothing more can be placed depends on itself
    while (sorted.items.len < n) {
        var progress = false;
        for (p.list.items, 0..) |e, i| {
            if (placed[i] or e == p.project) continue;
            const ready = for (e.depends) |dep| {
                const at = p.neededAt(dep.id.slice()) orelse continue;
                if (!placed[at]) break false;
            } else for (e.languages) |language| {
                if (p.runnerOf(language)) |at| if (!placed[at]) break false;
            } else true;
            if (!ready) continue;
            placed[i] = true;
            sorted.appendAssumeCapacity(e);
            progress = true;
        }
        if (progress) continue;
        // After all but those that need it
        const project = std.mem.findScalar(*Entry, p.list.items, p.project).?;
        if (!placed[project]) {
            placed[project] = true;
            sorted.appendAssumeCapacity(p.project);
            continue;
        }
        for (p.list.items, 0..) |e, i| if (!placed[i]) {
            p.skip(e, "{s} depends on itself through its dependencies", .{e.id()});
            placed[i] = true;
            sorted.appendAssumeCapacity(e);
        };
    }
    @memcpy(p.list.items, sorted.items);
    for (p.list.items) |e| {
        const needs = try e.arena.allocator().alloc(u32, e.depends.len + e.languages.len);
        var count: usize = 0;
        for (e.depends) |dep| if (p.neededAt(dep.id.slice())) |at| {
            needs[count] = @intCast(at);
            count += 1;
        };
        for (e.languages) |language| if (p.runnerOf(language)) |at| {
            needs[count] = @intCast(at);
            count += 1;
        };
        const m = e.definition.plugin;
        const code: ?[]const u8 = if (m.dotnet.get() != null) folders.dotnet else if (folders.scriptOf(m)) |s| s.language else null;
        if (code) |language| if (p.runnerOf(language)) |at| {
            e.runner = @intCast(at);
        };
        e.needs = needs[0..count];
    }
}

/// What it depends on is for another game than this. Under the lock.
fn isOutdated(p: *const Plugins, e: *const Entry) bool {
    if (e == p.project or e.state == .running or busy(e.state)) return false;
    return e.depends_for != p.host.player.targets.mark(e.definition.games);
}

/// What `d` depends on in the game this is, in `a`, pointing into it.
fn dependsHere(p: *const Plugins, a: std.mem.Allocator, d: folders.Definition) error{OutOfMemory}![]const W.Dependency {
    var out: std.ArrayList(W.Dependency) = .empty;
    try folders.addDepends(a, &out, d.plugin.depends.slice());
    for (d.games) |family| {
        const now = try p.host.player.targets.current(a, family.name) orelse continue;
        for (family.tags) |t| if (std.mem.eql(u8, t.name, now)) try folders.addDepends(a, &out, t.depends);
    }
    return out.items;
}

/// The first that runs `language`.
fn runnerOf(p: *const Plugins, language: []const u8) ?usize {
    for (p.list.items, 0..) |e, i| for (e.definition.plugin.runs.slice()) |x| {
        if (std.mem.eql(u8, x.slice(), language)) return i;
    };
    return null;
}

/// The title of the plugin called `id`, in `a`.
pub fn pluginTitle(p: *Plugins, a: std.mem.Allocator, id: []const u8) std.mem.Allocator.Error![]const u8 {
    p.lock.lock();
    defer p.lock.unlock();
    return a.dupe(u8, (p.named(id) orelse return id).definition.plugin.title.slice());
}

/// Whether any active plugin runs `language`.
pub fn runs(p: *Plugins, language: []const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return p.wanted(p.runnerOf(language) orelse return false);
}

/// The title of the plugin whose only code is this file, as the file then uses the plugin's id.
pub fn titleOfOnlyCode(p: *Plugins, a: std.mem.Allocator, place: ScriptFile.Place) error{OutOfMemory}!?[]const u8 {
    p.lock.lock();
    defer p.lock.unlock();
    const m = (p.named(place.plugin) orelse return null).definition.plugin;
    if (m.native.get() != null or m.dotnet.get() != null or folders.scriptOf(m) != null or m.wrs.len != 1 or !std.mem.eql(u8, m.wrs.slice()[0].slice(), place.path)) return null;
    return try a.dupe(u8, m.title.slice());
}

fn indexOf(p: *const Plugins, id: []const u8) ?usize {
    for (p.list.items, 0..) |e, i| if (std.mem.eql(u8, e.id(), id)) return i;
    return null;
}

pub fn named(p: *const Plugins, id: []const u8) ?*Entry {
    return p.list.items[p.indexOf(id) orelse return null];
}

/// Stops the project, then dependents before their dependencies, with `step`.
pub fn stop(p: *Plugins) void {
    p.stopping = true;
    p.step();
}

/// The one called `id`, while any file of its runs.
pub fn pluginOf(p: *Plugins, id: []const u8) *Plugin {
    p.lock.lock();
    defer p.lock.unlock();
    return p.named(id).?.plugin.?;
}

/// Moves each on as far as it can go now, then says which were turned off or on.
pub fn step(p: *Plugins) void {
    var is_news = false;

    // The project was running before one of them was
    var came = false;
    {
        p.lock.lock();
        defer p.lock.unlock();
        var moved = true;
        while (moved) {
            moved = false;
            for (p.list.items) |e| if (p.isOutdated(e)) {
                p.is_out_of_order = true;
            };
            for (p.list.items, 0..) |e, i| {
                const did = if (p.wanted(i)) p.advance(e) else p.retire(i);
                moved = did or moved;
            }
            if (!moved and p.changing() and !p.pending()) {
                // The project sees others now
                came = came or p.turns == .into;
                p.apply() catch p.print(.err, "out of memory to change the plugins", .{});
                moved = true;
            }
        }
        for (p.list.items, 0..) |e, i| {
            const now: @TypeOf(e.heard) = .{ .state = e.state, .wanted = p.wanted(i) };
            if (std.meta.eql(e.heard, now)) continue;
            if (now.state == .running and e.heard.state != .running and e != p.project and p.project.heard.state == .running) came = true;
            e.heard = now;
            is_news = true;
        }
        if (p.list.items.len != p.heard_count) {
            p.heard_count = p.list.items.len;
            is_news = true;
        }
        p.settled = !p.pending();
    }
    if (is_news) {
        p.files.ringAll();
        p.consoles.ringAll();
        if (p.on_listed) |h| h.call(h.context);
    }
    if (came) {
        p.checks.ask();
        p.files.retry() catch p.print(.err, "out of memory to run the project's files again", .{});
    }
    p.consoles.sweep();
    while (p.changed()) |e| if (p.on_set) |h| h.call(h.context, e.id(), !e.saved_off);
}

/// One turned off or on since `on_set` last heard.
fn changed(p: *Plugins) ?*Entry {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.list.items) |e| if (e.off != e.saved_off) {
        e.saved_off = e.off;
        return e;
    };
    return null;
}

/// Steps until nothing is starting or stopping, consoles included.
pub fn idle(p: *Plugins) void {
    while (true) {
        p.step();
        if (p.settled and !p.consoles.areMoving()) return;
        p.wake.wait();
    }
}

/// Whether a plugin is still starting. Ignores ones waiting for the game's .NET. Under the lock.
fn coming(p: *const Plugins) bool {
    for (p.list.items, 0..) |e, i| {
        if (e == p.project or p.waits(e) or p.needsProject(e)) continue;
        if (e.state == .starting or (e.state == .found and p.wanted(i))) return true;
    }
    return false;
}

fn waits(p: *const Plugins, e: *const Entry) bool {
    if (e.definition.plugin.dotnet.get()) |d| if (d.ifNone == .wait) return true;
    for (e.needs) |at| if (p.waits(p.list.items[at])) return true;
    return false;
}

/// Whether any is still starting or stopping, or still to stop. Under the lock.
fn pending(p: *const Plugins) bool {
    for (p.list.items, 0..) |e, i| {
        if (busy(e.state)) return true;
        if (e.state == .running and !p.wanted(i)) return true;
    }
    return false;
}

/// Whether `e` has started.
pub fn running(p: *Plugins, e: *const Entry) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return e.state == .running;
}

/// Not off, for this game, and not superseded.
fn isOn(p: *const Plugins, e: *const Entry) bool {
    return !e.off and e.disabled == null and p.fits(e) and !p.isTaken(e) and p.standIn(e) == null;
}

/// Whether what's at `i` is a library that nothing on depends on.
fn isUnneeded(p: *const Plugins, i: usize) bool {
    const e = p.list.items[i];
    if (!e.definition.plugin.library) return false;
    if (p.is) |x| for (x.depends) |d| if (std.mem.eql(u8, d.slice(), e.id())) return false;
    // What depends on it comes after it
    for (p.list.items[i + 1 ..], i + 1..) |o, at| {
        if (std.mem.findScalar(u32, o.needs, @intCast(i)) == null) continue;
        // One that moves still needs it, so it isn't started again too
        if (o.next != .goes and p.isOn(o) and !p.isUnneeded(at)) return false;
    }
    return true;
}

/// Not stopping, on, a library only if it's needed, and nothing it needs isn't.
fn wanted(p: *const Plugins, i: usize) bool {
    const e = p.list.items[i];
    if (p.stopping or e.next != .stays or !p.isOn(e) or p.isUnneeded(i) or p.isToLeaveFibers(e)) return false;
    for (e.needs) |at| {
        // They start again once it is what it's to be
        if (p.list.items[at] == p.project and p.turns == .into) return false;
        if (!p.wanted(at)) return false;
    }
    return true;
}

/// It's to start again off fibers, as they were disabled since.
fn isToLeaveFibers(p: *const Plugins, e: *const Entry) bool {
    return e.on_fibers and (e.state == .running or busy(e.state)) and p.host.fibers.disabled.load(.acquire);
}

/// Whether `e`'s code would start on fibers. The project's own is only files, which need no new start.
fn startsOnFibers(p: *const Plugins, e: *const Entry) bool {
    const m = e.definition.plugin;
    if (e == p.project or m.dotnet.get() != null or p.host.fibers.disabled.load(.acquire)) return false;
    return if (m.native.get()) |n| n.fibers else true;
}

/// It's for this game, and if it's running, as that one.
fn fits(p: *const Plugins, e: *const Entry) bool {
    if (e.definition.games.len == 0) return true;
    const now = p.host.player.targets.mark(e.definition.games) orelse return false;
    return e.state == .found or e.state == .off or e.state == .stopped or e.game == now;
}

/// One on for this game that supersedes `e`, if `e` doesn't name it back.
fn standIn(p: *const Plugins, e: *const Entry) ?*const Entry {
    for (p.list.items) |o| {
        if (o == e or o.off or o.disabled != null or !p.fits(o) or o.state == .failed or o.state == .skipped) continue;
        if (replaces(o, e)) return o;
    }
    return null;
}

/// Whether `by` supersedes `e`, and `e` doesn't supersede it back.
fn replaces(by: *const Entry, e: *const Entry) bool {
    return folders.supersedes(by.definition.plugin, e.id()) and !folders.supersedes(e.definition.plugin, by.id());
}

/// Why it's off in this game, in `a`, if the site turned it off, it's superseded or it's for other games.
fn misfit(p: *const Plugins, a: std.mem.Allocator, e: *const Entry) error{OutOfMemory}!?[]const u8 {
    if (e.disabled) |why| return try std.fmt.allocPrint(a, "Turned off where it's from: {s}", .{why});
    if (e.off) return null;
    if (p.isTaken(e)) return "The project is in its place";
    if (p.standIn(e)) |by| return try std.fmt.allocPrint(a, "{s} supersedes it", .{by.id()});
    if (p.host.player.targets.mark(e.definition.games) != null) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "it's for other games:");
    for (e.definition.games, 0..) |family, i| for (family.tags, 0..) |tag, k| try out.print(a, "{s} {s}", .{ if (i + k > 0) "," else "", tag.name });
    return out.items;
}

fn busy(s: State) bool {
    return switch (s) {
        .starting, .failing, .stopping => true,
        else => false,
    };
}

/// Runs `function` as `e`'s task. False if it can't.
fn begin(p: *Plugins, e: *Entry, comptime function: fn (*Plugins, *Entry) void) bool {
    const Job = struct { p: *Plugins, e: *Entry };
    // Its last was told to stop, not this
    e.task.renew();
    e.told = false;
    e.task.start(p.host.fibers, Job{ .p = p, .e = e }, struct {
        fn run(j: Job) void {
            function(j.p, j.e);
            j.p.wake.set();
        }
    }.run) catch return false;
    return true;
}

/// The task that loads and starts it. Stops and unloads it on failure.
fn bringUp(p: *Plugins, e: *Entry) void {
    var arena: std.heap.ArenaAllocator = .init(p.a);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const plugin = if (e == p.project) e.plugin.? else blk: {
        p.print(.debug, "loading {s} {s} from {s}", .{ e.id(), e.definition.version, e.folder });
        const path, const loaded = p.loadIn(a, e, &why) catch return p.settle(e, .skipped);
        const plugin = loaded catch |err| {
            p.lock.lock();
            defer p.lock.unlock();
            if (e.told) {
                e.state = .stopped;
                return;
            }
            return p.skip(e, "{s}: can't load {s}: {s}", .{ e.id(), path, if (why.len > 0) why else @errorName(err) });
        };
        p.lock.lock();
        defer p.lock.unlock();
        e.plugin = plugin;
        p.print(.debug, "loaded {s}, starting it", .{e.id()});
        break :blk plugin;
    };
    var started = plugin.start();
    why = plugin.why;
    if (started) {
        started = p.startFiles(a, e, &why) catch blk: {
            why = "out of memory";
            break :blk false;
        };
    }
    const told = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        if (started) {
            e.state = .running;
            if (e != p.project) p.print(.debug, "started {s}", .{e.id()});
            return;
        }
        e.state = .failing;
        if (e.told) break :blk true;
        if (why.len > 0) p.note(e, "{s} didn't start: {s}", .{ e.id(), why }) else p.note(e, "{s} didn't start", .{e.id()});
        break :blk false;
    };
    // It may not have taken the cancel, and stops in its own time
    p.host.fibers.io().checkCancel() catch {};
    p.takeDown(e);
    p.settle(e, if (told) .stopped else .failed);
}

/// Runs its scripts in order, then its active tweaks. False on failure, with the reason in `why`.
fn startFiles(p: *Plugins, a: std.mem.Allocator, e: *const Entry, why: *[]const u8) error{OutOfMemory}!bool {
    const is_project = e == p.project;
    const m = if (!is_project) e.definition.plugin else if (try Manifest.read(a, p.host.api, &p.host.player.project)) |r| switch (r) {
        .ok => |d| d.plugin,
        .bad => |bad| {
            p.host.log.print(.err, "wraith.project", "{f}", .{bad});
            return true;
        },
    } else return true;
    // Listed first, so its scripts can find them
    if (!is_project) try p.checks.readPlugin(e.id(), .starting);
    for (m.wrs.slice()) |path| {
        const key = try (ScriptFile.Place{ .plugin = e.id(), .path = path.slice() }).keyIn(a);
        try p.files.run(key);
        if (p.files.awaitStart(key) catch return false) continue;
        // A problem in one project file doesn't affect the rest
        if (is_project) continue;
        why.* = try p.files.whyOf(a, key);
        return false;
    }
    // Project files are read while they're being edited
    if (!is_project) try p.checks.readPlugin(e.id(), .ready);
    return true;
}

/// Its code's path and it loaded, or why not, all but the plugin in `a`.
fn loadIn(p: *Plugins, a: std.mem.Allocator, e: *Entry, why: *[]const u8) std.mem.Allocator.Error!struct { []const u8, Plugin.Error!*Plugin } {
    const m = e.definition.plugin;
    var see: Seen = .{};
    const runner = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        try p.seen(a, e, &see);
        break :blk if (e.runner) |at| p.list.items[at].plugin.? else null;
    };
    const script = folders.scriptOf(m);
    const path = if (fileOf(m) orelse if (script) |s| s.path else null) |f| try std.fs.path.resolve(a, &.{ e.folder, f }) else e.id();
    const checked = p.checkedFor(a, e, why) catch |err| return .{ path, if (err == error.OutOfMemory) error.OutOfMemory else error.BadSkry };
    defer if (checked) |c| c.unref();
    const o: Plugin.Options = .{
        .id = e.id(),
        .title = m.title.slice(),
        .code = if (m.dotnet.get() != null)
            .{ .dotnet = .{ .path = path, .if_none = m.dotnet.value.ifNone, .runner = runner.? } }
        else if (script) |s|
            .{ .script = .{ .path = s.path, .language = s.language, .runner = runner.? } }
        else if (m.native.get() != null)
            .{ .native = .{ .path = path, .unloads = m.native.value.unloads, .fibers = m.native.value.fibers } }
        else
            .none,
        .folder = if (e.folder.len > 0) try a.dupe(u8, e.folder) else null,
        .deps = try std.fs.path.join(a, &.{ e.folder, entry.deps }),
        .checked = checked,
        .depends = see.plugins.items,
        .problem = .{ a, why },
    };
    return .{ path, Plugin.load(p.host, o) };
}

/// What `e`'s code sees, with a reference. Null if it has no code and declares nothing.
pub fn checkedFor(p: *Plugins, a: std.mem.Allocator, e: *Entry, why: *[]const u8) PluginSkry.Error!?*PluginSkry.Checked {
    const sources = try p.readSkry(e.id(), a, why);
    defer sources.unref();
    const m = e.definition.plugin;
    if (!sources.declares() and m.native.get() == null and m.dotnet.get() == null and folders.scriptOf(m) == null) return null;
    const c = try sources.check(null);
    errdefer c.unref();
    // Its `.wrs` files report their problems when they run
    const is_wrong = c.seen() == null or for (sources.files) |f| {
        if (f.is_broken and !f.is_private) break true;
    } else false;
    if (!is_wrong) return c;
    why.* = try c.why(a);
    return error.Failed;
}

/// The current Skry of the plugin `id`. On failure, `why` has the reason.
pub fn readSkry(p: *Plugins, id: []const u8, a: std.mem.Allocator, why: *[]const u8) PluginSkry.Error!*PluginSkry.Sources {
    var arena: std.heap.ArenaAllocator = .init(p.a);
    defer arena.deinit();
    var see: Seen = .{};
    const e = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        const e = p.named(id) orelse {
            why.* = try std.fmt.allocPrint(a, "no plugin {s}", .{id});
            return error.Failed;
        };
        try p.seen(arena.allocator(), e, &see);
        break :blk e;
    };
    return e.skry.read(p.host.fibers.io(), see.folders.items, if (e == p.project) &p.host.player.project else null, a, why);
}

/// What a plugin's code sees, through others too.
const Seen = struct {
    folders: std.ArrayList(PluginSkry.Folder) = .empty,

    /// Its dependencies with code, all running.
    plugins: std.ArrayList(*Plugin) = .empty,
};

/// What code in the files of the plugin called `id` is run with.
pub const SeenBy = struct {
    plugin: *Plugin,
    settings: []const *const PluginSettings,

    /// Of each plugin it sees.
    preludes: []const ScriptSource.Preludes,
};

/// In `a`, while any file of its runs. The project's are run with the settings of none.
pub fn seenBy(p: *Plugins, a: std.mem.Allocator, id: []const u8) error{OutOfMemory}!SeenBy {
    var see: Seen = .{};
    p.lock.lock();
    defer p.lock.unlock();
    const e = p.named(id).?;
    try p.seen(a, e, &see);
    const settings = try a.alloc(*const PluginSettings, see.plugins.items.len);
    for (settings, see.plugins.items) |*to, x| to.* = &x.lifetime.settings;
    var preludes: std.ArrayList(ScriptSource.Preludes) = .empty;
    for (see.folders.items) |f| {
        const given = p.named(f.id).?.definition.plugin.preludes.slice();
        if (given.len == 0) continue;
        const files = try a.alloc([]const u8, given.len);
        for (files, given) |*to, x| to.* = try a.dupe(u8, x.slice());
        try preludes.append(a, .{ .plugin = f.id, .library = f.name, .folder = f.path, .files = files });
    }
    return .{ .plugin = e.plugin.?, .settings = settings, .preludes = preludes.items };
}

/// Its folder, then each dependency's. The project sees every plugin that doesn't need it, but depends on none.
fn seen(p: *Plugins, a: std.mem.Allocator, e: *const Entry, out: *Seen) std.mem.Allocator.Error!void {
    for (out.folders.items) |f| if (std.mem.eql(u8, f.id, e.id())) return;
    if (e == p.project and out.folders.items.len == 0) {
        var all: std.ArrayList([]const u8) = .empty;
        try out.folders.append(a, .{ .id = try a.dupe(u8, e.id()), .name = try a.dupe(u8, e.definition.name), .path = "" });
        for (p.list.items) |x| if (x != e and !p.isTaken(x) and !p.needsProject(x) and p.host.player.targets.mark(x.definition.games) != null) {
            try out.folders.append(a, try folderOf(p, a, x));
            try all.append(a, out.folders.getLast().name);
        };
        out.folders.items[0].uses = all.items;
        return;
    }
    if (e.plugin) |x| try out.plugins.append(a, x);
    try out.folders.append(a, try folderOf(p, a, e));
    for (if (e == p.project) try p.neededByProject(a) else e.needs) |at| try p.seen(a, p.list.items[at], out);
}

/// A copy in `a`, as `e` can go once the lock's let go.
fn folderOf(p: *Plugins, a: std.mem.Allocator, e: *const Entry) std.mem.Allocator.Error!PluginSkry.Folder {
    const needs = if (e == p.project) try p.neededByProject(a) else e.needs;
    const uses = try a.alloc([]const u8, needs.len);
    for (uses, needs) |*name, at| name.* = try a.dupe(u8, p.libraryOf(p.list.items[at]));
    if (e == p.project) return .{ .id = try a.dupe(u8, e.id()), .name = try a.dupe(u8, p.libraryOf(e)), .path = "", .uses = uses, .inputs = try p.projectSkry(a) };
    return .{ .id = try a.dupe(u8, e.id()), .name = try a.dupe(u8, e.definition.name), .path = try a.dupe(u8, e.folder), .uses = uses };
}

/// Whether the library called `name` is the project's, for others.
pub fn isProjects(p: *Plugins, name: []const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return if (p.is) |x| std.mem.eql(u8, x.name, name) else false;
}

/// The name of its Skry library.
fn libraryOf(p: *const Plugins, e: *const Entry) []const u8 {
    return if (e == p.project) p.is.?.name else e.definition.name;
}

/// The indexes of those the project depends on, but for any that needs it, in `a`.
fn neededByProject(p: *const Plugins, a: std.mem.Allocator) error{OutOfMemory}![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (p.is.?.depends) |d| {
        const at = p.indexOf(d.slice()) orelse continue;
        if (!p.needsProject(p.list.items[at])) try out.append(a, @intCast(at));
    }
    return out.items;
}

/// The plugins the project's files name that it doesn't depend on, in `a`.
pub fn projectUses(p: *Plugins, a: std.mem.Allocator) error{OutOfMemory}![]const W.Dependency {
    const Candidate = struct { id: []const u8, name: []const u8, version: ?[]const u8 };
    var candidates: std.ArrayList(Candidate) = .empty;
    {
        p.lock.lock();
        defer p.lock.unlock();
        for (p.list.items) |e| {
            // A dev one's here even if it's for other games
            if (e == p.project or !p.fits(e) or p.isTaken(e) or p.needsProject(e)) continue;
            const depends: []const skry.String = if (p.is) |x| x.depends else &.{};
            const is_listed = for (depends) |d| {
                if (std.mem.eql(u8, d.slice(), e.id())) break true;
            } else false;
            // A built-in comes with Wraith, so any version will do
            if (!is_listed) try candidates.append(a, .{ .id = try a.dupe(u8, e.id()), .name = try a.dupe(u8, e.definition.name), .version = if (e.source == .builtin) null else try a.dupe(u8, e.definition.version) });
        }
    }
    var out: std.ArrayList(W.Dependency) = .empty;
    const project = &p.host.player.project;
    const paths = try project.list(a, "", "");
    for (candidates.items) |x| for (paths) |path| {
        if (std.mem.eql(u8, path, folders.file_name) or (!folders.isSkry(path) and folders.languageOf(path).len == 0)) continue;
        const text = project.read(a, path) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        if (!names(text, x.name)) continue;
        try out.append(a, .{ .id = .from(x.id), .min = .from(x.version) });
        break;
    };
    return out.items;
}

/// Whether `text` has the library `name` in it, whole, outside quotes and comments' lines.
fn names(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//") or std.mem.startsWith(u8, code, "--")) continue;
        var from: usize = 0;
        while (std.mem.findPos(u8, line, from, name)) |at| {
            from = at + name.len;
            const before = if (at > 0) line[at - 1] else ' ';
            const after = if (from < line.len) line[from] else ' ';
            if (!isNamed(before) and before != '.' and !isNamed(after) and !isQuoted(line[0..at])) return true;
        }
    }
    return false;
}

/// Whether what follows `before` on its line is in quotes.
fn isQuoted(before: []const u8) bool {
    var in = false;
    var i: usize = 0;
    while (i < before.len) : (i += 1) switch (before[i]) {
        '\\' => i += 1,
        '"' => in = !in,
        else => {},
    };
    return in;
}

fn isNamed(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The project's `.skry`, as other plugins see it, in `a`.
fn projectSkry(p: *Plugins, a: std.mem.Allocator) error{OutOfMemory}![]const lang.CheckInput {
    const project = &p.host.player.project;
    var out: std.ArrayList(lang.CheckInput) = .empty;
    for (try project.list(a, "", "")) |path| {
        if (!folders.isSkry(path) or folders.isPrivate(path)) continue;
        const source = project.read(a, path) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        try out.append(a, .{ .path = path, .source = source });
    }
    return out.items;
}

/// The project's Skry now, there till it has stopped, to bridge what it provides. On failure, `why` has the reason.
pub fn checkedToBridge(p: *Plugins, a: std.mem.Allocator, why: *[]const u8) PluginSkry.Error!*const PluginSkry.Checked {
    const c = try p.checkedForConsole(a, why);
    p.lock.lock();
    defer p.lock.unlock();
    if (std.mem.findScalar(*PluginSkry.Checked, p.bridged.items, c) != null) {
        c.unref();
        return c;
    }
    p.bridged.append(p.a, c) catch |err| {
        c.unref();
        return err;
    };
    return c;
}

/// Its task, while it's `stopping`.
fn bringDown(p: *Plugins, e: *Entry) void {
    p.takeDown(e);
    p.settle(e, .stopped);
}

fn takeDown(p: *Plugins, e: *Entry) void {
    p.files.endAll(e.id());
    if (e == p.project) p.consoles.endAll();
    const plugin = e.plugin orelse return;
    // Undoes active tweaks while its code still can
    p.host.player.tweaks.release(&plugin.lifetime.things) catch p.print(.err, "out of memory to undo {s}'s tweak changes", .{e.id()});
    plugin.clearScene() catch p.print(.err, "out of memory to undo what was done to {s}'s scene", .{e.id()});
    if (e != p.project) p.print(.debug, "stopping {s}", .{e.id()});
    plugin.stop();
    if (e != p.project) p.print(.debug, "stopped {s}, unloading it", .{e.id()});
    const code: ?usize = if (plugin.code == .library) plugin.code.library.base() else null;
    plugin.unload();
    const stays = if (code) |at| os.Library.containing(@ptrFromInt(at)) != null else false;
    if (e != p.project) p.print(.debug, "unloaded {s}{s}", .{ e.id(), if (stays) ", but its code is still in memory" else "" });
    e.plugin = null;
    if (e != p.project) return;
    for (p.bridged.items) |c| c.unref();
    p.bridged.clearRetainingCapacity();
}

fn settle(p: *Plugins, e: *Entry, state: State) void {
    p.lock.lock();
    defer p.lock.unlock();
    e.state = state;
}

/// Its native code's or .NET's file for this platform.
fn fileOf(m: *const W.Plugin) ?[]const u8 {
    const x64, const x86 = if (m.native.get()) |n| .{ n.x64, n.x86 } else if (m.dotnet.get()) |n| .{ n.x64, n.x86 } else return null;
    return (switch (builtin.cpu.arch) {
        .x86_64 => x64,
        .x86 => x86,
        else => skry.String.empty,
    }).optional();
}

/// Starts it once its dependencies run, or skips it if one can't.
fn advance(p: *Plugins, e: *Entry) bool {
    switch (e.state) {
        .off, .stopped => {
            e.state = .found;
            e.problem = null;
            return true;
        },
        .found => {},
        else => return false,
    }
    if (p.is_out_of_order) return false;
    if (e == p.project and p.coming()) return false;
    // What it supersedes stops first
    for (p.list.items) |o| if (o != e and replaces(e, o) and (o.state == .running or busy(o.state))) return false;
    for (e.needs) |at| switch (p.list.items[at].state) {
        .running => {},
        .skipped, .failed => {
            p.skip(e, "{s} won't start because {s} didn't", .{ e.id(), p.list.items[at].id() });
            return true;
        },
        else => return false,
    };
    if (e.definition.plugin.native.get() != null or e.definition.plugin.dotnet.get() != null) {
        if (fileOf(e.definition.plugin) == null) {
            p.skip(e, "{s} has no code for {s}", .{ e.id(), @tagName(builtin.cpu.arch) });
            return true;
        }
    }
    e.state = .starting;
    e.game = p.host.player.targets.mark(e.definition.games);
    e.on_fibers = p.startsOnFibers(e);
    if (!p.begin(e, bringUp)) p.skip(e, "{s}: out of memory to start it", .{e.id()});
    return true;
}

/// Stops `list[i]` once nothing running depends on it. One still starting gives up.
fn retire(p: *Plugins, i: usize) bool {
    const e = p.list.items[i];
    // Its files can run before it's started, or if it couldn't
    if (e == p.project and p.stopping and (e.state == .found or e.state == .skipped or e.state == .failed)) e.state = .running;
    switch (e.state) {
        .found => {
            e.state = if (p.stopping) .skipped else .off;
            if (!p.stopping and p.isOn(e) and p.isUnneeded(i)) p.print(.info, "{s} is a library no plugin on here needs, so it isn't loaded", .{e.id()});
            return true;
        },
        .stopped => if (!p.stopping) {
            e.state = .off;
            return true;
        } else return false,
        .starting => {
            e.told = true;
            e.task.requestCancel(p.host.fibers);
            return false;
        },
        .running => {},
        else => return false,
    }
    if (e.users > 0) return false;
    if (p.stopping and e != p.project and !p.needsProject(e) and (p.project.state == .running or busy(p.project.state))) return false;
    for (p.list.items[i + 1 ..]) |later| {
        if (std.mem.indexOfScalar(u32, later.needs, @intCast(i)) == null) continue;
        if (later.state == .running or busy(later.state)) return false;
    }
    e.state = .stopping;
    if (p.begin(e, bringDown)) return true;
    // No memory for a task, so it's left running for the next step
    e.state = .running;
    return false;
}

/// Turns it on or off. Turning on a failed or skipped one tries again. False if there's no `id`.
pub fn set(p: *Plugins, id: []const u8, on: bool) bool {
    {
        p.lock.lock();
        defer p.lock.unlock();
        const e = p.named(id) orelse return false;
        if (e == p.project) return false;
        e.off = !on;
        if (on and (e.state == .failed or e.state == .skipped)) e.state = .found;
    }
    p.wake.set();
    return true;
}

/// Their state now, as `Wraith.PluginInfo`s in `a`, without libraries nothing needs.
pub fn infos(p: *Plugins, a: std.mem.Allocator) std.mem.Allocator.Error![]W.PluginInfo {
    p.lock.lock();
    defer p.lock.unlock();
    const plugins = p.list.items;
    var out: std.ArrayList(W.PluginInfo) = try .initCapacity(a, plugins.len);
    for (plugins, 0..) |e, i| {
        if (e == p.project or p.isUnneeded(i)) continue;
        var by: std.ArrayList(skry.String) = .empty;
        for (plugins[i + 1 ..]) |later| {
            if (later != p.project and !later.off and std.mem.indexOfScalar(u32, later.needs, @intCast(i)) != null) try by.append(a, .from(try a.dupe(u8, later.id())));
        }
        out.appendAssumeCapacity(.{
            .id = .from(try a.dupe(u8, e.id())),
            .title = .from(try a.dupe(u8, e.definition.plugin.title.slice())),
            .version = .from(try a.dupe(u8, e.definition.version)),
            .folder = .from(try a.dupe(u8, e.from)),
            .source = e.source,
            .state = e.state,
            .off = e.off,
            .problem = .from(if (e.problem) |why| try a.dupe(u8, why) else try p.misfit(a, e)),
            .neededBy = .from(by.items),
            .replaces = .from(e.replaces),
            .fits = e.definition.games.len == 0 or p.host.player.targets.mark(e.definition.games) != null,
        });
    }
    return out.items;
}

/// The same, as a crash report reads them, in `a`.
pub fn details(p: *Plugins, a: std.mem.Allocator) error{OutOfMemory}![]crash.Plugin {
    p.lock.lock();
    defer p.lock.unlock();
    var out: std.ArrayList(crash.Plugin) = try .initCapacity(a, p.list.items.len);
    for (p.list.items, 0..) |e, i| {
        if (e == p.project or p.isUnneeded(i)) continue;
        out.appendAssumeCapacity(.{
            .id = .of(try a.dupe(u8, e.id())),
            .version = .of(try a.dupe(u8, e.definition.version)),
            .source = .of(switch (e.source) {
                .dev => "from a dev folder",
                .builtin => "built in",
                .installed => if (e.repository) |address| try std.fmt.allocPrint(a, "from {s}", .{address}) else "from a file",
                _ => "unknown",
            }),
            .folder = .of(try a.dupe(u8, e.from)),
            .problem = .of(if (e.problem) |why| try a.dupe(u8, why) else ""),
            .state = @intFromPtr(&e.state),
        });
    }
    return out.items;
}

// For `Sessions`

/// What scripts can be run in now, in `a`.
pub fn languages(p: *Plugins, a: std.mem.Allocator) std.mem.Allocator.Error![]W.ScriptLanguage {
    p.lock.lock();
    defer p.lock.unlock();
    var out: std.ArrayList(W.ScriptLanguage) = .empty;
    for (p.list.items) |e| for (e.definition.plugin.runs.slice()) |x| {
        if (e.state != .running or !isScripts(x)) continue;
        try out.append(a, .{ .id = .from(try a.dupe(u8, x.slice())), .title = .from(try a.dupe(u8, p.titleIn(x.slice()))) });
    };
    return out.items;
}

/// False for languages whose plugins are compiled.
fn isScripts(language: skry.String) bool {
    return !std.mem.eql(u8, language.slice(), folders.dotnet);
}

/// What `language` is called, in `a`.
pub fn titleOf(p: *Plugins, a: std.mem.Allocator, language: []const u8) error{OutOfMemory}![]const u8 {
    p.lock.lock();
    defer p.lock.unlock();
    return a.dupe(u8, p.titleIn(language));
}

/// What runs one script language is called by it.
fn titleIn(p: *const Plugins, language: []const u8) []const u8 {
    const runner = p.list.items[p.runnerOf(language) orelse return language].definition.plugin;
    var n: usize = 0;
    for (runner.runs.slice()) |x| n += @intFromBool(isScripts(x));
    return if (n == 1) runner.title.slice() else language;
}

/// Every started script, plugins first, then consoles, in `a`.
pub fn listScripts(p: *Plugins, a: std.mem.Allocator) std.mem.Allocator.Error![]W.ScriptInfo {
    var out: std.ArrayList(W.ScriptInfo) = .empty;
    {
        p.lock.lock();
        defer p.lock.unlock();
        for ([_]bool{ true, false }) |of_plugins| for (p.scripts.items) |s| {
            if (s.about.kind == .console or of_plugins == std.mem.eql(u8, s.about.plugin, p.project.id())) continue;
            try out.append(a, .{
                .id = .from(try a.dupe(u8, s.about.id)),
                .title = .from(try a.dupe(u8, s.about.title)),
                .language = .from(try a.dupe(u8, s.about.language)),
                .console = false,
                .path = if (of_plugins) .empty else .from(try a.dupe(u8, s.about.kind.file.file.place.path)),
                .state = .running,
                .running = s.sessions.running.load(.monotonic),
            });
        };
    }
    try p.consoles.list(a, &out);
    return out.items;
}

/// The script called `id`, unless it's a plugin's. False with none.
pub fn endScript(p: *Plugins, id: []const u8) bool {
    if (p.consoles.endNamed(id)) return true;
    var buffer: std.heap.ArenaAllocator = .init(p.host.a);
    defer buffer.deinit();
    const path = blk: {
        p.lock.lock();
        defer p.lock.unlock();
        const s = p.scriptNamed(id) orelse return false;
        if (s.about.kind == .console or !std.mem.eql(u8, s.about.plugin, p.project.id())) return false;
        break :blk buffer.allocator().dupe(u8, s.about.kind.file.file.place.path) catch return false;
    };
    p.files.stop(path);
    return true;
}

pub fn interruptScript(p: *Plugins, id: []const u8) void {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.scriptNamed(id)) |s| s.sessions.interrupt();
}

/// Under the lock.
fn scriptNamed(p: *const Plugins, id: []const u8) ?*Script {
    for (p.scripts.items) |s| if (std.mem.eql(u8, s.about.id, id)) return s;
    return null;
}

/// Puts `s` on the script called `id`. False if it isn't running.
pub fn attach(p: *Plugins, s: *Session, id: []const u8) std.mem.Allocator.Error!bool {
    try s.named(id);
    if (p.consoles.attach(s, id)) |joined| return joined;
    p.lock.lock();
    defer p.lock.unlock();
    return s.join(p.scriptNamed(id) orelse return false);
}

/// A console in `language` for `s`. False if nothing runs that.
pub fn openConsole(p: *Plugins, s: *Session, language: []const u8) std.mem.Allocator.Error!bool {
    return p.consoles.open(s, language);
}

// For `Script`, files and consoles

pub fn addScript(p: *Plugins, s: *Script) error{OutOfMemory}!void {
    p.lock.lock();
    defer p.lock.unlock();
    try p.scripts.append(p.a, s);
}

pub fn removeScript(p: *Plugins, s: *Script) void {
    p.lock.lock();
    defer p.lock.unlock();
    _ = p.scripts.orderedRemove(std.mem.findScalar(*Script, p.scripts.items, s) orelse return);
}

/// The plugin that runs a language, for someone who needs it.
pub const Use = union(enum) {
    /// Nothing here does, or will.
    none,

    /// Not started yet. Files and consoles are woken when it has.
    coming,

    /// Stays loaded until `letGo`.
    ready: *Entry,
};

pub fn useRunner(p: *Plugins, language: []const u8) Use {
    p.lock.lock();
    defer p.lock.unlock();
    const at = p.runnerOf(language) orelse return .none;
    const e = p.list.items[at];
    if (!p.wanted(at) or p.needsProject(e)) return .none;
    switch (e.state) {
        .running => {},
        .skipped, .failed, .failing => return .none,
        else => return .coming,
    }
    e.users += 1;
    return .{ .ready = e };
}

/// The next running plugin from `at` on that the project can use, loaded until `letGo`.
pub fn useNext(p: *Plugins, at: *usize) ?*Entry {
    p.lock.lock();
    defer p.lock.unlock();
    while (at.* < p.list.items.len) {
        const i = at.*;
        at.* += 1;
        const e = p.list.items[i];
        if (e == p.project or p.needsProject(e) or e.state != .running or e.plugin == null or !p.wanted(i)) continue;
        e.users += 1;
        return e;
    }
    return null;
}

pub fn letGo(p: *Plugins, e: *Entry) void {
    {
        p.lock.lock();
        defer p.lock.unlock();
        e.users -= 1;
    }
    p.wake.set();
}

/// Whether `used` is stopping, so the files and consoles using it have to end.
pub fn isLeaving(p: *Plugins, used: *const Entry, id: ?[]const u8) bool {
    p.lock.lock();
    defer p.lock.unlock();
    const at: u32 = @intCast(std.mem.findScalar(*Entry, p.list.items, @constCast(used)).?);
    if (p.wanted(at)) return false;
    const of = p.named(id orelse return true).?;
    return !p.stopping and std.mem.findScalar(u32, of.needs, at) == null;
}

/// What a console sees, with a reference. On failure, `why` has the reason.
pub fn checkedForConsole(p: *Plugins, a: std.mem.Allocator, why: *[]const u8) PluginSkry.Error!*PluginSkry.Checked {
    const sources = try p.readSkry(p.project.id(), a, why);
    defer sources.unref();
    const c = try sources.check(null);
    if (c.seen() != null) return c;
    defer c.unref();
    why.* = try c.why(a);
    return error.Failed;
}

/// `Wraith.Plugins`, served to plugins and over the link.
pub const Control = struct {
    plugins: *Plugins,

    pub fn list(c: *Control) wraith.Skry.Promise(skry.Slice(W.PluginInfo)) {
        return jobs.now(c.plugins.runtime, skry.Slice(W.PluginInfo), c.plugins, struct {
            fn work(of: *Plugins, a: std.mem.Allocator) !skry.Slice(W.PluginInfo) {
                return .from(try of.infos(a));
            }
        }.work);
    }

    pub fn set(c: *Control, id: []const u8, on: bool) wraith.Skry.Promise(W.PluginError) {
        return .ready(c.plugins.runtime, if (c.plugins.set(id, on)) {} else error.NotFound);
    }

    /// `Provided` handles these for each plugin, as they involve two.
    pub fn provide(_: *Control, _: wraith.Skry.TypeId, _: wraith.Skry.Any) wraith.Skry.Owned {
        return .none;
    }

    pub fn get(_: *Control, _: wraith.Skry.TypeId) wraith.Skry.Any {
        return .none;
    }

    pub fn locate(_: *Control, _: []const u8, _: W.DeclFinder) wraith.Skry.Owned {
        return .none;
    }

    pub fn providers(c: *Control, T: wraith.Skry.TypeId) skry.ConstSlice(W.Provider) {
        return c.plugins.host.display.providers.answer(T.name.slice());
    }

    pub fn provided(c: *Control) skry.ConstSlice(W.Provider) {
        return c.plugins.host.display.providers.answer(null);
    }

    pub fn writePackage(c: *Control, path: []const u8, these: []const W.FileData) wraith.Skry.Promise(W.PackageError) {
        return .ready(c.plugins.runtime, Packages.write(c.plugins, path, these));
    }

    pub fn readPackage(c: *Control, path: []const u8) wraith.Skry.Promise(Packages.Result) {
        return Packages.startRead(c.plugins, path);
    }

    pub const Listed = skry.Result(W.CatalogError, skry.Slice(W.PluginListing));
    pub const Changed = skry.Result(W.CatalogError, skry.Slice(W.PluginChange));
    pub const Games = skry.Result(W.CatalogError, skry.Slice(W.PluginGame));

    // The catalog's, through the daemon

    pub fn available(c: *Control) wraith.Skry.Promise(Listed) {
        const d = c.daemon() orelse return c.noDaemon(Listed);
        return d.available();
    }

    pub fn games(c: *Control) wraith.Skry.Promise(Games) {
        const d = c.daemon() orelse return c.noDaemon(Games);
        return d.games();
    }

    pub fn updateGameIds(c: *Control, of: []const W.PluginGame) wraith.Skry.Promise(Games) {
        const d = c.daemon() orelse return c.noDaemon(Games);
        return d.updateGameIds(of);
    }

    pub fn install(c: *Control, id: []const u8) wraith.Skry.Promise(Changed) {
        const d = c.daemon() orelse return c.noDaemon(Changed);
        return d.install(id);
    }

    pub fn installPackage(c: *Control, path: []const u8) wraith.Skry.Promise(Changed) {
        const d = c.daemon() orelse return c.noDaemon(Changed);
        return d.installPackage(path);
    }

    pub fn installNeeded(c: *Control, depends: []const W.Dependency) wraith.Skry.Promise(Changed) {
        const d = c.daemon() orelse return c.noDaemon(Changed);
        return d.installNeeded(depends);
    }

    pub fn update(c: *Control, id: ?[]const u8) wraith.Skry.Promise(Changed) {
        const d = c.daemon() orelse return c.noDaemon(Changed);
        return d.update(id);
    }

    pub fn uninstall(c: *Control, id: []const u8) wraith.Skry.Promise(Changed) {
        const d = c.daemon() orelse return c.noDaemon(Changed);
        return d.uninstall(id);
    }

    /// The daemon gives the game its plugins again, with these to start again.
    pub fn reload(c: *Control, id: ?[]const u8) wraith.Skry.Promise(W.PluginError) {
        const d = c.daemon() orelse return c.noDaemon(W.PluginError);
        return d.reloadPlugins(id);
    }

    fn daemon(c: *Control) ?*const Link.Daemon {
        const d = c.plugins.host.daemon orelse return null;
        return if (d.table == null) null else d;
    }

    /// What's being done to plugins, which never changes without the daemon.
    pub fn work(c: *Control) wraith.Skry.Promise(W.PluginWork) {
        const d = c.daemon() orelse return .failed(c.plugins.runtime, error.gone);
        return d.pluginWork();
    }

    /// The daemon hears of this game's list changing too, so it tells of it with the rest.
    pub fn changes(c: *Control, from: u64) wraith.Skry.Promise(W.PluginsChanged) {
        const d = c.daemon() orelse return .failed(c.plugins.runtime, error.gone);
        return d.pluginChanges(from);
    }

    fn noDaemon(c: *Control, comptime R: type) wraith.Skry.Promise(R) {
        const r = c.plugins.runtime;
        return .ready(r, rt.explain(r, error.Failed, "Wraith's daemon can't be reached", .{}));
    }
};

/// A start that won't happen, and why.
fn skip(p: *Plugins, e: *Entry, comptime fmt: []const u8, args: anytype) void {
    p.note(e, fmt, args);
    e.state = .skipped;
}

/// Logs why, and keeps it with the plugin.
fn note(p: *Plugins, e: *Entry, comptime fmt: []const u8, args: anytype) void {
    e.problem = std.fmt.allocPrint(e.arena.allocator(), fmt, args) catch null;
    p.print(.err, fmt, args);
}

fn print(p: *Plugins, level: W.Level, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(p.a, fmt, args) catch return;
    defer p.a.free(message);
    p.host.log.write(level, scope, message);
}

const tests = struct {
    test "a library is used where it's named whole" {
        for ([_]struct { bool, []const u8 }{
            .{ true, "use Unity;" },
            .{ true, "local x = Unity.find()" },
            .{ false, "use UnityMore;" },
            .{ false, "    // use Unity;\n-- Unity\nMyUnity" },
            .{ false, "Other.Unity" },
            .{ false, "[Tweak(\"With Unity on\")]" },
            .{ true, "say(\"a \\\" b\", Unity.x)" },
        }) |x| try std.testing.expectEqual(x[0], names(x[1], "Unity"));
    }
};

test {
    _ = tests;
    _ = @import("tests_plugins.zig");
    _ = @import("tests_scripts.zig");
    _ = @import("tests_sessions.zig");
    _ = @import("tests_script_files.zig");
    _ = @import("tests_cameras.zig");
    _ = @import("tests_scene.zig");
    _ = @import("tests_tweaks.zig");
    _ = @import("ui/tests_docked.zig");
    _ = @import("ui/Picker.zig");
    _ = @import("ui/Viewports.zig");
    _ = @import("tests_managed.zig");
}
