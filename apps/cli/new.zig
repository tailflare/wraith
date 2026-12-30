//! `wraith new`: makes a plugin project, asking for what its flags don't give.

const std = @import("std");
const builtin = @import("builtin");
const build_info = @import("build_info");
const core = @import("shared_core");
const games = @import("shared_games");
const plugins = @import("shared_plugins");
const lib_files = @import("lib_files");
const W = @import("wraith").Wraith;
const Sdk = @import("sdk.zig");
const resources = @import("shared_resources");
const installing = @import("shared_install");
const os = @import("lib_os");
const publishing = @import("publish.zig");

const stores = games.stores;

pub const Language = enum { zig, c, cpp, rust, cs, lua, js, ts };

/// What builds C or C++.
pub const Build = enum { zig, cmake };

/// What runs C#.
pub const Runtime = enum {
    /// Compiled to native code, so games need no .NET.
    aot,

    /// Run by .NET, the game's or one Wraith starts.
    clr,
};

const Arch = enum { x64, x86, both };

/// What's given or answered.
const Choices = struct {
    folder: ?[]const u8 = null,
    name: ?[]const u8 = null,
    title: ?[]const u8 = null,
    author: ?[]const u8 = null,

    /// Its id's first part.
    owner: ?[]const u8 = null,
    language: ?Language = null,
    build: ?Build = null,
    runtime: ?Runtime = null,

    /// An installed game's id, or an exe.
    game: ?[]const u8 = null,

    /// For every game on it.
    engine: ?[]const u8 = null,

    arch: ?Arch = null,
    yes: bool = false,
};

/// False if it couldn't, having said why.
pub fn run(s: Sdk, args: []const []const u8) !bool {
    var c: Choices = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--yes") or std.mem.eql(u8, arg, "-y")) {
            c.yes = true;
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (c.folder != null) return error.Usage;
            c.folder = arg;
            continue;
        }
        i += 1;
        if (i == args.len) return error.Usage;
        const value = args[i];
        const flag = arg[2..];
        if (std.mem.eql(u8, flag, "name")) c.name = value else if (std.mem.eql(u8, flag, "title")) c.title = value else if (std.mem.eql(u8, flag, "author")) c.author = value else if (std.mem.eql(u8, flag, "owner")) c.owner = value else if (std.mem.eql(u8, flag, "lang")) {
            c.language = try oneOf(s, Language, "language", value) orelse return false;
        } else if (std.mem.eql(u8, flag, "build")) {
            c.build = try oneOf(s, Build, "build", value) orelse return false;
        } else if (std.mem.eql(u8, flag, "runtime")) {
            c.runtime = try oneOf(s, Runtime, "runtime", value) orelse return false;
        } else if (std.mem.eql(u8, flag, "arch")) {
            c.arch = try oneOf(s, Arch, "arch", value) orelse return false;
        } else if (std.mem.eql(u8, flag, "game")) c.game = value else if (std.mem.eql(u8, flag, "engine")) c.engine = value else return error.Usage;
    }
    const stdin = std.Io.File.stdin();
    var buffer: [256]u8 = undefined;
    var reader = stdin.readerStreaming(s.io, &buffer);
    const asking = !c.yes and try stdin.isTty(s.io);
    var q: Asker = .{ .s = s, .in = if (asking) &reader.interface else null };
    return make(s, &q, c);
}

fn make(s: Sdk, q: *Asker, given: Choices) !bool {
    var c = given;
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(s.io, ".", s.a);
    const name = while (true) {
        const default = if (c.folder) |f| try nameOf(s.a, std.fs.path.basename(f)) else "MyPlugin";
        const n = c.name orelse try q.ask("Name, one word like ExampleTools", default);
        if (isName(n)) break n;
        try s.wrong.print("\"{s}\" isn't a valid name. Use one like ExampleTools\n", .{n});
        if (c.name != null or q.in == null) return false;
    };
    const module = try std.ascii.allocLowerString(s.a, name);
    const whole = while (true) {
        const to = c.folder orelse try q.ask("Folder", module);
        const path = if (std.fs.path.isAbsolute(to)) to else try std.fs.path.join(s.a, &.{ cwd, to });
        if ((try lib_files.read(s.a, s.io, path)).len == 0) break path;
        try s.wrong.print("{s} isn't empty\n", .{path});
        if (c.folder != null or q.in == null) return false;
    };
    const title = c.title orelse try q.ask("Title", name);
    const signed_in = try signedInAs(s.a);
    const id = while (true) {
        const o = c.owner orelse try q.ask("Owner: your name on wraith.io, an organization of yours, or local for only this PC", signed_in orelse plugins.local);
        const whole_id = try std.fmt.allocPrint(s.a, "{s}.{s}", .{ try std.ascii.allocLowerString(s.a, o), module });
        if (plugins.isId(whole_id)) break whole_id;
        try s.wrong.print("\"{s}\" isn't a name on wraith.io. They're letters, digits and dashes\n", .{o});
        if (c.owner != null or q.in == null) return false;
    };
    const author = c.author orelse try q.ask("Author", signed_in orelse "");
    const language = c.language orelse if (q.in == null) {
        try s.wrong.writeAll("--lang is needed: zig, c, cpp, rust, cs, lua, js or ts\n");
        return false;
    } else try q.choose(Language, "Language", .zig);
    if (language == .c or language == .cpp) c.build = c.build orelse try q.choose(Build, "Built with", .cmake);
    if (language == .cs) c.runtime = c.runtime orelse try q.choose(Runtime, "Runtime: aot needs no .NET in the game, clr reloads", .aot);

    // What it's for
    var install: ?W.Install = null;
    if (c.engine == null) {
        const answer = c.game orelse try q.ask("Game: an installed game's id, its exe, or nothing for any", "");
        if (answer.len > 0) install = try gameOf(s, answer) orelse return false;
    }
    if (install) |g| if (c.engine == null and c.game == null) if (g.engine.get()) |e| {
        if (try q.yes(try std.fmt.allocPrint(s.a, "For every {s} game, not only this one?", .{e.label.slice()}), false)) {
            c.engine = e.id.slice();
            install = null;
        }
    };
    // Scripts run at any
    const script: ?[]const u8 = switch (language) {
        .lua => plugins.lua,
        .js, .ts => plugins.js,
        else => null,
    };
    const arch: Arch = if (install) |g| (if (g.arch.get()) |x| (if (x == .x86) .x86 else .x64) else .x64) else c.arch orelse if (script != null) .both else try q.choose(Arch, "Architecture", .both);
    const targets = if (install) |g| try targetsOf(s.a, g, arch) else if (c.engine) |e| try engineTargets(s.a, e, arch) else "";

    var fingerprint: [4]u8 = undefined;
    s.io.random(&fingerprint);
    // Zig refuses 0 and all ones
    const random = std.math.clamp(std.mem.readInt(u32, &fingerprint, .little), 1, 0xfffffffe);
    const source = if (language == .c) "src/plugin.c" else "src/plugin.cpp";
    const filled = [_][2][]const u8{
        .{ "$Name", name },
        .{ "$id", id },
        .{ "$module", module },
        .{ "$title", try skryString(s.a, title) },
        .{ "$author", try skryString(s.a, author) },
        .{ "$code", if (script) |x| try std.fmt.allocPrint(s.a, "    {s}: \"src/plugin.{s}\",", .{ x, x }) else try codeOf(s.a, module, arch, if (language == .cs) c.runtime else null) },
        .{ "$wraith", build_info.version },
        .{ "$targets", targets },
        .{ "$fingerprint", try std.fmt.allocPrint(s.a, "0x{x}", .{(@as(u64, std.hash.Crc32.hash(module)) << 32) | random}) },
        .{ "$zig", builtin.zig_version_string },
        .{ "$source", source },
        .{ "$cmake_language", if (language == .c) "C" else "CXX" },
    };
    const sdk = try s.installed() orelse return false;
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(s.a, "new");
    try folders.append(s.a, try std.fmt.allocPrint(s.a, "{t}/new", .{language}));
    if (c.build) |b| try folders.append(s.a, try std.fmt.allocPrint(s.a, "native/{t}", .{b}));
    var files: std.ArrayList(lib_files.File) = .empty;
    for (folders.items) |folder| {
        const from = try std.fs.path.join(s.a, &.{ sdk, folder });
        const templates = try lib_files.read(s.a, s.io, from);
        if (templates.len == 0) {
            try s.wrong.print("{s} has no {s}\n", .{ sdk, folder });
            return false;
        }
        for (templates) |t| {
            var data = t.data;
            var path = std.mem.cutSuffix(u8, t.path, ".tmpl") orelse t.path;
            for (filled) |f| {
                data = try std.mem.replaceOwned(u8, s.a, data, f[0], f[1]);
                path = try std.mem.replaceOwned(u8, s.a, path, f[0], f[1]);
            }
            try files.append(s.a, .{ .path = path, .data = data });
        }
    }
    try files.append(s.a, .{ .path = "LICENSE", .data = resources.agpl_txt });
    lib_files.write(s.a, s.io, whole, files.items) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ whole, err });
        return false;
    };
    // Apart, as `write` leaves out names with a dot
    const zig_built = language == .zig or c.build == .zig;
    const ignored = if (zig_built) "dist/\n.zig-cache/\nzig-out/\n" else if (language == .rust) "dist/\ntarget/\nCargo.lock\n" else if (language == .cs) "dist/\nbin/\nobj/\n" else if (language == .ts) "dist/\nnode_modules/\n" else "dist/\n";
    lib_files.writeOne(s.io, try std.fs.path.join(s.a, &.{ whole, ".gitignore" }), ignored) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ whole, err });
        return false;
    };
    if (language == .lua) lib_files.writeOne(s.io, try std.fs.path.join(s.a, &.{ whole, ".luarc.json" }), luarc) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ whole, err });
        return false;
    };
    switch (try plugins.read(s.a, s.a, s.api, s.io, whole) orelse unreachable) {
        .ok => |d| if (!try s.generate(whole, d)) return false,
        .bad => |p| {
            try s.wrong.print("{s}: {f}\n", .{ whole, p });
            return false;
        },
    }
    try s.out.print("Next: wraith build {s}, then wraith dev add {s} to load it from there\n", .{ whole, whole });
    return true;
}

/// Who this PC's signed in to wraith.io as.
fn signedInAs(a: std.mem.Allocator) !?[]const u8 {
    const target = try installing.signInName(a, publishing.site);
    const there = os.credentials.read(a, target) catch |err| return if (err == error.OutOfMemory) err else null;
    return (there orelse return null).user;
}

/// For LuaLS, with the typings `wraith sdk` writes.
const luarc =
    \\{
    \\    "runtime.version": "Lua 5.4",
    \\    "workspace.library": [".wraith/lua"],
    \\    "workspace.ignoreDir": ["dist", ".wraith"]
    \\}
    \\
;

/// Asks on stdin, each answer typed, or takes the defaults if `in` is null.
const Asker = struct {
    s: Sdk,
    in: ?*std.Io.Reader,

    /// The answer, or `default` if it's empty.
    fn ask(q: *Asker, question: []const u8, default: []const u8) ![]const u8 {
        const in = q.in orelse return default;
        if (default.len > 0) try q.s.out.print("{s} ({s}): ", .{ question, default }) else try q.s.out.print("{s}: ", .{question});
        try q.s.out.flush();
        var line: std.Io.Writer.Allocating = .init(q.s.a);
        _ = in.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        };
        in.toss(@intFromBool(in.bufferedLen() > 0));
        const answer = std.mem.trim(u8, line.written(), " \t\r");
        return if (answer.len == 0) default else answer;
    }

    fn yes(q: *Asker, question: []const u8, default: bool) !bool {
        while (true) {
            const answer = try q.ask(question, if (default) "Y/n" else "y/N");
            if (answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "y/n")) return default;
            if (std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes")) return true;
            if (std.ascii.eqlIgnoreCase(answer, "n") or std.ascii.eqlIgnoreCase(answer, "no")) return false;
        }
    }

    /// One of `E`'s names, asked again till it is one.
    fn choose(q: *Asker, comptime E: type, question: []const u8, default: E) !E {
        var names: std.ArrayList(u8) = .empty;
        inline for (@typeInfo(E).@"enum".field_names, 0..) |n, i| try names.print(q.s.a, "{s}{s}", .{ if (i > 0) ", " else "", n });
        const asked = try std.fmt.allocPrint(q.s.a, "{s}: {s}", .{ question, names.items });
        while (true) {
            const answer = try q.ask(asked, @tagName(default));
            if (std.meta.stringToEnum(E, answer)) |x| return x;
            try q.s.wrong.print("\"{s}\" isn't one of {s}\n", .{ answer, names.items });
        }
    }
};

/// `value` as one of `E`, or null having said what it can be.
fn oneOf(s: Sdk, comptime E: type, what: []const u8, value: []const u8) !?E {
    if (std.meta.stringToEnum(E, value)) |x| return x;
    try s.wrong.print("\"{s}\" isn't a {s}. It can be", .{ value, what });
    inline for (@typeInfo(E).@"enum".field_names, 0..) |n, i| try s.wrong.print("{s} {s}", .{ if (i > 0) "," else "", n });
    try s.wrong.writeAll("\n");
    return null;
}

/// The game installed with id `answer`, or the one whose exe it is, with what its files say.
fn gameOf(s: Sdk, answer: []const u8) !?W.Install {
    const roots = try core.Roots.ofUser(s.a);
    const places = try stores.Places.ofMachine(s.a, try roots.addedGames(s.a));
    if (std.ascii.endsWithIgnoreCase(answer, ".exe")) return stores.identifyGame(s.a, s.io, answer, places) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("can't tell which game {s} is: {t}\n", .{ answer, err });
        return null;
    };
    const all = stores.discover(s.a, s.io, places) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("can't look for games: {t}\n", .{err});
        return null;
    };
    for (all) |g| if (std.mem.eql(u8, g.id.slice(), answer)) return stores.withFolder(s.a, s.io, g) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("can't read {s}'s folder: {t}\n", .{ answer, err });
        return null;
    };
    try s.wrong.print("{s} isn't an installed game. wraith games lists them\n", .{answer});
    return null;
}

/// A word starting with a letter, as a Skry name is.
fn isName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// `native`, or `dotnet` for C# run by .NET, for the architectures it's built for.
fn codeOf(a: std.mem.Allocator, module: []const u8, arch: Arch, runtime: ?Runtime) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (runtime == .clr) {
        try out.appendSlice(a, "    dotnet: {");
        if (arch != .x86) try out.print(a, " x64: \"x64/{s}.dll\"", .{module});
        if (arch == .both) try out.append(a, ',');
        if (arch != .x64) try out.print(a, " x86: \"x86/{s}.dll\"", .{module});
        try out.appendSlice(a, " },");
        return out.items;
    }
    try out.appendSlice(a, "    native: {");
    if (arch != .x86) try out.print(a, " x64: \"{s}_x64.dll\"", .{module});
    if (arch == .both) try out.append(a, ',');
    if (arch != .x64) try out.print(a, " x86: \"{s}_x86.dll\"", .{module});
    if (runtime == .aot) try out.appendSlice(a, ", unloads: false, fibers: false");
    try out.appendSlice(a, " },");
    return out.items;
}

/// A `targets` for installed game `g`.
fn targetsOf(a: std.mem.Allocator, g: W.Install, arch: Arch) ![]const u8 {
    const id = g.id.slice();
    const exe = g.launch.gameExe.optional() orelse stores.exeOf(g.launch.start);
    var attributes: std.ArrayList(u8) = .empty;
    try attributes.print(a, "GameId(\"{f}\")", .{std.zig.fmtString(id)});
    if (exe) |e| try attributes.print(a, ", Exes(\"{f}\")", .{std.zig.fmtString(std.fs.path.basename(e))});
    return std.fmt.allocPrint(a, "\ntargets Game {{\n    [{s}]\n    {s}: windows-{t},\n}}\n", .{ attributes.items, try nameOf(a, g.name.optional() orelse id), arch });
}

/// A `targets` for every game on engine `id`.
fn engineTargets(a: std.mem.Allocator, id: []const u8, arch: Arch) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "\ntargets {s} {{\n", .{try nameOf(a, games.detect.rules.labelOfId(id))});
    if (arch != .x86) try out.print(a, "    [Engine({s})]\n    X64: windows-x64,\n", .{id});
    if (arch == .both) try out.append(a, '\n');
    if (arch != .x64) try out.print(a, "    [Engine({s})]\n    X86: windows-x86,\n", .{id});
    try out.appendSlice(a, "}\n");
    return out.items;
}

/// A Skry name from the title, with each word capitalized.
fn nameOf(a: std.mem.Allocator, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var starts = true;
    for (title) |letter| {
        defer starts = !std.ascii.isAlphanumeric(letter);
        if (!std.ascii.isAlphanumeric(letter)) continue;
        if (out.items.len == 0 and std.ascii.isDigit(letter)) try out.append(a, 'G');
        try out.append(a, if (starts) std.ascii.toUpper(letter) else letter);
    }
    return if (out.items.len > 0) out.items else "Mine";
}

/// `text` as it goes between a Skry string's quotes.
fn skryString(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{std.zig.fmtString(text)});
}

const tests = struct {
    test "a name from a folder or title" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("ExampleTools", try nameOf(arena.allocator(), "example-tools"));
        try std.testing.expectEqualStrings("G7Days", try nameOf(arena.allocator(), "7 days"));
    }

    test "its code names only the architectures asked for" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("    native: { x64: \"tools_x64.dll\", x86: \"tools_x86.dll\" },", try codeOf(arena.allocator(), "tools", .both, null));
        try std.testing.expectEqualStrings("    native: { x86: \"tools_x86.dll\" },", try codeOf(arena.allocator(), "tools", .x86, null));
        try std.testing.expectEqualStrings("    native: { x64: \"tools_x64.dll\", unloads: false, fibers: false },", try codeOf(arena.allocator(), "tools", .x64, .aot));
        try std.testing.expectEqualStrings("    dotnet: { x64: \"x64/tools.dll\", x86: \"x86/tools.dll\" },", try codeOf(arena.allocator(), "tools", .both, .clr));
    }
};

test {
    _ = tests;
}
