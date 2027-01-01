//! A running file. Each namespace is a block, started from the top and stopped in reverse. Tweaks' start when wanted.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const mem = @import("host_mem");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const Bell = @import("Bell.zig");
const Block = @import("Block.zig");
const Plugin = @import("Plugin.zig");
const Script = @import("Script.zig");
const ScriptFiles = @import("ScriptFiles.zig");
const Things = @import("Things.zig");
const Names = @import("game/Names.zig");
const Patches = @import("Patches.zig");
const Checked = @import("PluginSkry.zig").Checked;
const plugins = @import("shared_plugins");
const Attachment = @import("tweaks/Attachment.zig");
const Definition = @import("tweaks/Definition.zig");
const Tweaks = @import("tweaks/Tweaks.zig");
const W = wraith.Wraith;
const atomic = os.atomic;
const Allocator = std.mem.Allocator;
const Unit = lang.Unit;

const ScriptFile = @This();

const gpa = usage.heap.named("scripts");

files: *ScriptFiles,

/// Its tweaks' ids start with this.
key: []const u8,

place: Place,
task: Fibers.Group = .{},

/// Rung as anything it waits for may have happened.
bell: Bell,

// Under `files`' lock

/// Runs again once it has stopped.
again: bool = false,

/// Its tweaks may have changed since the last check.
woken: bool = false,

told: bool = false,

/// Runs code outside its tweaks and groups, even if no file uses it.
is_on: bool = false,

/// It's to stop for good, with its plugin.
closing: bool = false,

/// The path of a file it uses that failed, so this one does too.
broken: []const u8 = "",

/// Set while its statics exist.
running: ?*Running = null,

/// Counted over all files.
order: u64 = 0,

busy: bool = false,

/// For a family of games, so it restarts when the chosen game changes.
in_family: bool = false,

state: W.ScriptFileState = .starting,
problems: []const Problem = &.{},

/// What `problems` and `broken` are in.
said: std.heap.ArenaAllocator = .init(gpa),

pub const Place = struct {
    plugin: []const u8 = project,
    path: []const u8,

    /// Every plugin's id has a dot.
    pub const project = "project";

    /// A project path, or a plugin's id and path, like `example.tools:items.wrs`.
    pub fn of(key: []const u8) Place {
        const at = std.mem.findScalar(u8, key, ':') orelse return .{ .path = key };
        return .{ .plugin = key[0..at], .path = key[at + 1 ..] };
    }

    pub fn keyIn(x: Place, a: Allocator) error{OutOfMemory}![]const u8 {
        return if (x.isProject()) a.dupe(u8, x.path) else std.mem.concat(a, u8, &.{ x.plugin, ":", x.path });
    }

    pub fn isProject(x: Place) bool {
        return std.mem.eql(u8, x.plugin, project);
    }
};

pub const Problem = struct {
    /// Empty for this one.
    file: []const u8 = "",

    line: u32 = 0,
    column: u32 = 0,
    message: []const u8,

    /// The broken tweak's or group's id.
    of: []const u8 = "",

    /// For the log, after `message`, like the call stack.
    rest: []const u8 = "",
};

pub fn create(files: *ScriptFiles, key: []const u8) error{OutOfMemory}!*ScriptFile {
    const f = try gpa.create(ScriptFile);
    errdefer gpa.destroy(f);
    const copy = try gpa.dupe(u8, key);
    f.* = .{ .files = files, .key = copy, .place = .of(copy), .bell = .{ .fibers = files.plugins.host.fibers } };
    return f;
}

/// All in one language.
pub fn isPlain(f: *const ScriptFile) bool {
    return !plugins.isSkry(f.place.path);
}

pub fn scope(f: *const ScriptFile) []const u8 {
    return if (f.place.isProject()) f.place.path else f.place.plugin;
}

/// Once its task's done.
pub fn destroy(f: *ScriptFile) void {
    f.task.wait(f.bell.fibers);
    f.said.deinit();
    gpa.free(f.key);
    gpa.destroy(f);
}

pub fn ring(f: *ScriptFile) void {
    f.bell.ring();
}

fn isTold(f: *ScriptFile) bool {
    f.files.lock.lock();
    defer f.files.lock.unlock();
    return f.told;
}

fn isOn(f: *ScriptFile) bool {
    f.files.lock.lock();
    defer f.files.lock.unlock();
    return f.is_on;
}

/// It was asked to stop, or a file it uses failed.
fn isEnding(f: *ScriptFile) bool {
    f.files.lock.lock();
    defer f.files.lock.unlock();
    return f.told or f.broken.len > 0;
}

/// As a task, each time it's asked to.
pub fn run(f: *ScriptFile) void {
    while (f.files.next(f)) {
        var r: Running = .{ .file = f, .arena = .init(gpa), .scratch = .init(gpa) };
        defer r.end();
        r.go() catch |err| {
            if (err == error.OutOfMemory) f.say(.{ .message = "out of memory" });
            if (!f.isTold()) r.tweaks().failed(f.key, null, if (err == error.OutOfMemory) "out of memory" else r.why);
        };
    }
    f.files.plugins.wake.set();
}

fn say(f: *ScriptFile, problem: Problem) void {
    const p = f.files.plugins;
    const file = if (problem.file.len > 0) problem.file else f.place.path;
    if (problem.column > 0)
        p.host.log.print(.err, f.scope(), "{s}:{d}:{d}: {s}{s}", .{ file, problem.line, problem.column, problem.message, problem.rest })
    else if (problem.line > 0)
        p.host.log.print(.err, f.scope(), "{s}:{d}: {s}{s}", .{ file, problem.line, problem.message, problem.rest })
    else
        p.host.log.print(.err, f.scope(), "{s}: {s}{s}", .{ file, problem.message, problem.rest });
    f.files.lock.lock();
    defer f.files.lock.unlock();
    f.add(problem) catch {};
    f.files.moved();
}

fn add(f: *ScriptFile, problem: Problem) error{OutOfMemory}!void {
    const a = f.said.allocator();
    const more = try a.alloc(Problem, f.problems.len + 1);
    @memcpy(more[0..f.problems.len], f.problems);
    more[f.problems.len] = problem;
    const last = &more[f.problems.len];
    last.file = try a.dupe(u8, if (problem.file.len > 0) problem.file else f.place.path);
    last.message = try a.dupe(u8, problem.message);
    last.of = try a.dupe(u8, problem.of);
    last.rest = "";
    f.problems = more;
}

/// Forgets the tweak's problems, as it's tried again.
fn forget(f: *ScriptFile, id: []const u8) void {
    f.files.lock.lock();
    defer f.files.lock.unlock();
    for (f.problems) |p| {
        if (std.mem.eql(u8, p.of, id)) break;
    } else return;
    const left = f.said.allocator().alloc(Problem, f.problems.len) catch return;
    var n: usize = 0;
    for (f.problems) |p| if (!std.mem.eql(u8, p.of, id)) {
        left[n] = p;
        n += 1;
    }
    f.problems = left[0..n];
    f.files.moved();
}

pub const Running = struct {
    file: *ScriptFile,
    arena: std.heap.ArenaAllocator,

    scratch: std.heap.ArenaAllocator,

    /// As it started, with everything it sees.
    skry: ?*Checked = null,
    checked: Checked.Seen = undefined,

    /// Only active tweaks run.
    defined: Definition = .{ .entries = &.{}, .parts = &.{}, .mistakes = &.{} },

    /// Code runs with every tweak off.
    has_shared: bool = false,

    in: []bool = &.{},

    /// `Tweaks.hashOf` each entry's values, as its code last heard.
    heard: []u64 = &.{},

    live: Tweaks.Live = undefined,

    languages: []const []const u8 = &.{},

    /// One per language, shared by its blocks and its console.
    scripts: std.ArrayList(*Script) = .empty,

    statics: std.hash_map.String(usize) = .empty,

    /// Owns its statics' names.
    named: Names.Owner = .{ .id = "" },

    /// Its statics, if its asm has to reach them.
    placed: []mem.Placement = &.{},

    /// Some code never ended, so what that uses stays.
    is_stuck: bool = false,

    /// No more files can use it. Under the files' lock.
    is_ending: bool = false,

    has_run: bool = false,

    /// Guards `others`, `blocks` and their code, read by other threads.
    lock: os.sync.Mutex = .{},

    /// In start order.
    blocks: std.ArrayList(*Block) = .empty,

    /// Addresses of statics in other files, by name. They stay while this runs.
    others: std.hash_map.String(usize) = .empty,

    /// In start order, after their tweak's blocks.
    told: std.ArrayList(Told) = .empty,

    why: []const u8 = "",

    /// With a reference, and `Tweaks.hashOf` its last values.
    const Told = struct { attachment: *Attachment, entry: u32, values: u64 };

    const Error = error{ OutOfMemory, Failed };
    const Looked = enum { moved, settled, over };

    fn go(r: *Running) Error!void {
        const f = r.file;
        try r.check();
        if (!r.isWanted()) return;
        try r.makeStatics();
        r.setRunning(r);
        try r.findLanguages();
        if (!r.isTweaks()) for (r.languages) |l| if (!Patches.runs(l)) try r.open(l);
        while (true) {
            const seen = f.bell.seen();
            if (!f.files.look(f)) return;
            if (try r.broken()) |path| return r.fail("{s}, which it uses, failed", .{path});
            for (r.scripts.items) |s| if (f.files.plugins.isLeaving(s.runner, f.place.plugin)) return r.fail("its {s} stopped with the plugin that runs it", .{s.about.language});
            if (r.leaving()) |id| return r.fail("{s}, which it uses, stopped", .{id});
            switch (try r.settle()) {
                .moved => continue,
                .over => if (r.leaves()) return else continue,
                .settled => {},
            }
            f.files.set(f, .running);
            f.bell.wait(seen, null);
        }
    }

    /// A plugin its code uses that's stopping.
    fn leaving(r: *Running) ?[]const u8 {
        for (r.scripts.items) |s| if (s.lifetime.provided.leaving()) |id| return id;
        for (r.blocks.items) |b| if (b.lifetime.provided.leaving()) |id| return id;
        return null;
    }

    /// On its own, for its tweaks or for another file.
    fn isWanted(r: *Running) bool {
        const f = r.file;
        const any = r.isTweaks() and r.tweaks().anyWanted(f.key);
        f.files.lock.lock();
        defer f.files.lock.unlock();
        return any or (f.is_on and r.has_shared) or f.files.uses.isUsed(f);
    }

    fn setRunning(r: *Running, to: ?*Running) void {
        const f = r.file;
        f.files.lock.lock();
        defer f.files.lock.unlock();
        f.running = to;
        f.files.moved();
    }

    fn broken(r: *Running) error{OutOfMemory}!?[]const u8 {
        const f = r.file;
        f.files.lock.lock();
        defer f.files.lock.unlock();
        return if (f.broken.len > 0) try r.arena.allocator().dupe(u8, f.broken) else null;
    }

    /// It's over, unless another file uses it by now.
    fn leaves(r: *Running) bool {
        const f = r.file;
        f.files.lock.lock();
        defer f.files.lock.unlock();
        if (f.files.uses.isUsed(f)) return false;
        r.is_ending = true;
        return true;
    }

    fn tweaks(r: *const Running) *Tweaks {
        return &r.file.files.plugins.host.player.tweaks;
    }

    fn isTweaks(r: *const Running) bool {
        return r.defined.entries.len > 0;
    }

    fn fail(r: *Running, comptime fmt: []const u8, args: anytype) Error {
        r.why = try std.fmt.allocPrint(r.arena.allocator(), fmt, args);
        r.file.say(.{ .message = r.why });
        return error.Failed;
    }

    /// With a reference. Null if it has errors, listed in `problems`.
    fn read(r: *Running, a: Allocator, problems: *std.ArrayList(Problem)) error{OutOfMemory}!?*Checked {
        const f = r.file;
        var why: []const u8 = "";
        const sources = f.files.plugins.readSkry(f.place.plugin, a, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try problems.append(a, .{ .message = why });
            return null;
        };
        defer sources.unref();
        const named = if (f.isPlain()) null else sources.named(f.place.path) orelse {
            try problems.append(a, .{ .message = if (f.place.isProject()) "it isn't in the project" else "it isn't in its plugin's folder" });
            return null;
        };
        const c = try sources.check(named);
        var taken = false;
        defer if (!taken) c.unref();
        if (c.unit) |*u| f.files.setFamily(f, u.targets.len > 0);
        for (c.problems) |p| {
            if (c.unit != null and !c.isAbout(p) and (named != null or f.place.isProject())) continue;
            try problems.append(a, .{ .file = try a.dupe(u8, p.file), .line = p.line, .column = p.column, .message = try a.dupe(u8, p.message) });
        }
        if (problems.items.len == 0 and c.seen() == null) try problems.append(a, .{ .message = try c.why(a) });
        if (problems.items.len > 0) return null;
        taken = true;
        return c;
    }

    fn check(r: *Running) Error!void {
        const a = r.arena.allocator();
        var problems: std.ArrayList(Problem) = .empty;
        const now = try r.read(a, &problems) orelse {
            if (!r.file.isTold()) for (problems.items) |problem| r.file.say(problem);
            r.why = try mistakeIn(a, problems.items[0]);
            return error.Failed;
        };
        r.skry = now;
        r.checked = now.seen().?;
        r.defined = now.defined;
        r.in = try a.alloc(bool, r.defined.entries.len);
        @memset(r.in, false);
        r.heard = try a.alloc(u64, r.defined.entries.len);
        r.has_shared = !r.isTweaks() or r.hasShared();
    }

    /// Any code block or hook is outside its tweaks and groups.
    fn hasShared(r: *const Running) bool {
        const u = r.checked.unit;
        const variant = r.checked.variant;
        for (u.namespaces, r.defined.parts) |*n, entry| {
            if (entry != null or !r.isOwn(n.source.file)) continue;
            for (n.code) |code| if (code.only.contains(variant)) return true;
            for (n.decls) |d| {
                const x = u.decl(d);
                if (x.kind != .function or x.kind.function.found == .made) continue;
                if (x.kind.function.code) |code| if (code.only.contains(variant)) return true;
            }
        }
        return false;
    }

    /// Unchanged since it ran. If not, everything restarts, or `why` says what's wrong.
    fn isCurrent(r: *Running, a: Allocator, why: *[]const u8) error{OutOfMemory}!bool {
        var problems: std.ArrayList(Problem) = .empty;
        const now = try r.read(a, &problems) orelse {
            why.* = try mistakeIn(a, problems.items[0]);
            return false;
        };
        defer now.unref();
        if (now.hash == r.skry.?.hash) return true;
        r.file.files.renew(r.file);
        return false;
    }

    /// Not a file it sees.
    fn isOwn(r: *const Running, file: u32) bool {
        return r.skry.?.file() == file;
    }

    fn isMade(r: *const Running, d: *const Unit.Decl) bool {
        return r.isOwn(d.source.file) and d.kind == .static and d.kind.static.found == .made and d.only.contains(r.checked.variant);
    }

    fn makeStatics(r: *Running) Error!void {
        const a = r.arena.allocator();
        const u = r.checked.unit;
        const near = for (u.decls) |*d| {
            if (r.isMade(d)) break try r.asmAt();
        } else null;
        if (near) |at| try r.placeStatics(at);
        var next: usize = 0;
        for (u.decls) |*d| {
            if (!r.isMade(d)) continue;
            const t = d.kind.static.type;
            const x = if (near != null) blk: {
                const p = r.placed[next];
                next += 1;
                // A cave had padding in it
                @memset(p.data, 0);
                break :blk dyn.Value.at(u, r.checked.variant, t, p.data.ptr);
            } else try dyn.fill.make(a, u, r.checked.variant, t);
            if (d.kind.static.default) |v| dyn.fill.fill(a, x, v) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else r.fail("{s} can't start with its initial value: {t}", .{ d.name, err });
            try r.statics.put(a, d.name, @intFromPtr(x.ptr));
            try r.names().put(&r.named, d.name, try std.fmt.allocPrint(a, "0x{x}", .{@intFromPtr(x.ptr)}));
        }
        var values: std.ArrayList(Tweaks.Live.Value) = .empty;
        for (r.defined.entries) |*e| for (e.values) |*v| if (v.static) |s| {
            try values.append(a, .{ .id = e.id, .field = &v.field, .at = .at(u, r.checked.variant, v.type, @ptrFromInt(r.statics.get(u.decl(s).name).?)) });
        }
        r.live = .{ .a = a, .values = values.items };
        if (r.isTweaks()) try r.tweaks().attach(r.file.key, r.live);
    }

    /// Together, so asm placed near one reaches them all.
    fn placeStatics(r: *Running, near: usize) Error!void {
        const a = r.arena.allocator();
        const u = r.checked.unit;
        var parts: std.ArrayList(mem.Placement.Part) = .empty;
        for (u.decls) |*d| {
            if (!r.isMade(d)) continue;
            const size: usize = @intCast(u.mem(d.kind.static.type, r.checked.variant).size);
            try parts.append(a, .{ .len = @max(size, 1) });
        }
        const out = try a.alloc(mem.Placement, parts.items.len);
        mem.Placement.placeGroup(.{ .parts = parts.items, .near = near, .owner = r.file.place.plugin }, out) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("its statics can't have their {d} bytes: {t}", .{ mem.Placement.groupSize(parts.items), err }),
        };
        r.placed = out;
    }

    fn names(r: *Running) *Names {
        return r.file.files.plugins.host.names;
    }

    /// Near its asm: the first place found, or the game's exe.
    fn asmAt(r: *Running) error{OutOfMemory}!?usize {
        const u = r.checked.unit;
        var any = false;
        const found = try r.foundStatics();
        for (u.namespaces) |*n| if (r.isOwn(n.source.file)) for (n.code) |code| {
            if (!std.mem.eql(u8, code.language, "asm") or !code.only.contains(r.checked.variant)) continue;
            any = true;
            const where = u.attribute(code.attributes, "Wraith.Patch") orelse u.attribute(code.attributes, "Wraith.Inject") orelse continue;
            return try r.find(where, found) orelse continue;
        }
        return if (any) os.module.mainBase() else null;
    }

    fn foundStatics(r: *Running) error{OutOfMemory}![]const W.AddressName {
        const u = r.checked.unit;
        var list: std.ArrayList(W.AddressName) = .empty;
        for (u.decls) |*d| {
            if (!r.isOwn(d.source.file) or d.kind != .static or d.kind.static.found != .located or !d.only.contains(r.checked.variant)) continue;
            const said = &d.attributes[d.kind.static.found.located];
            if (!std.mem.eql(u8, u.decl(said.decl).name, "Wraith.At")) continue;
            const at = try r.find(said, list.items) orelse continue;
            const name = d.name[if (std.mem.findScalarLast(u8, d.name, '.')) |i| i + 1 else 0..];
            try list.append(r.arena.allocator(), .{ .name = .from(name), .address = at });
        }
        return list.items;
    }

    fn find(r: *Running, where: *const Unit.Attribute, first: []const W.AddressName) error{OutOfMemory}!?usize {
        const text = switch (where.arg(0, r.checked.variant) orelse return null) {
            .string => |s| s,
            else => return null,
        };
        var problem: Names.Problem = .init(r.arena.allocator());
        return r.names().eval(&.{ .id = r.file.scope() }, text, first, &problem) catch null;
    }

    fn findLanguages(r: *Running) Error!void {
        var list: std.ArrayList([]const u8) = .empty;
        if (r.file.isPlain()) try list.append(r.arena.allocator(), plugins.languageOf(r.file.place.path));
        for (r.checked.unit.namespaces) |n| if (r.isOwn(n.source.file)) {
            for (n.code) |code| try r.addLanguage(&list, code);
            for (n.decls) |d| {
                const x = r.checked.unit.decl(d);
                if (x.kind == .function) if (x.kind.function.code) |code| try r.addLanguage(&list, code);
            }
        }
        if (list.items.len == 0 and !r.isTweaks() and r.file.isOn()) return r.fail("no code to run. Add some, like code js {{ ... }}", .{});
        r.languages = list.items;
    }

    fn addLanguage(r: *Running, list: *std.ArrayList([]const u8), code: Unit.Code) error{OutOfMemory}!void {
        if (!code.only.contains(r.checked.variant)) return;
        for (list.items) |n| if (std.mem.eql(u8, n, code.language)) return;
        try list.append(r.arena.allocator(), code.language);
    }

    pub fn scriptIn(r: *const Running, language: []const u8) ?*Script {
        for (r.scripts.items) |s| if (std.mem.eql(u8, s.about.language, language)) return s;
        return null;
    }

    /// If it isn't open. Waits for the language's plugin to start.
    fn open(r: *Running, language: []const u8) Error!void {
        if (r.scriptIn(language) != null) return;
        const f = r.file;
        const a = r.arena.allocator();
        const all = f.files.plugins;
        var title: []const u8 = f.key;
        const id = if (r.languages.len > 1)
            try std.fmt.allocPrint(a, "{s} ({s})", .{ f.key, language })
        else if (try all.titleOfOnlyCode(a, f.place)) |of| blk: {
            title = of;
            break :blk f.place.plugin;
        } else f.key;
        if (r.languages.len > 1) title = id;
        try r.scripts.ensureUnusedCapacity(a, 1);
        const runner = while (true) {
            const seen = f.bell.seen();
            if (f.isEnding()) return error.Failed;
            switch (all.useRunner(language)) {
                .none => return r.fail("no plugin here runs {s}", .{language}),
                .coming => f.bell.wait(seen, null),
                .ready => |e| break e,
            }
        };
        const s = Script.open(all, runner, r.skry.?, .{
            .id = id,
            .title = title,
            .language = language,
            .scope = if (f.place.isProject()) id else f.place.plugin,
            .plugin = f.place.plugin,
            .kind = .{ .file = r },
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else r.fail("its {s} didn't start. Check the log", .{language});
        r.scripts.appendAssumeCapacity(s);
    }

    /// It's gone, or outlives this.
    pub fn forgetScript(r: *Running, s: *Script) void {
        _ = r.scripts.orderedRemove(std.mem.findScalar(*Script, r.scripts.items, s).?);
    }

    /// One change towards what should run.
    fn settle(r: *Running) Error!Looked {
        _ = r.scratch.reset(.retain_capacity);
        const a = r.scratch.allocator();
        const entries = r.defined.entries;
        const path = r.file.key;
        const wanted = try a.alloc(bool, entries.len);
        const any = r.look(wanted);

        if (try r.tellOff(wanted)) return .moved;
        var i = r.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = r.blocks.items[i];
            if (if (r.entryOf(b.part)) |e| wanted[e] else any) continue;
            r.endBlock(b);
            return .moved;
        }
        if (!any) return .over;

        // Once for all of them, as it reads every library
        const any_new = for (wanted, r.in) |now, was| {
            if (now and !was) break true;
        } else false;
        var why: []const u8 = "";
        if (any_new and !try r.isCurrent(a, &why)) {
            if (why.len > 0) for (entries, wanted, r.in) |e, now, was| if (now and !was) r.tweaks().failed(path, e.id, why);
            return .moved;
        }
        for (entries, wanted, r.in, r.heard) |e, now, *was, *heard| {
            if (now and !was.*) {
                try r.tweaks().restart(r.live, e.id);
                heard.* = try r.tweaks().hashOf(a, e.id);
                r.file.forget(e.id);
            }
            was.* = now;
        }
        if (r.file.isPlain()) {
            if (r.blocks.items.len == 0) {
                try r.begin(0, r.languages);
                return .moved;
            }
        } else if (try r.nextPart(wanted, any)) |next| {
            try r.begin(next.part, next.languages);
            return .moved;
        }
        if (!r.isTweaks()) return r.settled();
        if (try r.tellOn(wanted) or try r.finishOnce(wanted) or try r.tellChanged(wanted)) return .moved;
        r.tweaks().setUp(path, entries, wanted);
        return r.settled();
    }

    const Next = struct { part: u32, languages: []const []const u8 };

    /// Shared code first, then tweaks in turn, each after its groups.
    fn nextPart(r: *Running, wanted: []const bool, any: bool) error{OutOfMemory}!?Next {
        const turns: []const u32 = if (r.isTweaks()) try r.tweaks().turnsOf(r.scratch.allocator(), &r.defined) else &.{};
        var best: ?Next = null;
        var best_turn: u32 = 0;
        for (r.checked.unit.namespaces, 0..) |*n, i| {
            const part: u32 = @intCast(i);
            if (!r.isOwn(n.source.file) or r.hasBegun(part)) continue;
            const entry = r.defined.parts[i];
            if (if (entry) |e| !wanted[e] else !any) continue;
            const turn = if (entry) |e| turns[e] + 1 else 0;
            if (best != null and turn >= best_turn) continue;
            const languages = try r.languagesOf(n);
            if (languages.len == 0) continue;
            best = .{ .part = part, .languages = languages };
            best_turn = turn;
        }
        return best;
    }

    /// Fills `wanted`. Returns whether the shared code should run.
    fn look(r: *Running, wanted: []bool) bool {
        const f = r.file;
        const any = r.isTweaks() and r.tweaks().wanted(f.key, r.defined.entries, wanted);
        f.files.lock.lock();
        defer f.files.lock.unlock();
        f.files.uses.want(r, wanted);
        return any or (f.is_on and r.has_shared) or f.files.uses.isUsed(f);
    }

    fn settled(r: *Running) Looked {
        const f = r.file;
        f.files.lock.lock();
        defer f.files.lock.unlock();
        f.files.uses.settle(f);
        return .settled;
    }

    /// One attachment at a time, last first. False if there are none left.
    fn tellOff(r: *Running, wanted: []const bool) error{OutOfMemory}!bool {
        const t = r.tweaks();
        var i = r.told.items.len;
        while (i > 0) {
            i -= 1;
            const x = r.told.items[i];
            if (wanted[x.entry] and !t.isLeaving(x.attachment)) continue;
            _ = r.told.orderedRemove(i);
            try r.untell(x);
            return true;
        }
        return false;
    }

    fn untell(r: *Running, x: Told) error{OutOfMemory}!void {
        defer {
            _ = r.tweaks().setTold(x.attachment, false);
            x.attachment.thing.unref();
        }
        if (try r.tell(x.attachment, .stop)) |why| r.file.files.plugins.host.log.print(.err, r.file.scope(), "couldn't turn off {s}: {s}", .{ r.defined.entries[x.entry].title, why });
    }

    /// Attachments from `things` hear their tweaks are off. Parks until they've run.
    pub fn release(r: *Running, things: *const Things) error{OutOfMemory}!void {
        const t = r.tweaks();
        const bell = &r.file.bell;
        try t.leave(things, bell);
        while (true) {
            const seen = bell.seen();
            if (t.hasLeft(things)) return;
            // Other files may be waiting on this one
            if (!try r.untellLeaving()) bell.wait(seen, null);
        }
    }

    fn untellLeaving(r: *Running) error{OutOfMemory}!bool {
        var i = r.told.items.len;
        while (i > 0) {
            i -= 1;
            const x = r.told.items[i];
            if (!r.tweaks().isLeaving(x.attachment)) continue;
            _ = r.told.orderedRemove(i);
            try r.untell(x);
            return true;
        }
        return false;
    }

    /// One attachment at a time, for a start or a changed value. False if none needs it.
    fn tellOn(r: *Running, wanted: []const bool) Error!bool {
        const t = r.tweaks();
        const a = r.scratch.allocator();
        for (r.defined.entries, wanted, 0..) |*e, is, at| if (is and e.kind == .tweak) {
            const all = try t.attachedTo(a, e.id);
            defer for (all) |x| x.thing.unref();
            const values = if (all.len > 0) try t.hashOf(a, e.id) else continue;
            for (all) |x| {
                const told: ?*Told = for (r.told.items) |*y| {
                    if (y.attachment == x) break y;
                } else null;
                if (told) |y| {
                    if (y.values == values) continue;
                    y.values = values;
                } else {
                    try r.told.ensureUnusedCapacity(r.arena.allocator(), 1);
                    if (!t.setTold(x, true)) continue;
                    x.thing.ref();
                    r.told.appendAssumeCapacity(.{ .attachment = x, .entry = @intCast(at), .values = values });
                }
                const why = try r.tell(x, if (told == null) .start else .changed) orelse return true;
                if (r.file.isEnding()) return true;
                // One that never went on has nothing to undo
                if (told == null) {
                    _ = t.setTold(x, false);
                    r.told.pop().?.attachment.thing.unref();
                }
                const problem: Problem = .{ .line = e.line, .message = why, .of = e.id };
                r.file.say(problem);
                t.failed(r.file.key, e.id, why);
                return true;
            }
        }
        return false;
    }

    /// Returns why it couldn't, in `scratch`.
    fn tell(r: *Running, x: *Attachment, what: Attachment.Call.What) error{OutOfMemory}!?[]const u8 {
        const f = r.file;
        const c: *Attachment.Call = try .create(x, what, &f.bell);
        defer c.destroy();
        if (!r.tweaks().serve(c)) return null;
        r.finish(&c.done, &c.stop, if (what == .stop) Block.patience else null, null);
        return if (c.why) |why| try r.scratch.allocator().dupe(u8, why) else null;
    }

    fn entryOf(r: *const Running, part: u32) ?u32 {
        return if (r.file.isPlain()) null else r.defined.parts[part];
    }

    fn hasBegun(r: *const Running, part: u32) bool {
        for (r.blocks.items) |b| if (b.part == part) return true;
        return false;
    }

    /// If any language fails, reports it and undoes the rest.
    fn begin(r: *Running, part: u32, languages: []const []const u8) Error!void {
        const f = r.file;
        var scripts: std.ArrayList(*Script) = .empty;
        for (languages) |l| if (!Patches.runs(l)) {
            try r.open(l);
            try scripts.append(r.scratch.allocator(), r.scriptIn(l).?);
        }
        try r.blocks.ensureUnusedCapacity(r.arena.allocator(), 1);
        const b: *Block = try .create(r, part, scripts.items);
        r.has_run = true;
        {
            r.lock.lock();
            defer r.lock.unlock();
            r.blocks.appendAssumeCapacity(b);
        }
        const why = try b.start(r.scratch.allocator(), languages) orelse return;
        r.endBlock(b);
        if (f.isEnding() or !r.isPartWanted(part)) return;
        var problem = problemOf(f.place.path, why);
        const entry: ?*const Definition.Entry = if (r.entryOf(part)) |e| &r.defined.entries[e] else null;
        if (entry) |e| problem.of = e.id;
        f.say(problem);
        // With its plain code, all of it fails
        const e = entry orelse {
            r.why = try mistakeIn(r.arena.allocator(), problem);
            return error.Failed;
        };
        const said = try mistakeIn(r.scratch.allocator(), problem);
        r.tweaks().failed(f.key, e.id, said);
        f.files.lock.lock();
        defer f.files.lock.unlock();
        f.files.uses.refuse(f, r, r.entryOf(part), try std.fmt.allocPrint(r.scratch.allocator(), "{s}: {s}", .{ f.place.path, said }));
    }

    fn endBlock(r: *Running, b: *Block) void {
        if (b.end()) return;
        r.is_stuck = true;
        r.file.files.plugins.host.log.write(.err, r.file.scope(), "some of its code is still running, so it stays");
    }

    pub fn removeBlock(r: *Running, b: *Block) void {
        r.lock.lock();
        defer r.lock.unlock();
        _ = r.blocks.orderedRemove(std.mem.findScalar(*Block, r.blocks.items, b).?);
    }

    /// One that runs once, after it has. False if there are none.
    fn finishOnce(r: *Running, wanted: []const bool) error{OutOfMemory}!bool {
        const at = for (r.defined.entries, wanted, 0..) |e, is, i| {
            if (is and e.mode == .once) break i;
        } else return false;
        var i = r.told.items.len;
        while (i > 0) {
            i -= 1;
            if (r.told.items[i].entry == at) try r.untell(r.told.orderedRemove(i));
        }
        i = r.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (r.entryOf(r.blocks.items[i].part) == @as(u32, @intCast(at))) r.endBlock(r.blocks.items[i]);
        }
        r.in[at] = false;
        r.tweaks().finished(r.file.key, r.defined.entries[at].id);
        return true;
    }

    /// One tweak or group and all in it, at a time. False if none needs it.
    fn tellChanged(r: *Running, wanted: []const bool) error{OutOfMemory}!bool {
        const a = r.scratch.allocator();
        const at: u32 = for (r.defined.entries, wanted, r.heard, 0..) |*e, is, *heard, i| {
            if (!is or e.values.len == 0) continue;
            const now = try r.tweaks().hashOf(a, e.id);
            if (now == heard.*) continue;
            heard.* = now;
            break @intCast(i);
        } else return false;
        for (r.blocks.items) |b| {
            const of = r.entryOf(b.part) orelse continue;
            if (of != at and !r.defined.isIn(of, at)) continue;
            const why = try b.changed(a) orelse continue;
            if (r.file.isEnding()) return true;
            const id = r.defined.entries[of].id;
            var problem = problemOf(r.file.place.path, why);
            problem.of = id;
            r.file.say(problem);
            r.tweaks().failed(r.file.key, id, try mistakeIn(a, problem));
            return true;
        }
        return true;
    }

    fn languagesOf(r: *Running, n: *const Unit.Namespace) error{OutOfMemory}![]const []const u8 {
        const a = r.scratch.allocator();
        var out: std.ArrayList([]const u8) = .empty;
        var firsts: std.ArrayList(u32) = .empty;
        for (r.languages) |l| {
            const first = r.firstOf(n, l) orelse continue;
            const at = for (firsts.items, 0..) |x, i| {
                if (first < x) break i;
            } else firsts.items.len;
            try firsts.insert(a, at, first);
            try out.insert(a, at, l);
        }
        return out.items;
    }

    fn firstOf(r: *const Running, n: *const Unit.Namespace, language: []const u8) ?u32 {
        var first: ?u32 = null;
        for (n.code) |code| if (code.only.contains(r.checked.variant) and std.mem.eql(u8, code.language, language)) {
            first = @min(first orelse code.source.at, code.source.at);
        }
        for (n.decls) |d| {
            const x = r.checked.unit.decl(d);
            if (x.kind != .function or !x.only.contains(r.checked.variant)) continue;
            const code = x.kind.function.code orelse continue;
            if (std.mem.eql(u8, code.language, language)) first = @min(first orelse code.source.at, code.source.at);
        }
        return first;
    }

    /// It can be turned off while it starts.
    fn isPartWanted(r: *Running, part: u32) bool {
        const wanted = r.scratch.allocator().alloc(bool, r.defined.entries.len) catch return true;
        const any = r.look(wanted);
        return if (r.entryOf(part)) |e| wanted[e] else any or r.file.isPlain();
    }

    /// Asks it to stop after `ns`, or once `part` shouldn't run. Parks until `done`.
    pub fn finish(r: *Running, done: *const atomic.Value(bool), stop: *Fibers.Stop, ns: ?u64, part: ?u32) void {
        const f = r.file;
        var left = ns;
        while (true) {
            const seen = f.bell.seen();
            if (done.load(.acquire)) return;
            if (ns == null and (f.isEnding() or (part != null and !r.isPartWanted(part.?)))) stop.ask(f.bell.fibers);
            const before = usage.timing.now();
            f.bell.wait(seen, left);
            if (left) |*some| {
                some.* -|= usage.timing.now() - before;
                if (some.* > 0) continue;
                stop.ask(f.bell.fibers);
                left = null;
            }
        }
    }

    /// Blocks newest first, then scripts.
    fn end(r: *Running) void {
        const f = r.file;
        const log = f.files.plugins.host.log;
        for (r.defined.entries, r.in) |e, in| if (in and e.mode == .once) r.tweaks().finished(f.key, e.id);
        r.endUses();
        while (r.told.pop()) |x| r.untell(x) catch log.write(.err, f.scope(), "out of memory");
        while (r.blocks.items.len > 0) r.endBlock(r.blocks.items[r.blocks.items.len - 1]);
        r.endScripts();
        if (r.isTweaks()) r.tweaks().detach(f.key);
        r.names().removeOwner(&r.named);
        r.scratch.deinit();
        // Running code may still use this
        if (r.is_stuck) return;
        r.others.deinit(gpa);
        for (r.placed) |*p| p.free();
        if (r.skry) |c| c.unref();
        r.arena.deinit();
    }

    /// Stops files using it first, except ones it uses itself.
    fn endUses(r: *Running) void {
        const f = r.file;
        {
            f.files.lock.lock();
            defer f.files.lock.unlock();
            r.is_ending = true;
            const has_failed = r.why.len > 0 and !f.told;
            if (f.closing) f.files.uses.refuse(f, null, null, "it's stopping") else if (has_failed) {
                var why: std.Io.Writer.Allocating = .init(r.arena.allocator());
                why.writer.print("{s}: {s}", .{ f.place.path, r.why }) catch {};
                f.files.uses.refuse(f, null, null, why.written());
                f.is_on = false;
            }
            f.files.uses.tell(f, has_failed);
        }
        r.awaitUsers(true);
    }

    fn awaitUsers(r: *Running, to_stop: bool) void {
        const f = r.file;
        while (true) {
            const seen = f.bell.seen();
            {
                f.files.lock.lock();
                defer f.files.lock.unlock();
                if (!f.files.uses.isHeld(f, to_stop)) return;
            }
            // Stops what other files attached to its tweaks
            const moved = r.untellLeaving() catch false;
            if (!moved) f.bell.wait(seen, null);
        }
    }

    fn endScripts(r: *Running) void {
        const f = r.file;
        const log = f.files.plugins.host.log;
        var i = r.scripts.items.len;
        while (i > 0) {
            i -= 1;
            const s = r.scripts.items[i];
            r.release(&s.lifetime.things) catch log.write(.err, f.scope(), "out of memory to undo its tweak changes");
            if (s.close()) continue;
            r.is_stuck = true;
            r.forgetScript(s);
        }
        {
            f.files.lock.lock();
            defer f.files.lock.unlock();
            f.files.uses.drop(f, r.is_stuck);
        }
        // A file it also uses isn't running anything by then
        r.awaitUsers(false);
        r.setRunning(null);
        if (r.is_stuck) {
            while (r.scripts.pop()) |s| s.stay();
            return;
        }
        while (r.scripts.pop()) |s| {
            const id = s.about.scope;
            s.free();
            if (f.place.isProject() and !std.mem.eql(u8, id, f.scope())) Plugin.sayLeft(log, id);
        }
        // Plugins report theirs when they stop
        if (f.place.isProject() and r.has_run) Plugin.sayLeft(log, f.scope());
    }

    /// 0 if its function isn't running, null if this file doesn't make it. Any thread.
    pub fn located(r: *Running, name: []const u8) ?usize {
        if (r.statics.get(name)) |at| return at;
        const d = r.checked.unit.find(name) orelse return null;
        const x = r.checked.unit.decl(d);
        if (!r.isOwn(x.source.file) or x.kind != .function or x.kind.function.found != .made) return null;
        r.lock.lock();
        defer r.lock.unlock();
        for (r.blocks.items) |b| {
            const at = b.made(x.kind.function.code.?.language, name);
            if (at != 0) return at;
        }
        return 0;
    }

    pub fn entryRound(r: *const Running, name: []const u8) ?u32 {
        const u = r.checked.unit;
        const d = u.find(name) orelse return null;
        if (r.file.isPlain()) return null;
        for (u.namespaces, r.defined.parts) |n, e| if (std.mem.findScalar(Unit.DeclId, n.decls, d) != null) return e;
        return null;
    }

    /// Why a function is missing.
    pub fn whyNot(r: *const Running, a: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
        var at = r.entryRound(name);
        while (at) |e| : (at = r.defined.entries[e].parent) if (r.defined.entries[e].kind != .group) return std.fmt.allocPrint(a, "{s} is in {s}, which is off", .{ name, r.defined.entries[e].title });
        return std.fmt.allocPrint(a, "{s} isn't running", .{name});
    }
};

/// As tweaks report it.
fn mistakeIn(a: Allocator, p: Problem) error{OutOfMemory}![]const u8 {
    return if (p.line > 0) std.fmt.allocPrint(a, "{s} (line {d})", .{ p.message, p.line }) else a.dupe(u8, p.message);
}

/// From a script's error, with the position in `path` it gives.
fn problemOf(path: []const u8, why: []const u8) Problem {
    const first = std.mem.findScalar(u8, why, '\n') orelse why.len;
    var message = why[0..first];
    const rest = std.mem.trimEnd(u8, why[first..], "\n");
    var from: usize = 0;
    while (std.mem.findPos(u8, why, from, path)) |at| {
        from = at + path.len;
        var numbers: [2]u32 = .{ 0, 0 };
        var end = from;
        for (&numbers) |*n| {
            if (end >= why.len or why[end] != ':') break;
            const digits = end + 1;
            var last = digits;
            while (last < why.len and std.ascii.isDigit(why[last])) last += 1;
            n.* = std.fmt.parseInt(u32, why[digits..last], 10) catch break;
            end = last;
        }
        if (numbers[0] == 0) continue;
        // Lua's errors start with the position
        if (at == 0) message = std.mem.trimStart(u8, message[@min(end, message.len)..], ": ");
        return .{ .line = numbers[0], .column = numbers[1], .message = message, .rest = rest };
    }
    // The error can start with only the file
    if (std.mem.startsWith(u8, message, path)) message = std.mem.trimStart(u8, message[path.len..], ": ");
    return .{ .message = message, .rest = rest };
}

const tests = struct {
    test Place {
        const t = std.testing;
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        for ([_][]const u8{ "scripts/a.wrs", "example.tools:scripts/a.wrs" }, [_][]const u8{ Place.project, "example.tools" }) |key, id| {
            const x: Place = .of(key);
            try t.expectEqualStrings(id, x.plugin);
            try t.expectEqualStrings("scripts/a.wrs", x.path);
            try t.expectEqualStrings(key, try x.keyIn(arena.allocator()));
        }
    }

    test problemOf {
        const t = std.testing;
        const lua = problemOf("a/x.wrs", "a/x.wrs:12: oh no\nstack traceback:\n\ta/x.wrs:15: in main");
        try t.expect(lua.line == 12 and lua.column == 0);
        try t.expectEqualStrings("oh no", lua.message);
        const js = problemOf("x.wrs", "oh no: 3\n    at f (x.wrs:4:9)\n    at x.wrs:7:1");
        try t.expect(js.line == 4 and js.column == 9);
        try t.expectEqualStrings("oh no: 3", js.message);
        try t.expectEqual(0, problemOf("x.wrs", "out of memory").line);
    }
};

test {
    _ = tests;
}
