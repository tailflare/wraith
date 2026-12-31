//! Finds installed games, from Steam, GOG, itch, Epic, Xbox, known installers and launchers, and ones added by hand.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const detect = @import("../detect/root.zig");
const AntiCheat = detect.rules.AntiCheat;

pub const known = @import("known.zig");
pub const files = @import("files.zig");
pub const catalog = @import("catalog.zig");
pub const vdf = @import("vdf.zig");
const steam = @import("steam.zig");
const gog = @import("gog.zig");
const itch = @import("itch.zig");
const epic = @import("epic.zig");
const xbox = @import("xbox.zig");
const installers = @import("installers.zig");
const launchers = @import("launchers.zig");
const added = @import("added.zig");

pub const isGdk = xbox.isGdk;

/// A Steam app's header in Steam's library cache.
pub const steamArt = steam.art;
pub const epicArt = epic.art;

pub const Store = enum {
    steam,
    gog,
    itch,
    epic,
    xbox,
    local,

    pub fn label(s: Store) []const u8 {
        return switch (s) {
            .steam => "Steam",
            .gog => "GOG",
            .itch => "itch.io",
            .epic => "Epic",
            .xbox => "Xbox",
            .local => "Local",
        };
    }
};

/// What a store says of one install, before it's an `R.Install`.
pub const Found = struct {
    store: Store,

    /// The store's own id, like Steam's app id.
    key: []const u8,

    /// What the store starts it by, if that isn't its id, like Epic's AppName.
    start_key: ?[]const u8 = null,

    name: ?[]const u8 = null,
    dir: []const u8,

    /// What the store starts.
    exe: ?[]const u8 = null,

    known: ?*const known.Game = null,

    /// Like `steam:18234455`, as manifests' `tested` lists builds.
    build: ?[]const u8 = null,

    last_played: ?i64 = null,

    /// The anti-cheat the store lists.
    anticheat: ?AntiCheat = null,

    added: bool = false,
};

/// Where to look. `ofMachine` has this PC's, and tests use their own.
pub const Places = struct {
    /// Steam's folder.
    steam: ?[]const u8 = null,

    /// Epic's `.item` manifests.
    epic: ?[]const u8 = null,

    /// AppData's two folders: launchers' configs and exes.
    roaming: ?[]const u8 = null,
    local: ?[]const u8 = null,

    /// Fixed drives, for Xbox's `.GamingRoot`.
    drives: []const []const u8 = &.{},

    /// GOG's list and installers' entries are there.
    registry: bool = false,

    /// Known games' installs, instead of from the registry.
    installs: ?[]const installers.Install = null,

    /// Games added by hand, as ZON. Null: none.
    added: ?[]const u8 = null,

    /// Only the stores that need nothing of the machine's, if it can't say where the rest are.
    pub fn ofMachine(arena: std.mem.Allocator, added_file: ?[]const u8) error{OutOfMemory}!Places {
        return machine(arena, added_file) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unexpected => .{ .registry = true, .added = added_file },
        };
    }

    fn machine(arena: std.mem.Allocator, added_file: ?[]const u8) error{ OutOfMemory, Unexpected }!Places {
        var p: Places = .{ .registry = true, .added = added_file };
        if (try os.registry.stringAlloc(arena, .user, .native, "Software\\Valve\\Steam", "SteamPath")) |dir| {
            // Steam writes it with forward slashes
            std.mem.replaceScalar(u8, dir, '/', '\\');
            p.steam = dir;
        }
        if (try os.process.envAlloc(arena, "ProgramData")) |data| p.epic = try std.fs.path.join(arena, &.{ data, "Epic", "EpicGamesLauncher", "Data", "Manifests" });
        p.roaming = try os.process.envAlloc(arena, "APPDATA");
        p.local = try os.process.envAlloc(arena, "LOCALAPPDATA");
        var buf: [26][3]u8 = undefined;
        const drives = os.path.fixedDrives(&buf);
        const out = try arena.alloc([]const u8, drives.len);
        for (out, drives) |*o, d| o.* = try arena.dupe(u8, &d);
        p.drives = out;
        return p;
    }
};

pub const Error = error{OutOfMemory};

const all = .{ steam, gog, itch, epic, xbox, installers, launchers };

/// Finds its store, or else makes a local id for it. Never fails.
pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, places: Places) Error!W.Install {
    const path = os.path.withoutPrefix(exe);
    inline for (all) |store| {
        if (try store.identify(arena, io, path, places)) |f| {
            var found = f;
            found.exe = try arena.dupe(u8, path);
            return install(arena, io, found, places);
        }
    }
    return install(arena, io, try local(arena, path), places);
}

/// What its folder and exe say, with the store's anti-cheat first.
pub fn withFolder(arena: std.mem.Allocator, io: std.Io, game: W.Install) Error!W.Install {
    var out = game;
    var anticheat: detect.anticheat.List = .{};
    try anticheat.items.appendSlice(arena, game.anticheat.slice());
    try detect.anticheat.ofInstall(arena, io, game.dir.slice(), &anticheat);
    out.anticheat = .from(anticheat.items.items);
    out.engine = .from(try detect.engine.ofInstall(arena, io, game.dir.slice()));
    try unrealExe(arena, io, &out);
    out.arch = .from(try archOf(arena, io, out));
    return out;
}

/// An Unreal game's exe is likely its Shipping one, run by the launcher exe.
fn unrealExe(arena: std.mem.Allocator, io: std.Io, game: *W.Install) error{OutOfMemory}!void {
    const engine = game.engine.get() orelse return;
    if (!std.mem.eql(u8, engine.id.slice(), "unreal")) return;
    const now = game.launch.gameExe.optional();
    if (now) |exe| if (std.ascii.endsWithIgnoreCase(exe, "-shipping.exe")) return;
    const starter = now orelse exeOf(game.launch.start);
    if (try detect.engine.unrealExe(arena, io, game.dir.slice(), starter)) |exe| game.launch.gameExe = .from(exe);
}

fn archOf(arena: std.mem.Allocator, io: std.Io, game: W.Install) Error!?W.Arch {
    if (game.launch.gameExe.optional()) |exe| if (detect.arch.ofExe(io, exe) catch null) |a| return a;
    for (try detect.exes.list(arena, io, game.dir.slice(), null)) |e| return detect.arch.ofExe(io, e.path.slice()) catch continue;
    return null;
}

/// `identify`, with what the install's folder and the exe's say.
pub fn identifyGame(arena: std.mem.Allocator, io: std.Io, exe: []const u8, places: Places) Error!W.Install {
    var out = try withFolder(arena, io, try identify(arena, io, exe, places));
    // The exe's folder too, if it's deeper than the install's
    var anticheat: detect.anticheat.List = .{};
    try anticheat.items.appendSlice(arena, out.anticheat.slice());
    try detect.anticheat.ofGame(arena, io, exe, &anticheat);
    out.anticheat = .from(anticheat.items.items);
    if (try detect.engine.ofGame(arena, io, exe)) |e| out.engine = .from(e);
    return out;
}

/// Every game from stores and added ones, without duplicates, by name.
pub fn discover(arena: std.mem.Allocator, io: std.Io, places: Places) Error![]W.Install {
    var found: std.ArrayList(Found) = .empty;
    inline for (all) |store| try store.discover(arena, io, places, &found);
    var out: std.ArrayList(W.Install) = .empty;
    for (found.items) |f| try addOnce(arena, &out, try install(arena, io, f, places));
    // After the stores', so a store's entry for the same game wins
    if (places.added) |file| for (try added.read(arena, io, file)) |game| {
        if (!files.exists(io, game.exe)) continue;
        try addOnce(arena, &out, try addedInstall(arena, io, game, places));
    };
    std.mem.sort(W.Install, out.items, {}, byName);
    return out.items;
}

/// Adds a game unless it's already there, like when a store and a launcher both have it.
fn addOnce(arena: std.mem.Allocator, out: *std.ArrayList(W.Install), i: W.Install) Error!void {
    for (out.items) |o| {
        if (std.mem.eql(u8, o.id.slice(), i.id.slice())) return;
    }
    try out.append(arena, i);
}

fn byName(_: void, a: W.Install, b: W.Install) bool {
    return std.ascii.lessThanIgnoreCase(a.name.optional() orelse a.id.slice(), b.name.optional() orelse b.id.slice());
}

pub const Added = struct { install: W.Install, new: bool };

/// Adds `exe` to the list, unless it's already there.
pub fn add(arena: std.mem.Allocator, io: std.Io, exe: []const u8, places: Places) error{ OutOfMemory, NoAddedFile, Unexpected }!Added {
    const file = places.added orelse return error.NoAddedFile;
    const i = try addedInstall(arena, io, .{ .exe = exe }, places);
    for (try discover(arena, io, places)) |listed| {
        if (std.mem.eql(u8, listed.id.slice(), i.id.slice())) return .{ .install = listed, .new = false };
    }
    try added.add(arena, io, file, os.path.withoutPrefix(exe));
    return .{ .install = i, .new = true };
}

/// False if it wasn't added by hand.
pub fn remove(arena: std.mem.Allocator, io: std.Io, id: []const u8, places: Places) error{ OutOfMemory, Unexpected }!bool {
    const file = places.added orelse return false;
    var left: std.ArrayList(added.Game) = .empty;
    const games = try added.read(arena, io, file);
    for (games) |game| {
        const i = try identify(arena, io, game.exe, places);
        if (!std.mem.eql(u8, i.id.slice(), id)) try left.append(arena, game);
    }
    if (left.items.len == games.len) return false;
    try added.write(arena, io, file, left.items);
    return true;
}

/// Says which of the site's games install `id` is, or that it's none. False if it wasn't added by hand.
pub fn setGame(arena: std.mem.Allocator, io: std.Io, id: []const u8, game: ?[]const u8, places: Places) error{ OutOfMemory, Unexpected }!bool {
    const file = places.added orelse return false;
    const games = try arena.dupe(added.Game, try added.read(arena, io, file));
    var found = false;
    for (games) |*g| {
        if (!std.mem.eql(u8, (try identify(arena, io, g.exe, places)).id.slice(), id)) continue;
        g.game = game;
        found = true;
    }
    if (found) try added.write(arena, io, file, games);
    return found;
}

fn addedInstall(arena: std.mem.Allocator, io: std.Io, game: added.Game, places: Places) Error!W.Install {
    var i = try identify(arena, io, game.exe, places);
    i.added = true;
    if (game.game) |g| i.game = .from(g);
    if (i.name.optional() == null) i.name = .from(std.fs.path.basename(i.dir.slice()));
    return i;
}

/// A game no store knows, by exe name and folder. Settings are saved under this id, so never change how it's made.
pub fn local(arena: std.mem.Allocator, exe: []const u8) Error!Found {
    const path = os.path.withoutPrefix(exe);
    const dir = std.fs.path.dirname(path) orelse "";
    // FNV-1a is fixed, so ids won't change if Zig's hashes do
    var hash: std.hash.Fnv1a_32 = .init();
    for (files.trimDir(dir)) |c| hash.update(&.{os.path.fold(c)});
    const file = std.fs.path.basename(path);
    const stem = if (std.ascii.endsWithIgnoreCase(file, ".exe")) file[0 .. file.len - 4] else file;
    const key = try std.fmt.allocPrint(arena, "{s}-{x:0>8}", .{ stem, hash.final() });
    for (key) |*c| c.* = std.ascii.toLower(c.*);
    return .{ .store = .local, .key = key, .dir = try arena.dupe(u8, dir), .exe = try arena.dupe(u8, path) };
}

/// `<store>.<key>`, with what can't go in a folder's name replaced.
pub fn idOf(arena: std.mem.Allocator, store: Store, key: []const u8) Error![]const u8 {
    const text = try std.fmt.allocPrint(arena, "{t}.{s}", .{ store, key });
    for (text[@tagName(store).len + 1 ..]) |*c| {
        if (c.* < 0x20 or std.mem.indexOfScalar(u8, "<>:\"/\\|?*", c.*) != null) c.* = '_';
    }
    return text;
}

/// A known game has the same id in every store.
fn install(arena: std.mem.Allocator, io: std.Io, f: Found, places: Places) Error!W.Install {
    const k = f.known;
    var anticheat: []W.AntiCheat = &.{};
    if (f.anticheat) |a| anticheat = try arena.dupe(W.AntiCheat, &.{.{ .id = .from(@tagName(a)), .label = .from(a.label()), .file = .from("Wraith's list of Steam games") }});
    return .{
        .id = .from(if (k) |g| g.id else try idOf(arena, f.store, f.key)),
        .store = .from(@tagName(f.store)),
        .name = .from(f.name orelse if (k) |g| g.label else null),
        .dir = .from(f.dir),
        .launch = try plan(arena, io, f, places),
        .game = .from(if (k) |g| g.id else null),
        .build = .from(f.build),
        .lastPlayed = .from(f.last_played),
        .added = f.added,
        .anticheat = .from(anticheat),
    };
}

/// How to start it: a configured launcher, the store, its own launcher, then its exe.
pub fn plan(arena: std.mem.Allocator, io: std.Io, f: Found, places: Places) Error!W.Launch {
    // The store's exe is the best guess at the game, unless it's known
    const game_exe = if (f.known) |k| try std.fs.path.join(arena, &.{ f.dir, k.hook }) else f.exe;
    const start: W.Start = start: {
        if (try launchers.setUpFor(arena, io, places, f)) |exe| break :start startExe(exe);
        switch (f.store) {
            .steam => break :start startStore(try std.fmt.allocPrint(arena, "steam://rungameid/{s}", .{f.key})),
            .epic => break :start startStore(try std.fmt.allocPrint(arena, "com.epicgames.launcher://apps/{s}?action=launch&silent=true", .{f.start_key orelse f.key})),
            // Packaged apps start through the shell, with an id the config doesn't have
            .xbox => break :start start_none,
            .gog, .itch, .local => {},
        }
        if (f.known) |k| if (k.boot) |boot| break :start startExe(try std.fs.path.join(arena, &.{ f.dir, boot }));
        break :start if (game_exe orelse f.exe) |exe| startExe(exe) else start_none;
    };
    return .{ .start = start, .gameExe = .from(game_exe) };
}

pub fn startExe(exe: []const u8) W.Start {
    return .of(.{ .exe = .from(exe) });
}

pub fn startStore(link: []const u8) W.Start {
    return .of(.{ .store = .from(link) });
}

pub const start_none: W.Start = .of(.none);

/// The exe that starts it, if an exe does.
pub fn exeOf(s: W.Start) ?[]const u8 {
    return switch (s.get() orelse return null) {
        .exe => |exe| exe.slice(),
        else => null,
    };
}

/// It starts the game itself, else something else does, and the game's waited for.
pub fn startsGame(l: W.Launch) bool {
    const exe = exeOf(l.start) orelse return false;
    return if (l.gameExe.optional()) |g| os.path.same(exe, g) else false;
}

/// Uses the player's exe as the game. It only replaces what gets started if that was the game itself.
pub fn withPick(l: W.Launch, pick: ?[]const u8) W.Launch {
    const p = pick orelse return l;
    if (startsGame(l)) return .{ .start = startExe(p), .gameExe = .from(p) };
    // Picking the launcher is a pick from before it was known
    if (exeOf(l.start)) |exe| if (l.gameExe.optional() != null and os.path.same(exe, p)) return l;
    return .{ .start = l.start, .gameExe = .from(p) };
}

/// The game's exe started itself, whatever the store would do. Null if which that is isn't known.
pub fn byExe(l: W.Launch, pick: ?[]const u8) ?W.Launch {
    const exe = pick orelse l.gameExe.optional() orelse return null;
    return .{ .start = startExe(exe), .gameExe = .from(exe) };
}

const tests = struct {
    test "a pick replaces the start only if that's the game" {
        const testing = std.testing;
        const direct: W.Launch = .{ .start = startExe("D:\\g\\game.exe"), .gameExe = .from("D:\\g\\game.exe") };
        try testing.expect(startsGame(direct));
        const picked = withPick(direct, "D:\\g\\bin\\real.exe");
        try testing.expectEqualStrings("D:\\g\\bin\\real.exe", exeOf(picked.start).?);
        try testing.expectEqualStrings("D:\\g\\bin\\real.exe", picked.gameExe.optional().?);

        const boots: W.Launch = .{ .start = startExe("D:\\g\\boot\\boot.exe"), .gameExe = .from("D:\\g\\game\\game.exe") };
        try testing.expect(!startsGame(boots));
        try testing.expectEqualStrings("D:\\g\\game\\game.exe", withPick(boots, "d:\\G\\boot\\BOOT.exe").gameExe.optional().?);
        const other = withPick(boots, "D:\\g\\game\\game_dx9.exe");
        try testing.expectEqualStrings("D:\\g\\boot\\boot.exe", exeOf(other.start).?);
        try testing.expectEqualStrings("D:\\g\\game\\game_dx9.exe", other.gameExe.optional().?);

        const store: W.Launch = .{ .start = startStore("steam://rungameid/1"), .gameExe = .empty };
        try testing.expectEqualStrings("D:\\g\\x.exe", withPick(store, "D:\\g\\x.exe").gameExe.optional().?);
        try testing.expectEqual(null, withPick(store, null).gameExe.optional());
        try testing.expect(!startsGame(withPick(store, "D:\\g\\x.exe")));
        try testing.expect(startsGame(byExe(store, "D:\\g\\x.exe").?));
        try testing.expect(byExe(store, null) == null);
    }
};

test {
    _ = tests;
    _ = catalog;
    _ = steam;
    _ = vdf;
    _ = added;
    _ = @import("tests.zig");
}
