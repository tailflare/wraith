//! Store detection against fake folders.

const std = @import("std");
const testing = std.testing;
const stores = @import("root.zig");
const steam = @import("steam.zig");
const epic = @import("epic.zig");
const xbox = @import("xbox.zig");
const installers = @import("installers.zig");
const W = @import("wraith").Wraith;

const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,
    state: std.heap.ArenaAllocator,

    fn init() !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator), .state = .init(testing.allocator) };
    }

    fn deinit(t: *Tree) void {
        t.state.deinit();
        testing.allocator.free(t.root);
        t.tmp.cleanup();
    }

    fn arena(t: *Tree) std.mem.Allocator {
        return t.state.allocator();
    }

    fn put(t: *Tree, sub_path: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |dir| try t.tmp.dir.createDirPath(testing.io, dir);
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = text });
    }

    fn path(t: *Tree, sub_path: []const u8) []const u8 {
        return std.fs.path.join(t.arena(), &.{ t.root, sub_path }) catch unreachable;
    }

    fn json(t: *Tree, sub_path: []const u8) []const u8 {
        return std.json.Stringify.valueAlloc(t.arena(), t.path(sub_path), .{}) catch unreachable;
    }

    /// Nothing from this PC.
    fn places(t: *Tree) stores.Places {
        return .{ .installs = &.{}, .roaming = t.path("none"), .local = t.path("none") };
    }

    fn identifyAt(t: *Tree, sub_path: []const u8) !W.Install {
        return stores.identify(t.arena(), testing.io, t.path(sub_path), t.places());
    }
};

test "added games" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    try tree.put("Mine\\Odd Game\\odd.exe", "");
    var places = tree.places();
    places.added = tree.path("settings\\games.zon");

    const exe = tree.path("Mine\\Odd Game\\odd.exe");
    const result = try stores.add(a, testing.io, exe, places);
    try testing.expect(result.new);
    const g = result.install;
    try testing.expect(g.added);
    try testing.expectEqualStrings("Odd Game", g.name.optional().?);
    try testing.expectEqualStrings(exe, stores.exeOf(g.launch.start).?);
    try testing.expect(!(try stores.add(a, testing.io, exe, places)).new);
    const listed = for (try stores.discover(a, testing.io, places)) |d| {
        if (std.mem.eql(u8, d.id.slice(), g.id.slice())) break d;
    } else return error.TestNotListed;
    try testing.expect(listed.added);
    try testing.expectEqualStrings(exe, listed.launch.gameExe.optional().?);
    try testing.expectEqual(null, listed.game.optional());

    // Which of the site's it is, then none again
    for ([_]?[]const u8{ "odd-game", null }) |game| {
        try testing.expect(try stores.setGame(a, testing.io, g.id.slice(), game, places));
        for (try stores.discover(a, testing.io, places)) |d| {
            if (!std.mem.eql(u8, d.id.slice(), g.id.slice())) continue;
            if (game) |want| try testing.expectEqualStrings(want, d.game.optional().?) else try testing.expectEqual(null, d.game.optional());
            break;
        } else return error.TestNotListed;
    }
    try testing.expect(!try stores.setGame(a, testing.io, "local.other-1", "odd-game", places));

    try testing.expect(try stores.remove(a, testing.io, g.id.slice(), places));
    try testing.expect(!try stores.remove(a, testing.io, g.id.slice(), places));
    for (try stores.discover(a, testing.io, places)) |d| try testing.expect(!std.mem.eql(u8, d.id.slice(), g.id.slice()));
}

test "XIVLauncher" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    try tree.put("Steam\\steamapps\\appmanifest_39210.acf",
        \\"AppState" { "appid" "39210" "name" "FINAL FANTASY XIV Online" "installdir" "FINAL FANTASY XIV Online" }
    );
    try tree.put("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\game\\ffxiv_dx11.exe", "");
    try tree.put("Local\\XIVLauncher\\current\\XIVLauncher.exe", "");
    try tree.put("Roaming\\XIVLauncher\\launcherConfigV3.json", try std.fmt.allocPrint(a,
        \\{{"GamePath": {s}, "AutoStartSteam": false}}
    , .{tree.json("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\")}));
    var places = tree.places();
    places.roaming = tree.path("Roaming");
    places.local = tree.path("Local");

    const ffxiv = tree.path("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\game\\ffxiv_dx11.exe");
    const found = try stores.identify(a, testing.io, ffxiv, places);
    try testing.expectEqualStrings("ffxiv", found.id.slice());
    try testing.expectEqualStrings("steam", found.store.slice());
    const launcher = tree.path("Local\\XIVLauncher\\current\\XIVLauncher.exe");
    try testing.expectEqualStrings(launcher, stores.exeOf(found.launch.start).?);
    try testing.expectEqualStrings(ffxiv, found.launch.gameExe.optional().?);

    // Without its config it's not set up, so Steam starts it
    var without = places;
    without.roaming = tree.path("none");
    try testing.expect((try stores.identify(a, testing.io, ffxiv, without)).launch.start.tag == .store);

    // A copy only XIVLauncher knows is still FFXIV
    try tree.put("Roaming\\XIVLauncher\\launcherConfigV3.json", try std.fmt.allocPrint(a,
        \\{{"GamePath": {s}}}
    , .{tree.json("Mine\\FFXIV")}));
    try tree.put("Mine\\FFXIV\\game\\ffxiv_dx11.exe", "");
    const mine = try stores.identify(a, testing.io, tree.path("Mine\\FFXIV\\game\\ffxiv_dx11.exe"), places);
    try testing.expectEqualStrings("ffxiv", mine.id.slice());
    try testing.expectEqualStrings(launcher, stores.exeOf(mine.launch.start).?);
    // And the Steam copy isn't the one it starts any more
    try testing.expect((try stores.identify(a, testing.io, ffxiv, places)).launch.start.tag == .store);
}

test "known Steam game" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    try tree.put("Steam\\steamapps\\appmanifest_39210.acf",
        \\"AppState" { "appid" "39210" "name" "FINAL FANTASY XIV Online" "installdir" "FINAL FANTASY XIV Online" "buildid" "18234455" }
    );
    try tree.put("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\game\\ffxiv_dx11.exe", "");

    const found = try tree.identifyAt("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\game\\ffxiv_dx11.exe");
    try testing.expectEqualStrings("ffxiv", found.id.slice());
    try testing.expectEqualStrings("ffxiv", found.game.optional().?);
    try testing.expectEqualStrings("steam", found.store.slice());
    try testing.expectEqualStrings("steam:18234455", found.build.optional().?);
    try testing.expectEqualStrings("steam://rungameid/39210", found.launch.start.get().?.store.slice());
    try testing.expectEqualStrings(tree.path("Steam\\steamapps\\common\\FINAL FANTASY XIV Online\\game\\ffxiv_dx11.exe"), found.launch.gameExe.optional().?);

    var from_steam: std.ArrayList(stores.Found) = .empty;
    var places = tree.places();
    places.steam = tree.path("Steam");
    try steam.discover(a, testing.io, places, &from_steam);
    try testing.expectEqualStrings("ffxiv", from_steam.items[0].known.?.id);
}

test "known installer game" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    const ffxiv = &stores.known.games[0];
    const dir = tree.path("SquareEnix\\FINAL FANTASY XIV - A Realm Reborn");
    try tree.put("SquareEnix\\FINAL FANTASY XIV - A Realm Reborn\\boot\\ffxivboot.exe", "");
    const installs = [_]installers.Install{
        .{ .known = ffxiv, .dir = dir, .name = "FINAL FANTASY XIV ONLINE" },
        // Uninstalled, folder's gone
        .{ .known = ffxiv, .dir = tree.path("Gone") },
    };
    var places = tree.places();
    places.installs = &installs;

    const found = try stores.identify(a, testing.io, tree.path("SquareEnix\\FINAL FANTASY XIV - A Realm Reborn\\game\\ffxiv_dx11.exe"), places);
    try testing.expectEqualStrings("ffxiv", found.id.slice());
    try testing.expectEqualStrings("local", found.store.slice());
    try testing.expectEqualStrings(dir, found.dir.slice());
    // Starts from its launcher, and attaches to the game
    try testing.expectEqualStrings(tree.path("SquareEnix\\FINAL FANTASY XIV - A Realm Reborn\\boot\\ffxivboot.exe"), stores.exeOf(found.launch.start).?);
    try testing.expectEqualStrings(tree.path("SquareEnix\\FINAL FANTASY XIV - A Realm Reborn\\game\\ffxiv_dx11.exe"), found.launch.gameExe.optional().?);
    // Next to the folder, not in it
    try testing.expectEqual(null, (try stores.identify(a, testing.io, tree.path("SquareEnix\\other.exe"), places)).game.optional());

    const listed = try stores.discover(a, testing.io, places);
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("ffxiv", listed[0].id.slice());
    try testing.expectEqualStrings(stores.exeOf(found.launch.start).?, stores.exeOf(listed[0].launch.start).?);
    try testing.expectEqualStrings(found.launch.gameExe.optional().?, listed[0].launch.gameExe.optional().?);
}

test "local game ID" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const id = struct {
        fn of(arena: std.mem.Allocator, exe: []const u8) ![]const u8 {
            return stores.idOf(arena, .local, (try stores.local(arena, exe)).key);
        }
    }.of;
    // Don't change these, settings are saved under them
    try testing.expectEqualStrings("local.kai-51c185e4", try id(a, "C:\\Games\\Kai\\Kai.exe"));
    try testing.expectEqualStrings("local.kai-51c185e4", try id(a, "c:/games/kai/KAI.EXE"));
    try testing.expectEqualStrings("local.kai-51c185e4", try id(a, "\\\\?\\C:\\Games\\Kai\\kai.exe"));
    try testing.expect(!std.mem.eql(u8, "local.kai-51c185e4", try id(a, "C:\\Games\\Kai2\\kai.exe")));
}

test "Steam game ID" {
    var tree: Tree = try .init();
    defer tree.deinit();
    try tree.put("lib\\steamapps\\appmanifest_10.acf",
        \\"AppState" { "appid" "10" "name" "Other" "installdir" "Other" }
    );
    try tree.put("lib\\steamapps\\appmanifest_1245620.acf",
        \\"AppState"
        \\{
        \\    "appid"        "1245620"
        \\    "name"        "ELDEN RING"
        \\    "installdir"        "ELDEN RING"
        \\}
    );
    const found = try tree.identifyAt("lib\\steamapps\\common\\elden ring\\Game\\eldenring.exe");
    try testing.expectEqualStrings("steam.1245620", found.id.slice());
    try testing.expectEqualStrings("ELDEN RING", found.name.optional().?);
    try testing.expectEqualStrings(tree.path("lib\\steamapps\\common\\elden ring"), found.dir.slice());

    // No manifest for it, so it's local
    try testing.expectEqualStrings("local", (try tree.identifyAt("lib\\steamapps\\common\\Copied\\game.exe")).store.slice());
}

test "GOG game ID" {
    var tree: Tree = try .init();
    defer tree.deinit();
    try tree.put("Witcher\\goggame-1207664663.info",
        \\{"gameId": "1207664663", "rootGameId": "1207664643", "name": "Hearts of Stone"}
    );
    try tree.put("Witcher\\goggame-1207664643.info",
        \\{"gameId": "1207664643", "rootGameId": "1207664643", "name": "The Witcher 3"}
    );
    const found = try tree.identifyAt("Witcher\\bin\\x64\\witcher3.exe");
    try testing.expectEqualStrings("gog.1207664643", found.id.slice());
    try testing.expectEqualStrings("The Witcher 3", found.name.optional().?);
    try testing.expectEqualStrings(tree.path("Witcher"), found.dir.slice());
}

test "itch game ID" {
    var tree: Tree = try .init();
    defer tree.deinit();
    var gz: std.Io.Writer.Allocating = .init(tree.arena());
    var buf: [256]u8 = undefined;
    var raw: std.compress.flate.Compress.Raw = try .init(&gz.writer, &buf, .gzip);
    try raw.writer.writeAll(
        \\{"game": {"id": 107465, "title": "Celeste Classic", "url": "https://example.com/c"}, "files": []}
    );
    try raw.finish();
    try tree.put("itch\\apps\\celeste\\.itch\\receipt.json.gz", gz.written());

    const found = try tree.identifyAt("itch\\apps\\celeste\\bin\\celeste.exe");
    try testing.expectEqualStrings("itch.107465", found.id.slice());
    try testing.expectEqualStrings("Celeste Classic", found.name.optional().?);
    try testing.expectEqualStrings(tree.path("itch\\apps\\celeste"), found.dir.slice());
}

test "Epic game ID" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    try tree.put("manifests\\A1.item", try std.fmt.allocPrint(a,
        \\{{"CatalogNamespace": "cake", "AppName": "Sugar", "DisplayName": "Cake Game", "InstallLocation": {s}}}
    , .{tree.json("Epic\\Sugar")}));
    try tree.put("Copied\\.egstore\\B2.mancpn",
        \\{"FormatVersion": 0, "AppName": "Sugar", "CatalogNamespace": "cake"}
    );
    // An engine plugin's manifest points at the engine folder. Exes there aren't the plugin
    try tree.put("manifests\\C3.item", try std.fmt.allocPrint(a,
        \\{{"CatalogNamespace": "ue", "AppName": "Bridge", "bIsApplication": false, "HostInstallationGuid": "DC7C", "InstallLocation": {s}}}
    , .{tree.json("Epic\\UE_5.8")}));
    var places = tree.places();
    places.epic = tree.path("manifests");

    const installed = try stores.identify(a, testing.io, tree.path("Epic\\Sugar\\Bin\\cake.exe"), places);
    try testing.expectEqualStrings("epic.cake", installed.id.slice());
    try testing.expectEqualStrings("Cake Game", installed.name.optional().?);
    try testing.expectEqualStrings(tree.path("Epic\\Sugar"), installed.dir.slice());

    // Moved from where the launcher put it, but .egstore still says what it is
    const copied = try stores.identify(a, testing.io, tree.path("Copied\\cake.exe"), places);
    try testing.expectEqualStrings("epic.cake", copied.id.slice());
    try testing.expectEqualStrings("Cake Game", copied.name.optional().?);

    // A sibling folder with the same prefix isn't inside it
    try testing.expectEqualStrings("local", (try stores.identify(a, testing.io, tree.path("Epic\\Sugar2\\cake.exe"), places)).store.slice());
    try testing.expectEqualStrings("local", (try stores.identify(a, testing.io, tree.path("Epic\\UE_5.8\\Engine\\editor.exe"), places)).store.slice());
}

test "an exe under an Xbox game's folder is GDK, others aren't" {
    var tree: Tree = try .init();
    defer tree.deinit();
    try tree.put("XboxGames\\Halo\\Content\\MicrosoftGame.config", "<Game/>");
    try tree.put("Other\\game.exe", "");
    try testing.expect(stores.isGdk(testing.io, tree.path("XboxGames\\Halo\\Content\\Halo\\Binaries\\WinGDK\\halo.exe")));
    try testing.expect(!stores.isGdk(testing.io, tree.path("Other\\game.exe")));
}

test "Xbox game ID" {
    var tree: Tree = try .init();
    defer tree.deinit();
    try tree.put("XboxGames\\Halo\\Content\\MicrosoftGame.config",
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<Game configVersion="1">
        \\  <IdentityExtra Name="not this"/>
        \\  <Identity
        \\    Version="1.0.0.0" Name="Microsoft.Halo" Publisher="CN=Microsoft"/>
        \\  <ShellVisuals DefaultDisplayName="Halo &amp; Friends" PublisherDisplayName="Xbox"/>
        \\</Game>
    );
    const found = try tree.identifyAt("XboxGames\\Halo\\Content\\halo.exe");
    try testing.expectEqualStrings("xbox.Microsoft.Halo", found.id.slice());
    try testing.expectEqualStrings("Halo & Friends", found.name.optional().?);
    try testing.expect(found.launch.start.tag == .none);
}

test "store launches" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const io = testing.io;
    try testing.expectEqualStrings("steam://rungameid/1245620", (try stores.plan(a, io, .{ .store = .steam, .key = "1245620", .dir = "D:\\x" }, .{})).start.get().?.store.slice());
    try testing.expectEqualStrings("com.epicgames.launcher://apps/Sugar?action=launch&silent=true", (try stores.plan(a, io, .{ .store = .epic, .key = "cake", .start_key = "Sugar", .dir = "D:\\x" }, .{})).start.get().?.store.slice());
    try testing.expectEqualStrings("D:\\x\\x.exe", (try stores.plan(a, io, .{ .store = .gog, .key = "1", .dir = "D:\\x", .exe = "D:\\x\\x.exe" }, .{})).start.get().?.exe.slice());
    const xbox_game = try stores.plan(a, io, .{ .store = .xbox, .key = "A", .dir = "D:\\x", .exe = "D:\\x\\x.exe" }, .{});
    try testing.expect(xbox_game.start.tag == .none);
    try testing.expectEqualStrings("D:\\x\\x.exe", xbox_game.gameExe.optional().?);
}

test "Steam discover" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    try tree.put("Steam\\steamapps\\libraryfolders.vdf", try std.fmt.allocPrint(a,
        \\"libraryfolders" {{ "0" {{ "path" "x" }} "1" {{ "path" {s} }} }}
    , .{tree.json("Library2")}));
    try tree.put("Steam\\steamapps\\appmanifest_10.acf",
        \\"AppState" { "appid" "10" "name" "Counter-Strike" "installdir" "Half-Life" "LastPlayed" "1794630414" }
    );
    try tree.put("Steam\\steamapps\\common\\Half-Life\\hl.exe", "");
    // A tool, and a game whose folder is gone
    try tree.put("Steam\\steamapps\\appmanifest_228980.acf",
        \\"AppState" { "appid" "228980" "name" "Steamworks Common Redistributables" "installdir" "Steamworks Shared" }
    );
    try tree.put("Steam\\steamapps\\common\\Steamworks Shared\\x", "");
    try tree.put("Steam\\steamapps\\appmanifest_20.acf",
        \\"AppState" { "appid" "20" "name" "Gone" "installdir" "Gone" }
    );
    try tree.put("Library2\\steamapps\\appmanifest_1245620.acf",
        \\"AppState" { "appid" "1245620" "name" "ELDEN RING" "installdir" "ELDEN RING" }
    );
    try tree.put("Library2\\steamapps\\common\\ELDEN RING\\Game\\eldenring.exe", "");

    var places = tree.places();
    places.steam = tree.path("Steam");
    var found: std.ArrayList(stores.Found) = .empty;
    try steam.discover(a, testing.io, places, &found);
    try testing.expectEqual(2, found.items.len);
    try testing.expectEqualStrings("10", found.items[0].key);
    try testing.expectEqualStrings("1245620", found.items[1].key);
    try testing.expectEqual(1794630414, found.items[0].last_played);
    try testing.expectEqual(null, found.items[1].last_played);
    // VAC comes with Steam, so games that use it are tagged
    try testing.expectEqual(.vac, found.items[0].anticheat);
    try testing.expectEqual(null, found.items[1].anticheat);
    const identified = try tree.identifyAt("Library2\\steamapps\\common\\ELDEN RING\\Game\\eldenring.exe");
    try testing.expectEqualStrings("steam.1245620", identified.id.slice());
    try testing.expectEqualStrings(identified.dir.slice(), found.items[1].dir);

    // Through the top, the store's tag is the install's anti-cheat
    const all = try stores.discover(a, testing.io, places);
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("vac", all[0].anticheat.slice()[0].id.slice());
}

test "Epic discover" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    const sugar = tree.json("Epic\\Sugar");
    try tree.put("manifests\\A1.item", try std.fmt.allocPrint(a,
        \\{{"CatalogNamespace": "cake", "AppName": "Sugar", "DisplayName": "Cake Game", "InstallLocation": {s}, "LaunchExecutable": "Bin/cake.exe"}}
    , .{sugar}));
    try tree.put("manifests\\C3.item", try std.fmt.allocPrint(a,
        \\{{"CatalogNamespace": "ue", "AppName": "Bridge", "bIsApplication": false, "InstallLocation": {s}}}
    , .{sugar}));
    try tree.put("Epic\\Sugar\\Bin\\cake.exe", "");

    var found: std.ArrayList(stores.Found) = .empty;
    try epic.discover(a, testing.io, .{ .epic = tree.path("manifests") }, &found);
    try testing.expectEqual(1, found.items.len);
    try testing.expectEqualStrings("cake", found.items[0].key);
    try testing.expectEqualStrings("Sugar", found.items[0].start_key.?);
    try testing.expectEqualStrings(tree.path("Epic\\Sugar\\Bin/cake.exe"), found.items[0].exe.?);
}

test "an Epic game's picture is the one its launcher's catalog names, the shape asked for first" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    for ([_][2][]const u8{ .{ "cake", "one" }, .{ "pie", "two" }, .{ "tart", "three" } }) |x| {
        try tree.put(try std.fmt.allocPrint(a, "Data\\Manifests\\{s}.item", .{x[0]}), try std.fmt.allocPrint(a,
            \\{{"CatalogNamespace": "{s}", "CatalogItemId": "{s}", "AppName": "App", "InstallLocation": "C:\\\\Games"}}
        , .{ x[0], x[1] }));
    }
    const catalog =
        \\[{"id": "dlc", "namespace": "cake", "keyImages": [{"type": "DieselGameBoxTall", "url": "https://example.com/dlc", "md5": "00000000000000000000000000000000"}]},
        \\ {"id": "one", "namespace": "cake", "keyImages": [
        \\  {"type": "DieselGameBox", "url": "https://example.com/wide", "md5": "0123456789ABCDEF0123456789abcdef"},
        \\  {"type": "DieselGameBoxTall", "url": "https://example.com/tall", "md5": "11111111111111111111111111111111"}]},
        \\ {"id": "two", "namespace": "pie", "keyImages": [
        \\  {"type": "DieselGameBoxTall", "url": "C:\\\\example.jpg", "md5": "11111111111111111111111111111111"},
        \\  {"type": "DieselGameBox", "url": "https://example.com/pie", "md5": "22222222222222222222222222222222"}]}]
    ;
    const encoder = std.base64.standard.Encoder;
    try tree.put("Data\\Catalog\\catcache.bin", encoder.encode(try a.alloc(u8, encoder.calcSize(catalog.len)), catalog));
    const places: stores.Places = .{ .epic = tree.path("Data\\Manifests") };

    const wide = (try epic.art(a, testing.io, places, "cake", .wide)).?;
    try testing.expectEqualStrings("https://example.com/wide", wide.url);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", wide.md5);
    try testing.expectEqualStrings("https://example.com/tall", (try epic.art(a, testing.io, places, "cake", .tall)).?.url);
    try testing.expectEqualStrings("https://example.com/pie", (try epic.art(a, testing.io, places, "pie", .tall)).?.url);
    try testing.expectEqual(null, try epic.art(a, testing.io, places, "tart", .tall));
    try testing.expectEqual(null, try epic.art(a, testing.io, places, "other", .tall));
}

test "Xbox discover" {
    var tree: Tree = try .init();
    defer tree.deinit();
    const a = tree.arena();
    // RGBX, 1 folder: "Games\Xbox"
    var root: std.ArrayList(u8) = .empty;
    try root.appendSlice(a, "RGBX\x01\x00\x00\x00");
    for (std.unicode.utf8ToUtf16LeStringLiteral("Games\\Xbox")) |c| try root.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, c)));
    try root.appendSlice(a, "\x00\x00");
    try tree.put(".GamingRoot", root.items);
    try tree.put("Games\\Xbox\\Halo\\Content\\MicrosoftGame.config",
        \\<Game><Identity Name="Microsoft.Halo"/><ExecutableList><Executable Name="bin\halo.exe" Id="Game"/></ExecutableList></Game>
    );
    try tree.put("Games\\Xbox\\Empty\\readme.txt", "");

    var found: std.ArrayList(stores.Found) = .empty;
    try xbox.discover(a, testing.io, .{ .drives = &.{tree.root} }, &found);
    try testing.expectEqual(1, found.items.len);
    try testing.expectEqualStrings("Microsoft.Halo", found.items[0].key);
    try testing.expectEqualStrings(tree.path("Games\\Xbox\\Halo\\Content\\bin\\halo.exe"), found.items[0].exe.?);
}
