//! `Wraith.ScriptSource`: a script's files, and every `.skry` its code sees.

const std = @import("std");
const lang = @import("skry_lang");
const plugins = @import("shared_plugins");
const PluginSkry = @import("PluginSkry.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const PluginManaged = @import("game/PluginManaged.zig");
const Player = @import("player/Player.zig");
const ScriptFile = @import("ScriptFile.zig");
const ScriptFiles = @import("ScriptFiles.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const ScriptSource = @This();

pub const SkrySource = rt.api.SkryRt.Source;
pub const SkryLibrary = rt.api.SkryRt.Library;

/// All of it.
arena: std.heap.ArenaAllocator,
io: std.Io,

/// Makes its blobs and explains its errors.
runtime: rt.Runtime,

/// Its plugin's.
managed: *PluginManaged,
main: []const u8,

/// The running file this is one language of, if any.
running: ?*ScriptFile.Running,
player: *Player,

/// Its plugin's, which outlives it. Null for the project's.
folder: ?[]const u8,
skry_files: []const SkrySource,
skry_libraries: []const SkryLibrary,

/// What its code sees, which its lifetime outlives.
checked: *const PluginSkry.Checked,

/// The plugin whose files it can read.
plugin: []const u8,
files: *ScriptFiles,

/// Those of the plugins its file `use`s, with the files in its language.
used: []const Preludes = &.{},

/// Those files, each as `read` takes it.
first: []const skry.String = &.{},

/// A plugin's.
pub const Preludes = struct {
    plugin: []const u8,

    /// Its namespace.
    library: []const u8,
    folder: []const u8,
    files: []const []const u8,
};

pub const Options = struct {
    main: []const u8,

    folder: ?[]const u8,

    /// What its code sees.
    checked: *const PluginSkry.Checked,
    running: ?*ScriptFile.Running = null,
    player: *Player,
    plugin: []const u8,
    files: *ScriptFiles,

    /// For its preludes, of those each plugin it sees has. Only Skry has any.
    language: []const u8 = "",
    preludes: []const Preludes = &.{},
};

pub fn create(a: std.mem.Allocator, io: std.Io, runtime: rt.Runtime, managed: *PluginManaged, o: Options) error{OutOfMemory}!*ScriptSource {
    const s = try a.create(ScriptSource);
    s.* = .{ .arena = .init(a), .io = io, .runtime = runtime, .managed = managed, .main = "", .running = o.running, .player = o.player, .folder = o.folder, .skry_files = &.{}, .skry_libraries = &.{}, .checked = o.checked, .plugin = o.plugin, .files = o.files };
    errdefer s.destroy();
    const copies = s.arena.allocator();
    s.main = try copies.dupe(u8, o.main);
    s.skry_files, s.skry_libraries = try o.checked.list(copies);
    if (s.isSkry()) try s.findPreludes(s.skry_files[s.skry_files.len - 1].text.slice(), o.language, o.preludes);
    return s;
}

/// In the order `text` `use`s them.
fn findPreludes(s: *ScriptSource, text: []const u8, language: []const u8, all: []const Preludes) error{OutOfMemory}!void {
    if (all.len == 0) return;
    const a = s.arena.allocator();
    var scratch: std.heap.ArenaAllocator = .init(s.arena.child_allocator);
    defer scratch.deinit();
    // It's been checked, so it parses
    const ast = lang.parse(scratch.allocator(), text, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else {};
    var used: std.ArrayList(Preludes) = .empty;
    var first: std.ArrayList(skry.String) = .empty;
    for (ast.items) |item| {
        if (item.kind != .use) continue;
        const name = try std.mem.join(scratch.allocator(), ".", item.kind.use);
        next: for (all) |x| {
            if (!std.mem.startsWith(u8, name, x.library) or (name.len > x.library.len and name[x.library.len] != '.')) continue;
            for (used.items) |had| if (std.mem.eql(u8, had.plugin, x.plugin)) continue :next;
            const plugin = try a.dupe(u8, x.plugin);
            const before = first.items.len;
            for (x.files) |f| if (std.mem.eql(u8, plugins.languageOf(f), language)) try first.append(a, .from(try std.fmt.allocPrint(a, "{s}:{s}", .{ plugin, f })));
            if (first.items.len > before) try used.append(a, .{ .plugin = plugin, .library = "", .folder = try a.dupe(u8, x.folder), .files = &.{} });
        }
    }
    s.used = used.items;
    s.first = first.items;
}

pub fn destroy(s: *ScriptSource) void {
    const a = s.arena.child_allocator;
    s.arena.deinit();
    a.destroy(s);
}

pub fn file(s: *ScriptSource) skry.String {
    return .from(s.main);
}

pub fn isSkry(s: *ScriptSource) bool {
    return s.running != null and plugins.isSkry(s.main);
}

pub fn sources(s: *ScriptSource) skry.ConstSlice(SkrySource) {
    return .from(s.skry_files);
}

pub fn libraries(s: *ScriptSource) skry.ConstSlice(SkryLibrary) {
    return .from(s.skry_libraries);
}

pub fn target(s: *ScriptSource, set: []const u8) ?[]const u8 {
    return s.player.targets.current(s.arena.allocator(), set) catch null;
}

pub fn located(s: *ScriptSource, name: []const u8) W.ScriptFileError.Error!usize {
    return s.find(name);
}

fn find(s: *ScriptSource, name: []const u8) W.ScriptFileError.Error!usize {
    var arena: std.heap.ArenaAllocator = .init(s.arena.child_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (s.running) |r| if (r.located(name)) |at| {
        return if (at == 0) rt.explain(s.runtime, error.NotFound, "{s}", .{r.whyNot(a, name) catch "out of memory"}) else at;
    };
    if (s.others(name)) |d| {
        var why: []const u8 = "out of memory";
        const uses = &s.files.uses;
        return (if (s.running) |r| uses.find(r, d, a, &why) else uses.peek(s.checked, d, s.plugin, a, &why)) catch rt.explain(s.runtime, error.NotFound, "{s}", .{why});
    }
    if (s.offsetField(name)) |field| {
        const at = s.managed.offsetAt(field) orelse return rt.explain(s.runtime, error.NotFound, "can't find {s} till the game's C# is running", .{name});
        return if (at == 0) rt.explain(s.runtime, error.NotFound, "can't find {s}. Check the log", .{name}) else at;
    }
    const at = s.managed.standIn(name);
    return if (at == 0) rt.explain(s.runtime, error.NotFound, "can't find {s}. Check the log", .{name}) else at;
}

/// The field static `name`'s `ManagedOffset` names, if it has one.
fn offsetField(s: *const ScriptSource, name: []const u8) ?[]const u8 {
    const seen = s.checked.seen() orelse return null;
    const u = seen.unit;
    const d = u.decl(u.find(name) orelse return null);
    if (d.kind != .static or d.kind.static.found != .located) return null;
    const at = &d.attributes[d.kind.static.found.located];
    if (!std.mem.eql(u8, u.decl(at.decl).name, "Wraith.ManagedOffset")) return null;
    return (at.arg(0, seen.variant) orelse return null).string;
}

/// The address of `name`, if another of its plugin's files defines it.
fn others(s: *const ScriptSource, name: []const u8) ?*const lang.Unit.Decl {
    const u = if (s.checked.unit) |*u| u else return null;
    const d = u.decl(u.find(name) orelse return null);
    const is_made = switch (d.kind) {
        .function => |f| f.found == .made,
        .static => |x| x.found == .made,
        else => false,
    };
    return if (is_made and u.files[d.source.file].library == null and s.checked.file() != d.source.file) d else null;
}

pub fn preludes(s: *ScriptSource) skry.ConstSlice(skry.String) {
    return .from(s.first);
}

pub fn read(s: *ScriptSource, path: []const u8) W.ScriptFileError.Error!Skry.Blob {
    if (std.mem.findScalar(u8, path, ':')) |at| for (s.used) |x| if (std.mem.eql(u8, x.plugin, path[0..at])) return s.readIn(x.folder, path[at + 1 ..]);
    if (s.running != null and s.running.?.file.place.isProject()) {
        var arena: std.heap.ArenaAllocator = .init(s.arena.child_allocator);
        defer arena.deinit();
        const text = s.player.project.read(arena.allocator(), path) catch |err| return switch (err) {
            error.NotFound => rt.explain(s.runtime, error.NotFound, "can't find {s} in the project", .{path}),
            error.OutOfMemory => error.Unreadable,
        };
        return s.blobWith(text);
    }
    const folder = s.folder orelse return rt.explain(s.runtime, error.NotFound, "a console has no folder to find {s} in", .{path});
    return s.readIn(folder, path);
}

fn readIn(s: *ScriptSource, folder: []const u8, path: []const u8) W.ScriptFileError.Error!Skry.Blob {
    if (!within(path)) return rt.explain(s.runtime, error.NotFound, "{s} isn't in its folder", .{path});
    var arena: std.heap.ArenaAllocator = .init(s.arena.child_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = std.fs.path.join(a, &.{ folder, path }) catch return error.Unreadable;
    const text = std.Io.Dir.cwd().readFileAlloc(s.io, full, a, .limited(64 << 20)) catch |err| return switch (err) {
        error.FileNotFound => rt.explain(s.runtime, error.NotFound, "can't find {s}", .{full}),
        else => rt.explain(s.runtime, error.Unreadable, "{s}: {t}", .{ full, err }),
    };
    return s.blobWith(text);
}

fn blobWith(s: *ScriptSource, text: []const u8) error{Unreadable}!Skry.Blob {
    const blob = s.runtime.blob(text.len);
    if (blob.owner.table == null) return error.Unreadable;
    @memcpy(@constCast(blob.bytes.slice()), text);
    return blob;
}

/// Whether `path` stays in the folder it's from.
fn within(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

test within {
    for ([_][]const u8{ "main.lua", "lib/util.lua", "./x" }) |p| try std.testing.expect(within(p));
    for ([_][]const u8{ "", "../x", "a/../../x", "C:\\x", "C:x", "/x", "a\\..\\x" }) |p| try std.testing.expect(!within(p));
}
