//! The daemon's saved settings: how it looks, dev folders and how their plugins load, and each game's disabled plugins and last played time. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Roots = @import("shared_core").Roots;
const Repository = @import("shared_catalog").Repository;
const W = @import("wraith").Wraith;

const Settings = @This();

gpa: std.mem.Allocator,
io: std.Io,
roots: Roots,

/// Held over each change, and each read so it isn't of half a write.
lock: os.sync.Mutex = .{},

pub const Error = error{ OutOfMemory, Unwritable };

/// All of Wraith's `settings`.
const Wide = struct {
    /// Its name in `Wraith.Theme`.
    theme: []const u8 = "",

    /// Null for as Windows has it.
    reduceMotion: ?bool = null,

    /// Wraith updates to releases before everyone gets them.
    earlyAccess: bool = false,

    /// Dev plugins reload as they're rebuilt.
    devReloads: bool = true,

    /// The ids of dev plugins that don't.
    devNotReloaded: []const []const u8 = &.{},

    /// The ids of plugins whose installed or built-in copy loads in place of their dev build.
    useInstalled: []const []const u8 = &.{},

    /// The dev folders whose plugins don't load.
    devFoldersOff: []const []const u8 = &.{},

    /// Where plugins come from besides wraith.io.
    repositories: []const Repository.Added = &.{},
};

/// How dev plugins load.
pub const Dev = struct {
    reloads: bool,
    not_reloaded: []const []const u8,
    use_installed: []const []const u8,

    /// Whether dev plugin `id` reloads as it's rebuilt.
    pub fn reloadsOf(d: Dev, id: []const u8) bool {
        return d.reloads and indexOf(d.not_reloaded, id) == null;
    }
};

/// A game's `settings`.
const Chosen = struct {
    /// The ids of its plugins that are off.
    off: []const []const u8 = &.{},

    /// Whether it starts with a proxy. Null for as its plugins say.
    startsWithProxy: ?bool = null,
};

/// A game's `data`.
const Known = struct {
    /// When Wraith was last attached, in Unix seconds.
    lastPlayed: ?i64 = null,
};

/// The player's theme, or the first if it's unknown.
pub fn theme(s: *Settings) error{OutOfMemory}!W.Theme {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    return std.meta.stringToEnum(W.Theme, (try s.read(Wide, a, try s.roots.settings(a))).theme) orelse .neon;
}

pub fn setTheme(s: *Settings, to: W.Theme) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.settings(a);
    var wide = try s.read(Wide, a, path);
    wide.theme = std.enums.tagName(W.Theme, to) orelse return;
    try s.write(a, path, wide);
}

/// Null until the player sets it.
pub fn reduceMotion(s: *Settings) error{OutOfMemory}!?bool {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Wide, a, try s.roots.settings(a))).reduceMotion;
}

pub fn setReduceMotion(s: *Settings, on: bool) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.settings(a);
    var wide = try s.read(Wide, a, path);
    wide.reduceMotion = on;
    try s.write(a, path, wide);
}

/// Whether Wraith updates to releases before everyone gets them.
pub fn earlyAccess(s: *Settings) error{OutOfMemory}!bool {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Wide, a, try s.roots.settings(a))).earlyAccess;
}

pub fn setEarlyAccess(s: *Settings, on: bool) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.settings(a);
    var wide = try s.read(Wide, a, path);
    wide.earlyAccess = on;
    try s.write(a, path, wide);
}

/// Where plugins come from besides wraith.io, in `a`.
pub fn repositories(s: *Settings, a: std.mem.Allocator) error{OutOfMemory}![]const Repository.Added {
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Wide, a, try s.roots.settings(a))).repositories;
}

/// Adds `one`, or gives the one at its address its key.
pub fn addRepository(s: *Settings, one: Repository.Added) Error!void {
    _ = try s.changeRepositories(one.address, one);
}

/// False if there's none at `address`.
pub fn removeRepository(s: *Settings, address: []const u8) Error!bool {
    return s.changeRepositories(address, null);
}

/// Whether there was one at `address`, which `to` takes the place of.
fn changeRepositories(s: *Settings, address: []const u8, to: ?Repository.Added) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.settings(a);
    var wide = try s.read(Wide, a, path);
    var out: std.ArrayList(Repository.Added) = .empty;
    var had = false;
    for (wide.repositories) |r| {
        if (!Repository.same(r.address, address)) {
            try out.append(a, r);
            continue;
        }
        had = true;
        if (to) |x| try out.append(a, x);
    }
    if (!had) try out.append(a, to orelse return false);
    wide.repositories = out.items;
    try s.write(a, path, wide);
    return had;
}

/// How dev plugins load, in `a`.
pub fn dev(s: *Settings, a: std.mem.Allocator) error{OutOfMemory}!Dev {
    s.lock.lock();
    defer s.lock.unlock();
    const wide = try s.read(Wide, a, try s.roots.settings(a));
    return .{ .reloads = wide.devReloads, .not_reloaded = wide.devNotReloaded, .use_installed = wide.useInstalled };
}

pub const DevChange = union(enum) {
    reloads: bool,
    plugin_reloads: struct { []const u8, bool },
    use_installed: struct { []const u8, bool },
    folder: struct { []const u8, bool },
};

pub fn setDev(s: *Settings, change: DevChange) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.settings(a);
    var wide = try s.read(Wide, a, path);
    switch (change) {
        .reloads => |on| wide.devReloads = on,
        .plugin_reloads => |x| wide.devNotReloaded = try listed(a, wide.devNotReloaded, x[0], !x[1]),
        .use_installed => |x| wide.useInstalled = try listed(a, wide.useInstalled, x[0], x[1]),
        .folder => |x| wide.devFoldersOff = try listed(a, wide.devFoldersOff, x[0], !x[1]),
    }
    try s.write(a, path, wide);
}

/// `list` with `item` in it or not.
fn listed(a: std.mem.Allocator, list: []const []const u8, item: []const u8, in: bool) error{OutOfMemory}![]const []const u8 {
    const at = indexOf(list, item);
    if ((at != null) == in) return list;
    return if (at) |i| without(a, list, i) else with(a, list, item);
}

/// The dev folders, in `a`.
pub fn devFolders(s: *Settings, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    return s.readDev(a);
}

/// Those whose plugins load.
pub fn devFoldersOn(s: *Settings, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    const off = (try s.read(Wide, a, try s.roots.settings(a))).devFoldersOff;
    var out: std.ArrayList([]const u8) = .empty;
    for (try s.readDev(a)) |folder| if (indexOf(off, folder) == null) try out.append(a, folder);
    return out.items;
}

/// Adds a dev folder, unless it's there already, any case.
pub fn addDev(s: *Settings, folder: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const was = try s.readDev(a);
    if (indexOf(was, folder) == null) try s.writeDev(a, try with(a, was, folder));
}

/// Removes a dev folder, if it's there. It's on if it's added again.
pub fn removeDev(s: *Settings, folder: []const u8) Error!void {
    try s.setDev(.{ .folder = .{ folder, true } });
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const was = try s.readDev(a);
    if (indexOf(was, folder)) |i| try s.writeDev(a, try without(a, was, i));
}

/// The ids of the plugins off in `game`, in `a`.
pub fn offIn(s: *Settings, a: std.mem.Allocator, game: []const u8) error{OutOfMemory}![]const []const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Chosen, a, try s.roots.gameSettings(a, game))).off;
}

/// Plugin `id` off or on in `game`.
pub fn setOff(s: *Settings, game: []const u8, id: []const u8, off: bool) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.gameSettings(a, game);
    var chosen = try s.read(Chosen, a, path);
    const at = indexOf(chosen.off, id);
    if ((at != null) == off) return;
    chosen.off = if (at) |i| try without(a, chosen.off, i) else try with(a, chosen.off, id);
    try s.write(a, path, chosen);
}

/// Whether `game` starts with a proxy, or null until the player picks.
pub fn startsWithProxy(s: *Settings, game: []const u8) error{OutOfMemory}!?bool {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Chosen, a, try s.roots.gameSettings(a, game))).startsWithProxy;
}

pub fn setStartsWithProxy(s: *Settings, game: []const u8, on: bool) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.gameSettings(a, game);
    var chosen = try s.read(Chosen, a, path);
    chosen.startsWithProxy = on;
    try s.write(a, path, chosen);
}

/// When Wraith was last in `game`, in Unix seconds.
pub fn lastPlayed(s: *Settings, game: []const u8) error{OutOfMemory}!?i64 {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    return (try s.read(Known, a, try s.roots.gameData(a, game))).lastPlayed;
}

/// Call when Wraith attaches to or detaches from `game`.
pub fn played(s: *Settings, game: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const path = try s.roots.gameData(a, game);
    var known = try s.read(Known, a, path);
    known.lastPlayed = std.Io.Clock.real.now(s.io).toSeconds();
    try s.write(a, path, known);
}

/// Empty if the file is missing or broken.
fn readDev(s: *Settings, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    const text = try s.textOf(a, try s.roots.devPlugins(a)) orelse return &.{};
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const []const u8, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, text, 0), .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => &.{},
    };
}

fn writeDev(s: *Settings, a: std.mem.Allocator, folders: []const []const u8) Error!void {
    var out: std.Io.Writer.Allocating = .init(a);
    std.zon.stringify.serialize(folders, .{}, &out.writer) catch return error.OutOfMemory;
    try s.writeText(try s.roots.devPlugins(a), out.written());
}

/// Reads a `T` from the JSON at `path`, or its defaults if missing or broken.
fn read(s: *Settings, comptime T: type, a: std.mem.Allocator, path: []const u8) error{OutOfMemory}!T {
    const text = try s.textOf(a, path) orelse return .{};
    return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
}

fn write(s: *Settings, a: std.mem.Allocator, path: []const u8, value: anytype) Error!void {
    try s.writeText(path, try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 }));
}

fn textOf(s: *Settings, a: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn writeText(s: *Settings, path: []const u8, text: []const u8) error{Unwritable}!void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(s.io, dir) catch return error.Unwritable;
    cwd.writeFile(s.io, .{ .sub_path = path, .data = text }) catch return error.Unwritable;
}

/// Any case.
pub fn indexOf(list: []const []const u8, item: []const u8) ?usize {
    for (list, 0..) |x, i| if (std.ascii.eqlIgnoreCase(x, item)) return i;
    return null;
}

fn with(a: std.mem.Allocator, list: []const []const u8, item: []const u8) error{OutOfMemory}![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ list, &.{item} });
}

fn without(a: std.mem.Allocator, list: []const []const u8, i: usize) error{OutOfMemory}![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ list[0..i], list[i + 1 ..] });
}

const tests = struct {
    const testing = std.testing;

    test "kept between runs" {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const roots: Roots = .in(try tmp.dir.realPathFileAlloc(testing.io, ".", a));
        {
            var s: Settings = .{ .gpa = testing.allocator, .io = testing.io, .roots = roots };
            try testing.expectEqual(0, (try s.devFolders(a)).len);
            try testing.expectEqual(null, try s.lastPlayed("steam.1"));
            try testing.expectEqual(.neon, try s.theme());
            try s.setTheme(.ember);
            try testing.expectEqual(null, try s.reduceMotion());
            try s.setReduceMotion(false);
            try s.addDev("C:\\dev\\one");
            try s.addDev("C:\\dev\\two");
            try s.addDev("c:\\DEV\\one");
            try s.removeDev("C:\\dev\\two");
            try s.setOff("steam.1", "example.a", true);
            try s.setOff("steam.1", "example.b", true);
            try s.setOff("steam.1", "example.a", false);
            try s.played("steam.1");
            try s.setDev(.{ .plugin_reloads = .{ "example.a", false } });
            try s.setDev(.{ .use_installed = .{ "example.b", true } });
            try s.setDev(.{ .reloads = false });
            try s.addDev("C:\\dev\\three");
            try s.setDev(.{ .folder = .{ "c:\\dev\\Three", false } });
        }
        var s: Settings = .{ .gpa = testing.allocator, .io = testing.io, .roots = roots };
        try testing.expectEqual(.ember, try s.theme());
        try testing.expectEqual(false, try s.reduceMotion());
        const how = try s.dev(a);
        try testing.expect(!how.reloads and !how.reloadsOf("example.c"));
        try testing.expectEqualStrings("example.a", how.not_reloaded[0]);
        try testing.expectEqualStrings("example.b", how.use_installed[0]);
        const folders = try s.devFolders(a);
        try testing.expectEqual(2, folders.len);
        try testing.expectEqualStrings("C:\\dev\\one", folders[0]);
        try testing.expectEqual(1, (try s.devFoldersOn(a)).len);
        try s.removeDev("C:\\dev\\three");
        try s.addDev("C:\\dev\\three");
        try testing.expectEqual(2, (try s.devFoldersOn(a)).len);
        const off = try s.offIn(a, "steam.1");
        try testing.expectEqual(1, off.len);
        try testing.expectEqualStrings("example.b", off[0]);
        try testing.expectEqual(0, (try s.offIn(a, "steam.2")).len);
        try testing.expect((try s.lastPlayed("steam.1")).? > 1_700_000_000);
        try testing.expectEqual(null, try s.lastPlayed("steam.2"));
    }

    test "a broken file is as good as none, and one that can't be written says so" {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var s: Settings = .{ .gpa = testing.allocator, .io = testing.io, .roots = .in(try tmp.dir.realPathFileAlloc(testing.io, ".", a)) };
        try tmp.dir.createDirPath(testing.io, "machine");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "machine/dev_plugins.zon", .data = ".{ half" });
        try testing.expectEqual(0, (try s.devFolders(a)).len);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "in the way" });
        try testing.expectError(error.Unwritable, s.played("steam.1"));
    }
};

test {
    _ = tests;
}
