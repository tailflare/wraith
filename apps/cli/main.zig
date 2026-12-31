//! `wraith`: the command line. Each command asks this user's daemon, starting it if it isn't running.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const core = @import("shared_core");
const link = @import("shared_link");
const shared_commands = @import("shared_commands");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const build_info = @import("build_info");
const resources = @import("shared_resources");
const Code = @import("code.zig");
const Sdk = @import("sdk.zig");
const Repo = @import("repo.zig");
const New = @import("new.zig");
const GameIds = @import("game_ids.zig");

const C = shared_commands.Commands;
const W = wraith.Wraith;

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("shared_core");
}

const usage_text =
    \\Usage: wraith [--wraith <checkout or exe>] [--quiet] <command>
    \\
    \\  sessions                   List attached games
    \\  processes [--all]          List running processes, likely games starred. --all
    \\                             includes ones without a window
    \\  inject <pid|exe> [--console]
    \\                             Attach to a running process, or reload if attached
    \\  launch [--console] <exe> [args...]
    \\                             Start an exe with Wraith attached
    \\  watch [--console] <exe|folder>
    \\                             Wait for a game to start, then attach
    \\  games [add <exe>|remove <id>|exes <id>]
    \\                             List installed games, add or remove one, or list
    \\                             a game's exes
    \\  games [site|link <id> <game>|unlink <id>]
    \\                             List wraith.io's games, or say which of them one
    \\                             you added is
    \\  play <id> [--exe <path>] [--console] [--ignore-anticheat]
    \\       [--plugins site|builtin] [--without-wraith]
    \\                             Start an installed game with Wraith attached, and with only
    \\                             plugins from wraith.io or built-in ones if asked. With --exe it's
    \\                             by that one of its exes, not through its store
    \\  attach <id> [--exe <path>] [--console] [--ignore-anticheat]
    \\                             Attach to an installed game that's running
    \\  proxy [add|remove] <exe> [--as <dll>] [--ignore-anticheat]
    \\                             A DLL beside the game that loads Wraith on every launch.
    \\                             Can be version, winmm, dinput8, dsound or winhttp
    \\  proxy playing <id> [on|off]
    \\                             Whether an installed game starts with one that's only
    \\                             there while it's played
    \\  proxy allow <exe>          Let you add files beside a game that only administrators
    \\                             can, as proxies need. Windows asks first
    \\  unload <pid>               Detach from a game
    \\  reload <pid>               Detach and attach again with the latest build
    \\  plugins <pid> [reload]     List a game's plugins, or start them all again from
    \\                             their newest files
    \\  plugin <game> <id> on|off  Turn a plugin on or off in a game, by its id or the pid
    \\                             of one running, saved and at once where it's running
    \\  plugin <pid> <id> reload   Start a plugin again from its newest files, with what
    \\                             needs it
    \\  usage <pid> [--reset]      Show memory and timings, or reset the timings
    \\  dump <pid> <file.dmp>      Save a minidump of any process
    \\  code sig [--min <n>] [--max <n>] [--fixed <n>] <exe> <address>...
    \\                             Find the shortest unique signature for each address.
    \\                             Addresses are hex or like game.exe+0x10. Set the min (3)
    \\                             and max (256) bytes, and how many can't be wildcards (0)
    \\                             Says too which C++ class's table it is or is in
    \\  code str <exe> <text>...   Find the code that uses each text, for Str("...")
    \\  code find <exe> <location>...
    \\                             Find locations, like 'Sig("48 8B ??", Rip)'
    \\  code check [--shorter] <folder> <exe>...
    \\                             Check every location in a folder's .skry and .wrs files
    \\                             against each exe. --shorter suggests shorter signatures
    \\  new [<folder>] [--lang zig|c|cpp|rust|cs] [--name <Name>] [--title <text>]
    \\      [--author <text>] [--owner <name>] [--build zig|cmake] [--runtime aot|clr] [--game <id or exe>]
    \\      [--engine <id>] [--arch x64|x86|both] [--yes]
    \\                             Make a plugin project, asking for what isn't given.
    \\                             --engine makes it for every game on that engine.
    \\                             --yes asks nothing
    \\  update-game-ids [<folder>]
    \\                             Add every id wraith.io has for the games in plugin.skry
    \\  sdk [<folder>]             Generate a plugin's .wraith folder from the Wraith SDK
    \\  build [--debug] [<folder>] Build a plugin into its dist folder
    \\  pack [<folder>]            Build a plugin for release and pack it into a .wrp here
    \\  publish [--oidc|--simulate] [--site <url>] [<folder>]
    \\                             Pack a plugin and upload it as a draft, to publish on the
    \\                             site. Sign in first. --oidc publishes from GitHub Actions,
    \\                             with id-token: write. --simulate only builds and packs
    \\  publish --repo <folder> [--key <file>] [<folder>]
    \\                             Pack a plugin into your own repository, signed if it
    \\                             has a key
    \\                             sdk, build, pack and publish take --fork <id>=<folder or
    \\                             .skb>, to build against that copy of a dependency
    \\  dev [add|remove <folder>]  Load plugins straight from where you build them
    \\  dev on|off <folder>        Load the plugins in a dev folder, or not
    \\  dev reload [<id>] on|off   Whether dev plugins, or one, reload as they're rebuilt
    \\  dev use <id> installed|dev Load a plugin's installed or built-in copy in place of
    \\                             its dev build, or the dev build again
    \\  path [on|off]              Add wraith to your PATH
    \\  startup [on|off]           Start Wraith with Windows
    \\  available [--game <id>]    List the plugins you can install, or those for a game
    \\  install <id>[@<version>]|<file.wrp> [--repo <url or folder>]
    \\                             Install a plugin and what it needs. --repo picks which
    \\                             repository it's from
    \\  uninstall <id>             Uninstall a plugin you installed, and what needs it
    \\  update [<id>]              Update a plugin, or your plugins and then Wraith
    \\  repo [add|remove <url or folder>]
    \\                             List where plugins come from, or add or remove one
    \\  repo key <file>            Make a key to sign a repository of your own with
    \\  early-access [on|off]      Get Wraith's releases before everyone does
    \\  account                    Who's signed in on this PC
    \\  sign-in                    Sign in on the site, in the browser
    \\  sign-out                   Sign this PC out, here and on the site
    \\  stop                       Stop Wraith and detach from all games
    \\  --version
    \\  --zig-version              The Zig Wraith was built with
    \\  --wraith <checkout or exe> Run that Wraith instead. Goes first
    \\  --quiet                    Only print errors
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const a = init.arena.allocator();
    const all = try init.minimal.args.toSlice(a);
    const quiet = all.len > 1 and std.mem.eql(u8, all[1], "--quiet");
    const args = if (quiet) all[1..] else all;
    var buf: [4096]u8 = undefined;
    // Streams, as others may write to the same file before and after
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    var nowhere: std.Io.Writer.Discarding = .init(&.{});
    const out = if (quiet) &nowhere.writer else &stdout.interface;
    defer out.flush() catch {};
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    const wrong = &stderr.interface;
    if (args.len < 2) {
        try out.print("{s}\nWraith {s}. {s}", .{ resources.logo_txt, build_info.version, usage_text });
        return 0;
    }
    if (std.mem.eql(u8, args[1], "--version")) {
        try out.print("{s}\n", .{build_info.version});
        return 0;
    }
    if (std.mem.eql(u8, args[1], "--zig-version")) {
        try out.print("{s}\n", .{@import("builtin").zig_version_string});
        return 0;
    }
    if (std.mem.eql(u8, args[1], "code")) {
        const code: Code = .{ .a = a, .io = init.io, .out = out, .wrong = wrong };
        const good = code.run(args[2..]) catch |err| {
            if (err == error.Usage) try wrong.writeAll(usage_text) else try wrong.print("failed: {t}\n", .{err});
            return if (err == error.Usage) 2 else 1;
        };
        return if (good) 0 else 1;
    }
    const making = std.mem.eql(u8, args[1], "new");
    const doing = std.meta.stringToEnum(Sdk.Doing, args[1]);
    if (making or doing != null) {
        const api = try core.Unit.init(a);
        const sdk: Sdk = .{ .a = a, .io = init.io, .out = out, .wrong = wrong, .api = &api };
        const good = (if (making) New.run(sdk, args[2..]) else sdk.run(args[2..], doing.?)) catch |err| {
            if (err == error.Usage) try wrong.writeAll(usage_text) else try wrong.print("failed: {t}\n", .{err});
            return if (err == error.Usage) 2 else 1;
        };
        return if (good) 0 else 1;
    }
    if (std.mem.eql(u8, args[1], "update-game-ids")) {
        const api = try core.Unit.init(a);
        const sdk: Sdk = .{ .a = a, .io = init.io, .out = out, .wrong = wrong, .api = &api };
        const good = GameIds.run(sdk, args[2..]) catch |err| {
            if (err == error.Usage) try wrong.writeAll(usage_text) else try wrong.print("failed: {t}\n", .{err});
            return if (err == error.Usage) 2 else 1;
        };
        return if (good) 0 else 1;
    }
    if (args.len > 2 and std.mem.eql(u8, args[1], "repo") and std.mem.eql(u8, args[2], "key")) {
        if (args.len != 4) {
            try wrong.writeAll(usage_text);
            return 2;
        }
        return if (try Repo.makeKey(init.io, out, wrong, args[3])) 0 else 1;
    }
    const command = commands.get(args[1]) orelse {
        try wrong.writeAll(usage_text);
        return 2;
    };

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const runtime: rt.Runtime = .from(try skry_rt.Runtime.create(gpa));
    defer runtime.drop();
    defer skry_rt.letGo();
    var unit = try shared_commands.unit(gpa);
    defer unit.deinit();
    // A stop needn't start one
    const stopping = command == stop;
    const found = reach(gpa, !stopping) catch |err| {
        try wrong.print("can't reach the daemon: {t}\n", .{err});
        return 1;
    };
    var conn = found orelse {
        try out.writeAll("The daemon isn't running.\n");
        return 0;
    };
    const daemon_pid = conn.serverPid();
    const line = core.Line.create(gpa, io, runtime, conn, &unit) catch |err| {
        var c = conn;
        c.deinit();
        return err;
    };
    defer line.destroy();
    const pair = try line.peer.client(unit.decl("Wraith.Commands.Daemon"));
    const daemon: C.Daemon = .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) };
    try line.start();

    const cli: Cli = .{ .io = io, .arena = a, .runtime = runtime, .daemon = daemon, .daemon_pid = daemon_pid, .out = out };
    command(cli, args[2..]) catch |err| switch (err) {
        error.Usage => {
            try wrong.writeAll(usage_text);
            return 2;
        },
        else => {
            const why = rt.explanation(runtime, err);
            if (why.len > 0) try wrong.print("{s}\n", .{why}) else try wrong.print("failed: {t}\n", .{err});
            return 1;
        },
    };
    return 0;
}

/// The daemon, started first if `start` and it isn't running.
fn reach(gpa: std.mem.Allocator, start: bool) !?os.pipe.Connection {
    if (!start) return core.daemon.find(gpa);
    return try core.daemon.connect(gpa);
}

const Cli = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    runtime: rt.Runtime,
    daemon: C.Daemon,
    daemon_pid: ?u32,
    out: *std.Io.Writer,

    fn await(c: Cli, p: anytype) rt.Awaited(@TypeOf(p), error{Canceled}) {
        return rt.await(c.io, p);
    }

    /// A path whole, from where this was run, as the daemon runs elsewhere.
    fn whole(c: Cli, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(c.io, path, c.arena) catch |err| switch (err) {
            error.FileNotFound => rt.explain(c.runtime, error.NotFound, "{s} doesn't exist", .{path}),
            else => err,
        };
    }

    /// A repository's address. A folder from where this was run is made whole, if it's there.
    fn address(c: Cli, text: []const u8) ![]const u8 {
        if (std.mem.find(u8, text, "://") != null or std.mem.eql(u8, text, "wraith.io")) return text;
        return c.wholeIfThere(text);
    }

    fn wholeIfThere(c: Cli, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(c.io, path, c.arena) catch |err| if (err == error.OutOfMemory) err else path;
    }
};

const Command = *const fn (c: Cli, args: []const []const u8) anyerror!void;

const commands: std.StaticStringMap(Command) = .initComptime(.{
    .{ "sessions", sessions },
    .{ "processes", processes },
    .{ "inject", inject },
    .{ "launch", launch },
    .{ "watch", watch },
    .{ "games", games },
    .{ "play", play },
    .{ "attach", attach },
    .{ "proxy", proxy },
    .{ "unload", unload },
    .{ "reload", reload },
    .{ "plugins", plugins },
    .{ "usage", usage },
    .{ "dump", dump },
    .{ "plugin", plugin },
    .{ "dev", dev },
    .{ "path", onPath },
    .{ "startup", startup },
    .{ "stop", stop },
    .{ "update", update },
    .{ "early-access", earlyAccess },
    .{ "available", available },
    .{ "install", installPlugin },
    .{ "uninstall", uninstallPlugin },
    .{ "repo", repo },
    .{ "account", account },
    .{ "sign-in", signIn },
    .{ "sign-out", signOut },
});

/// The game `arg` is: its id, or the pid of one running Wraith.
fn gameOf(c: Cli, arg: []const u8) ![]const u8 {
    const pid = std.fmt.parseInt(u32, arg, 10) catch return arg;
    for ((try c.await(c.daemon.sessions()))) |x| if (x.pid == pid) return c.arena.dupe(u8, x.install.id.slice());
    return rt.explain(c.runtime, error.NotFound, "Wraith isn't in {d}", .{pid});
}

fn pidArg(args: []const []const u8, i: usize) error{Usage}!u32 {
    if (i >= args.len) return error.Usage;
    return std.fmt.parseInt(u32, args[i], 10) catch error.Usage;
}

fn sessions(c: Cli, args: []const []const u8) !void {
    if (args.len != 0) return error.Usage;
    const list = try c.await(c.daemon.sessions());
    if (list.len == 0) return c.out.writeAll("Not attached to any games.\n");
    for (list) |s| {
        const install = s.install;
        try c.out.print("{d:>6}  {t}  {s}  {s}\n", .{ s.pid, s.arch, install.name.optional() orelse install.id.slice(), s.exe.slice() });
    }
}

fn inject(c: Cli, args: []const []const u8) !void {
    if (args.len < 1) return error.Usage;
    var console = false;
    var from: ?link.Link.PluginsFrom = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--console")) {
            console = true;
        } else if (std.mem.eql(u8, args[i], "--plugins") and i + 1 < args.len) {
            i += 1;
            from = std.meta.stringToEnum(link.Link.PluginsFrom, args[i]) orelse return error.Usage;
        } else return error.Usage;
    }
    const in = try c.await(c.daemon.inject(args[0], console, from));
    try c.out.print("{s} {d} ({t}).\n", .{ if (in.reloaded) "Reloaded" else "Attached to", in.pid, in.arch });
}

fn processes(c: Cli, args: []const []const u8) !void {
    const all = args.len == 1 and std.mem.eql(u8, args[0], "--all");
    if (args.len != 0 and !all) return error.Usage;
    const system = try c.await(c.daemon.anticheat());
    for (system) |a| try c.out.print("Anti-cheat running: {s} ({s})\n", .{ a.label.slice(), a.file.slice() });
    const list = try c.await(c.daemon.processes(all));
    for (list) |p| {
        try c.out.print("{s} {d: >6}  {s: <3}  {s}", .{ if (p.likely) "*" else " ", p.pid, if (p.arch.get()) |a| @tagName(a) else "?", p.name.slice() });
        if (p.title.optional()) |t| if (t.len != 0) try c.out.print("  \"{s}\"", .{t});
        if (p.engine.get()) |e| try c.out.print("  {s}", .{e.label.slice()});
        for (p.anticheat.slice()) |a| try c.out.print("  {s}", .{a.label.slice()});
        for (p.clues.slice()) |clue| try c.out.print("  {s}", .{clue.slice()});
        try c.out.writeAll("\n");
    }
}

/// `--console` first, if it's there, so what follows can be anything.
fn consoleFirst(args: []const []const u8) struct { bool, []const []const u8 } {
    const console = args.len > 0 and std.mem.eql(u8, args[0], "--console");
    return .{ console, if (console) args[1..] else args };
}

fn launch(c: Cli, all: []const []const u8) !void {
    const console, const args = consoleFirst(all);
    if (args.len < 1) return error.Usage;
    const exe = try c.whole(args[0]);
    const rest = try c.arena.alloc(wraith.skry.String, args.len - 1);
    for (args[1..], rest) |arg, *to| to.* = .from(arg);
    const in = try c.await(c.daemon.launch(exe, rest, console, .anywhere));
    try c.out.print("Started {d} ({t}) with Wraith attached.\n", .{ in.pid, in.arch });
}

fn watch(c: Cli, all: []const []const u8) !void {
    const console, const args = consoleFirst(all);
    if (args.len != 1) return error.Usage;
    // A bare name is an exe's, else it's a path
    const target = if (std.mem.indexOfAny(u8, args[0], "\\/") == null) args[0] else try c.whole(args[0]);
    try c.out.print("Waiting for {s} to start.\n", .{target});
    try c.out.flush();
    const in = try c.await(c.daemon.watch(target, console, .anywhere));
    try c.out.print("Attached to {d} ({t}).\n", .{ in.pid, in.arch });
}

fn games(c: Cli, args: []const []const u8) !void {
    if (args.len == 2 and std.mem.eql(u8, args[0], "add")) {
        const g = try c.await(c.daemon.addGame(try c.whole(args[1])));
        return c.out.print("{s}  {s}\n", .{ g.id.slice(), g.name.optional() orelse "" });
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "remove")) {
        try c.await(c.daemon.removeGame(args[1]));
        return c.out.writeAll("Removed.\n");
    }
    if (args.len == 1 and std.mem.eql(u8, args[0], "site")) {
        for (try c.await(c.daemon.siteGames())) |g| try c.out.print("{s}  {s}\n", .{ g.id.slice(), g.name.slice() });
        return;
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "link")) {
        try c.await(c.daemon.linkGame(args[1], args[2]));
        return c.out.writeAll("Linked.\n");
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "unlink")) {
        try c.await(c.daemon.linkGame(args[1], null));
        return c.out.writeAll("Unlinked.\n");
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "exes")) {
        const list = try c.await(c.daemon.exes(args[1]));
        for (list) |e| try c.out.print("{s}{s}\n", .{ e.path.slice(), if (e.store) "  (started by the store)" else "" });
        return;
    }
    if (args.len != 0) return error.Usage;
    const list = try c.await(c.daemon.games());
    if (list.len == 0) return c.out.writeAll("No games found.\n");
    for (list) |g| {
        try c.out.print("{s}  {s}\n", .{ g.id.slice(), g.name.optional() orelse "" });
        if (g.engine.get()) |e| try c.out.print("    engine: {s}{s}{s}\n", .{ e.label.slice(), if (e.version.len != 0) " " else "", e.version.slice() });
        if (g.arch.get()) |a| try c.out.print("    arch: {t}\n", .{a});
        for (g.anticheat.slice()) |a| try c.out.print("    anti-cheat: {s}\n", .{a.label.slice()});
    }
}

/// What follows `play` and `attach`.
const GameArgs = struct { id: []const u8, exe: ?[]const u8 = null, console: bool = false, anticheat: bool = false, plugins: ?link.Link.PluginsFrom = null, without: bool = false };

fn gameArgs(c: Cli, args: []const []const u8) !GameArgs {
    if (args.len < 1) return error.Usage;
    var g: GameArgs = .{ .id = args[0] };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--exe") and i + 1 < args.len) {
            i += 1;
            g.exe = try c.whole(args[i]);
        } else if (std.mem.eql(u8, args[i], "--console")) {
            g.console = true;
        } else if (std.mem.eql(u8, args[i], "--ignore-anticheat")) {
            g.anticheat = true;
        } else if (std.mem.eql(u8, args[i], "--plugins") and i + 1 < args.len) {
            i += 1;
            g.plugins = std.meta.stringToEnum(link.Link.PluginsFrom, args[i]) orelse return error.Usage;
        } else if (std.mem.eql(u8, args[i], "--without-wraith")) {
            g.without = true;
        } else return error.Usage;
    }
    return g;
}

fn play(c: Cli, args: []const []const u8) !void {
    const g = try gameArgs(c, args);
    try c.out.print("Starting {s}.\n", .{g.id});
    try c.out.flush();
    if (g.without) return c.await(c.daemon.playWithout(g.id, g.exe, g.exe != null, &.{}));
    try sayBlocked(c, g);
    const in = try c.await(c.daemon.play(g.id, g.exe, g.exe != null, g.console, g.anticheat, g.plugins orelse .anywhere));
    try c.out.print("Attached to {d} ({t}).\n", .{ in.pid, in.arch });
}

/// Says if its proxy can't be put in, so Wraith may get in late.
fn sayBlocked(c: Cli, g: GameArgs) !void {
    if (!try c.await(c.daemon.startsWithProxy(g.id))) return;
    const exe = g.exe orelse for (try c.await(c.daemon.games())) |x| {
        if (std.mem.eql(u8, x.id.slice(), g.id)) break x.launch.gameExe.optional() orelse return;
    } else return;
    if (!try c.await(c.daemon.proxyBlocked(exe))) return;
    try c.out.print("Only administrators can add files beside it, so Wraith may get in late. To allow it:\n  wraith proxy allow \"{s}\"\n", .{exe});
    try c.out.flush();
}

fn attach(c: Cli, args: []const []const u8) !void {
    const g = try gameArgs(c, args);
    if (g.plugins != null or g.without) return error.Usage;
    const in = try c.await(c.daemon.attach(g.id, g.exe, g.console, g.anticheat));
    try c.out.print("{s} {d} ({t}).\n", .{ if (in.reloaded) "Reloaded" else "Attached to", in.pid, in.arch });
}

fn proxy(c: Cli, args: []const []const u8) !void {
    if (args.len == 1) {
        const exe = try c.whole(args[0]);
        const there = (try c.await(c.daemon.proxy(exe))) orelse return c.out.print("No Wraith proxy beside {s}.\n", .{exe});
        return c.out.print("{t}.dll ({t}) beside {s}.\n", .{ there.dll, there.arch, exe });
    }
    if (args.len < 2) return error.Usage;
    if (std.mem.eql(u8, args[0], "playing")) {
        if (args.len == 2) return c.out.print("{s}\n", .{if (try c.await(c.daemon.startsWithProxy(args[1]))) "on" else "off"});
        const on = std.mem.eql(u8, args[2], "on");
        if (args.len != 3 or (!on and !std.mem.eql(u8, args[2], "off"))) return error.Usage;
        // So a wrong id is an error
        _ = try c.await(c.daemon.startsWithProxy(args[1]));
        try c.await(c.daemon.setStartsWithProxy(args[1], on));
        return c.out.print("{s}\n", .{if (on) "On." else "Off."});
    }
    const exe = try c.whole(args[1]);
    if (std.mem.eql(u8, args[0], "allow") and args.len == 2) {
        return c.out.writeAll(if (try c.await(c.daemon.allowProxy(exe))) "Allowed.\n" else "Not allowed.\n");
    }
    if (std.mem.eql(u8, args[0], "remove") and args.len == 2) {
        try c.await(c.daemon.removeProxy(exe));
        return c.out.writeAll("Removed.\n");
    }
    if (!std.mem.eql(u8, args[0], "add")) return error.Usage;
    var dll: ?link.Link.ProxyDll = null;
    var anticheat = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--as") and i + 1 < args.len) {
            i += 1;
            dll = std.meta.stringToEnum(link.Link.ProxyDll, std.mem.cutSuffix(u8, args[i], ".dll") orelse args[i]) orelse return error.Usage;
        } else if (std.mem.eql(u8, args[i], "--ignore-anticheat")) {
            anticheat = true;
        } else return error.Usage;
    }
    const put = try c.await(c.daemon.addProxy(exe, dll, anticheat));
    try c.out.print("Added {t}.dll ({t}) beside {s}.\n", .{ put.dll, put.arch, exe });
}

fn unload(c: Cli, args: []const []const u8) !void {
    if (args.len != 1) return error.Usage;
    try c.await(c.daemon.unload(try pidArg(args, 0)));
    try c.out.writeAll("Unloaded.\n");
}

fn reload(c: Cli, args: []const []const u8) !void {
    if (args.len != 1) return error.Usage;
    try c.await(c.daemon.reloadWraith(try pidArg(args, 0)));
    try c.out.writeAll("Reloaded.\n");
}

fn dump(c: Cli, args: []const []const u8) !void {
    if (args.len != 2) return error.Usage;
    // Not created yet, but its folder exists
    const path = try std.fs.path.join(c.arena, &.{ try c.whole(std.fs.path.dirname(args[1]) orelse "."), std.fs.path.basename(args[1]) });
    try c.await(c.daemon.dump(try pidArg(args, 0), path));
    try c.out.print("Saved to {s}\n", .{path});
}

fn plugins(c: Cli, args: []const []const u8) !void {
    if (args.len == 2 and std.mem.eql(u8, args[1], "reload")) {
        try c.await(c.daemon.reloadPlugins(try pidArg(args, 0), null));
        return c.out.writeAll("Reloading every plugin.\n");
    }
    if (args.len != 1) return error.Usage;
    const list = try c.await(c.daemon.plugins(try pidArg(args, 0)));
    for (list) |p| {
        try c.out.print("{s}  {s}  {t}  {t}{s}\n", .{ p.id.slice(), p.version.slice(), p.state, p.source, if (p.off) "  off" else "" });
        if (p.problem.optional()) |why| try c.out.print("    {s}\n", .{why});
    }
}

fn usage(c: Cli, args: []const []const u8) !void {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--reset")) {
        try c.await(c.daemon.resetTimings(try pidArg(args, 0)));
        return c.out.writeAll("Timings reset.\n");
    }
    if (args.len != 1) return error.Usage;
    const u = try c.await(c.daemon.usage(try pidArg(args, 0)));
    try c.out.print("The game is using {Bi:.1} of memory, {Bi:.1} at peak, {Bi:.1} private.\n\n", .{ u.process.workingSet, u.process.peakWorkingSet, u.process.privateBytes });
    try c.out.print("{s: <24}{s: <20}{s: >12}{s: >12}{s: >10}{s: >10}\n", .{ "Memory", "", "now", "most", "held", "made" });
    for (u.heaps.slice()) |h| try c.out.print("{s: <24}{s: <20}{Bi: >12.1}{Bi: >12.1}{d: >10}{d: >10}\n", .{ orElse(h.owner, "wraith"), h.name.slice(), h.liveBytes, h.peakBytes, h.liveAllocs, h.allocs });
    if (u.timings.len == 0) return;
    try c.out.print("\n{s: <24}{s: <20}{s: >12}{s: >12}{s: >10}{s: >10}\n", .{ "Time", "", "total", "longest", "last", "calls" });
    try timingsIn(c, u.timings.slice(), 0, 0);
}

/// The timings inside `within`, and inside each of those, indented by `depth`.
fn timingsIn(c: Cli, all: []const W.TimingUsage, within: u32, depth: usize) !void {
    for (all) |t| if (t.within == within) {
        // A plugin's own scopes are by the names it gave them
        const name = switch (t.kind) {
            .scope => orElse(t.name, "scope"),
            .task => orElse(t.name, "tasks"),
            .frame => orElse(t.name, "frames"),
            .show => "drawing",
            .plugin, .phase, .tool, .hook, .heap => t.name.slice(),
            .input => "input",
            _ => "?",
        };
        try c.out.print("{s: <24}", .{orElse(t.owner, "wraith")});
        try c.out.splatByteAll(' ', 2 * depth);
        try c.out.print("{s: <20}{d: >9.2} ms{d: >9.2} ms{d: >7.2} ms{d: >10}\n", .{ name, ms(t.total), ms(t.longest), ms(t.last), t.calls });
        if (t.id != 0) try timingsIn(c, all, t.id, depth + 1);
    };
}

fn orElse(text: wraith.skry.String, other: []const u8) []const u8 {
    return if (text.len == 0) other else text.slice();
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn plugin(c: Cli, args: []const []const u8) !void {
    if (args.len != 3) return error.Usage;
    if (std.mem.eql(u8, args[2], "reload")) {
        try c.await(c.daemon.reloadPlugins(try pidArg(args, 0), args[1]));
        return c.out.print("Reloading {s}.\n", .{args[1]});
    }
    const on = if (std.mem.eql(u8, args[2], "on")) true else if (std.mem.eql(u8, args[2], "off")) false else return error.Usage;
    try c.await(c.daemon.setPlugin(try gameOf(c, args[0]), args[1], on));
    try c.out.print("{s} {s}.\n", .{ args[1], if (on) "on" else "off" });
}

/// `on` or `off`, else null for neither.
fn onOff(args: []const []const u8) error{Usage}!?bool {
    if (args.len == 0) return null;
    if (args.len == 1 and std.mem.eql(u8, args[0], "on")) return true;
    if (args.len == 1 and std.mem.eql(u8, args[0], "off")) return false;
    return error.Usage;
}

fn onPath(c: Cli, args: []const []const u8) !void {
    const got = if (try onOff(args)) |on| try c.await(c.daemon.setCli(on)) else (try c.await(c.daemon.machine())).cli;
    try c.out.print("{s} is {s} your PATH.\n", .{ got.dir.slice(), if (got.onPath) "on" else "not on" });
}

fn startup(c: Cli, args: []const []const u8) !void {
    const got = if (try onOff(args)) |on| try c.await(c.daemon.setStartup(on)) else (try c.await(c.daemon.machine())).startup;
    try c.out.print("{s} with Windows: {s}\n", .{ if (got.on) "Starts" else "Doesn't start", got.command.slice() });
}

fn dev(c: Cli, args: []const []const u8) !void {
    if (args.len == 2 and std.mem.eql(u8, args[0], "reload")) {
        const on = (try onOff(args[1..])).?;
        try c.await(c.daemon.setDevReloads(on));
        return c.out.print("Dev plugins {s} as they're rebuilt.\n", .{if (on) "reload" else "don't reload"});
    }
    const machine = try c.await(c.daemon.machine());
    const list = if (args.len == 0)
        machine.dev.slice()
    else if (args.len == 3 and std.mem.eql(u8, args[0], "reload"))
        try c.await(c.daemon.setDevPluginReloads(args[1], (try onOff(args[2..])).?))
    else if (args.len == 3 and std.mem.eql(u8, args[0], "use") and (std.mem.eql(u8, args[2], "installed") or std.mem.eql(u8, args[2], "dev")))
        try c.await(c.daemon.useInstalled(args[1], std.mem.eql(u8, args[2], "installed")))
    else if (args.len == 2 and std.mem.eql(u8, args[0], "add"))
        try c.await(c.daemon.devAdd(try c.whole(args[1])))
    else if (args.len == 2 and std.mem.eql(u8, args[0], "remove"))
        try c.await(c.daemon.devRemove(try c.wholeIfThere(args[1])))
    else if (args.len == 2 and (std.mem.eql(u8, args[0], "on") or std.mem.eql(u8, args[0], "off")))
        try c.await(c.daemon.setDevFolder(try c.wholeIfThere(args[1]), std.mem.eql(u8, args[0], "on")))
    else
        return error.Usage;
    if (list.len == 0) return c.out.writeAll("No dev folders.\n");
    if (!machine.devReloads) try c.out.writeAll("Dev plugins don't reload as they're rebuilt.\n");
    for (list) |f| {
        try c.out.print("{s}{s}\n", .{ f.folder.slice(), if (f.on) "" else "  (off, so its plugins aren't loaded)" });
        if (!f.on) continue;
        for (f.plugins.slice()) |x| {
            try c.out.print("    {s}{s}{s}\n", .{ x.id.slice(), if (x.usesInstalled) "  (its installed copy loads)" else if (x.replaces.get()) |r| if (r == .builtin) "  (in place of the built-in)" else "  (in place of the installed copy)" else "", if (x.reloads) "" else "  (doesn't reload)" });
            if (x.problem.optional()) |why| try c.out.print("      {s}\n", .{why});
        }
        for (f.problems.slice()) |why| try c.out.print("    {s}\n", .{why.slice()});
    }
}

fn available(c: Cli, args: []const []const u8) !void {
    const game: ?[]const u8 = if (args.len == 2 and std.mem.eql(u8, args[0], "--game")) args[1] else if (args.len == 0) null else return error.Usage;
    const list = try c.await(c.daemon.available(game));
    if (list.len == 0) return c.out.writeAll("None.\n");
    for (list) |p| {
        try c.out.print("{s} {s}  {s}", .{ p.id.slice(), p.manifest.plugin.version.slice(), p.manifest.plugin.title.slice() });
        if (p.installed.optional()) |v| try c.out.print("  (installed: {s})", .{v});
        if (p.otherLevel.get()) |level| try c.out.print("  (for API level {d}, so it isn't loaded)", .{level});
        if (p.essential) try c.out.writeAll("  (essential)");
        if (p.repository.optional()) |r| if (!std.mem.eql(u8, r, "wraith.io")) try c.out.print("  (from {s})", .{r});
        if (p.builtin) try c.out.writeAll("  (built in)") else if (p.byHand) try c.out.writeAll("  (by hand)");
        try c.out.writeByte('\n');
    }
}

fn installPlugin(c: Cli, args: []const []const u8) !void {
    if (args.len != 1 and !(args.len == 3 and std.mem.eql(u8, args[1], "--repo"))) return error.Usage;
    if (args.len == 1 and std.ascii.endsWithIgnoreCase(args[0], ".wrp")) return printChanges(c, try c.await(c.daemon.installPackage(try c.whole(args[0]))));
    const at = std.mem.findScalar(u8, args[0], '@');
    const id = if (at) |i| args[0][0..i] else args[0];
    const version: ?[]const u8 = if (at) |i| args[0][i + 1 ..] else null;
    const changes = try c.await(c.daemon.installPlugin(id, version, if (args.len == 3) try c.address(args[2]) else null));
    if (changes.len == 0) return c.out.print("{s} is installed already.\n", .{id});
    try printChanges(c, changes);
}

fn repo(c: Cli, args: []const []const u8) !void {
    if (args.len == 0) {
        for (try c.await(c.daemon.repositories())) |r| {
            try c.out.print("{s}  {d} {s}{s}\n", .{ r.address.slice(), r.plugins, if (r.plugins == 1) "plugin" else "plugins", if (r.isSigned) "" else ", not signed" });
            if (r.problem.optional()) |why| try c.out.print("    {s}\n", .{why});
        }
        return;
    }
    if (args.len != 2) return error.Usage;
    const address = try c.address(args[1]);
    if (std.mem.eql(u8, args[0], "add")) {
        const r = try c.await(c.daemon.addRepository(address));
        return c.out.print("Added {s}, with {d} {s}.{s}\n", .{ r.address.slice(), r.plugins, if (r.plugins == 1) "plugin" else "plugins", if (r.isSigned) "" else " It isn't signed, so only its address says whose it is." });
    }
    if (!std.mem.eql(u8, args[0], "remove")) return error.Usage;
    try c.await(c.daemon.removeRepository(address));
    try c.out.print("Removed {s}. Plugins from it stay, but aren't updated.\n", .{address});
}

fn uninstallPlugin(c: Cli, args: []const []const u8) !void {
    if (args.len != 1) return error.Usage;
    try printChanges(c, (try c.await(c.daemon.uninstallPlugin(args[0]))));
}

fn printChanges(c: Cli, changes: []const W.PluginChange) !void {
    for (changes) |x| {
        if (x.version.optional()) |v| {
            if (x.was.optional()) |was| try c.out.print("Updated {s} from {s} to {s}.\n", .{ x.id.slice(), was, v }) else try c.out.print("Installed {s} {s}.\n", .{ x.id.slice(), v });
        } else try c.out.print("Uninstalled {s}.\n", .{x.id.slice()});
    }
}

fn update(c: Cli, args: []const []const u8) !void {
    if (args.len > 1) return error.Usage;
    if (args.len == 1) {
        const changes = try c.await(c.daemon.updatePlugins(args[0]));
        try printChanges(c, changes);
        if (changes.len == 0) try c.out.print("{s} is the newest.\n", .{args[0]});
        return;
    }
    // Wraith still updates if they can't, as a newer one may be what they need
    if (c.await(c.daemon.updatePlugins(null))) |changes| try printChanges(c, changes) else |err| {
        const why = rt.explanation(c.runtime, err);
        try c.out.print("Can't update plugins: {s}\n", .{if (why.len > 0) why else @errorName(err)});
    }
    try c.await(c.daemon.checkUpdates());
    const now = try c.await(c.daemon.updates());
    const newest = try c.arena.dupe(u8, now.newest.optional() orelse return c.out.print("Wraith {s} is the newest.\n", .{now.version.slice()}));
    try c.out.print("Updating to Wraith {s}.\n", .{newest});
    try c.out.flush();
    try c.await(c.daemon.updateWraith());
    // Gone, so what's run next is the new one
    if (c.daemon_pid) |pid| _ = os.process.exitsWithin(pid, 30_000);
    try c.out.print("Updated to Wraith {s}.\n", .{newest});
}

fn earlyAccess(c: Cli, args: []const []const u8) !void {
    const on = try onOff(args) orelse (try c.await(c.daemon.machine())).earlyAccess;
    if (args.len > 0) try c.await(c.daemon.setEarlyAccess(on));
    try c.out.writeAll(if (on) "Wraith updates to releases before everyone gets them.\n" else "Wraith updates to releases once everyone gets them.\n");
}

fn account(c: Cli, args: []const []const u8) !void {
    if (args.len != 0) return error.Usage;
    const now = try c.await(c.daemon.account());
    if (now.name.optional()) |name| try c.out.print("Signed in as {s}.\n", .{name}) else try c.out.writeAll("Not signed in.\n");
}

fn signIn(c: Cli, args: []const []const u8) !void {
    if (args.len != 0) return error.Usage;
    try c.await(c.daemon.signIn());
    try c.out.writeAll("Finish signing in in the browser.\n");
    try c.out.flush();
    var seen = try c.await(c.daemon.changes(0));
    var now = try c.await(c.daemon.account());
    while (now.signingIn) {
        seen = try c.await(c.daemon.changes(seen.change));
        if (seen.account) now = try c.await(c.daemon.account());
    }
    if (now.problem.optional()) |why| return rt.explain(c.runtime, error.Failed, "{s}", .{why});
    if (now.name.optional()) |name| try c.out.print("Signed in as {s}.\n", .{name}) else return rt.explain(c.runtime, error.Failed, "the sign in took too long", .{});
}

fn signOut(c: Cli, args: []const []const u8) !void {
    if (args.len != 0) return error.Usage;
    try c.await(c.daemon.signOut());
    try c.out.writeAll("Signed out.\n");
}

fn stop(c: Cli, args: []const []const u8) !void {
    if (args.len != 0) return error.Usage;
    // Its pipe closing first is as good
    c.await(c.daemon.stop()) catch |err| if (err != error.gone) return err;
    // Gone, so its files can be replaced
    if (c.daemon_pid) |pid| if (!os.process.exitsWithin(pid, 10_000)) return rt.explain(c.runtime, error.TimedOut, "the daemon didn't exit", .{});
    try c.out.writeAll("Stopped.\n");
}

test {
    _ = Code;
    _ = New;
    _ = GameIds;
    _ = Repo;
}
