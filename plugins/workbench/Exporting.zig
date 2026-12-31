//! The export dialog: what the project's packed as, which games it's for, and what's wrong with it. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const handlers = lib_view.handlers;
const copied = @import("lib_memory").copied;
const names = @import("shared_plugin_names");
const wraith = @import("wraith");
const Saved = @import("wraith_workbench").Wraith.Workbench;
const Dependencies = @import("Dependencies.zig");
const Edits = @import("Edits.zig");
const Shared = @import("Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Text = lib_view.Text;
const Allocator = std.mem.Allocator;

const Exporting = @This();

const Games = Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginGame)));

const readme = "README.md";

shared: *Shared,

/// The plugin and its games as changed here, in `arena`. Only the project's once it's exported.
arena: std.heap.ArenaAllocator,
plugin: W.Plugin = .{ .title = .empty, .version = .empty },
games: []const W.PluginGame = &.{},

/// Its library's, as typed. Empty for one from its author and title.
name: Text = .{},

/// Its id, as typed. Empty for one from its owner and title.
id: Text = .{},

/// Whose the last one exported was. Empty for its author.
owner: Text = .{},

/// The player's games, this one first, in `known_arena`.
asking: Games = .none,
known_arena: std.heap.ArenaAllocator,
known: []const W.PluginGame = &.{},

/// Its games with every id the site has, once asked for.
updating: Games = .none,

/// What it was last exported as.
last_name: Text = .{},
last_version: Text = .{},

/// What was added to its needs.
added: Text = .{},

/// Of the project's.
files: usize = 0,
tweaks: usize = 0,
has_readme: bool = false,

/// What it's to depend on, null without the memory for it.
dependencies: ?*Dependencies = null,

pub fn init(shared: *Shared) Exporting {
    return .{ .shared = shared, .arena = .init(shared.a), .known_arena = .init(shared.a) };
}

pub fn deinit(x: *Exporting) void {
    x.asking.drop();
    x.updating.drop();
    if (x.dependencies) |d| d.close();
    x.arena.deinit();
    x.known_arena.deinit();
    for ([_]*Text{ &x.name, &x.id, &x.owner, &x.last_name, &x.last_version, &x.added }) |t| t.deinit();
}

/// Starts from what the project says. `game` is what this one's called. `path`, the last file used, becomes where it went last, or a new one beside it.
pub fn open(x: *Exporting, game: []const u8, path: *Text) !void {
    const api = x.shared.api;
    if (x.dependencies == null) x.dependencies = Dependencies.open(x.shared.a, api) catch null;
    if (x.dependencies) |d| d.ask();
    if (x.asking.table == null) x.asking = api.plugins().games();

    var scratch: std.heap.ArenaAllocator = .init(x.shared.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const p = api.project();
    const has_one = (try p.plugin()) != null;
    var plugin = try x.shared.project.plugin(a);
    if (!has_one) plugin.title = .from(game);
    const is_new = std.mem.eql(u8, plugin.version.slice(), Edits.unset_version);
    if (is_new) plugin.version = .from("1.0.0");
    const exporter = try copied(a, api.settings().of(Saved.Exporter).get());
    if (plugin.author.len == 0) plugin.author = exporter.author;
    try x.owner.set(x.shared.a, exporter.owner.slice());
    try x.id.set(x.shared.a, plugin.id.slice());

    // Till it's exported, its name was made for it
    try x.name.set(x.shared.a, if (is_new) "" else try p.name());
    try x.use(a, &plugin);

    var games = try copied(a, try p.games());
    if (!has_one) games = try a.dupe(W.PluginGame, &.{try x.thisGame(a, game)}) else if (is_new) {
        const this = try x.thisGame(a, game);
        const to = try a.dupe(W.PluginGame, games);
        for (to) |*g| if (g.ids.len == 0 and isKnownBy(g, &this)) {
            g.ids = this.ids;
        };
        games = to;
    }
    try x.keep(plugin, games);

    const last = api.settings().of(Saved.LastExport).get();
    try x.last_name.set(x.shared.a, last.name.slice());
    try x.last_version.set(x.shared.a, last.version.slice());
    if (last.path.len > 0) try path.set(x.shared.a, last.path.slice()) else if (std.fs.path.dirname(std.mem.trim(u8, path.get(), " \""))) |folder| {
        const file = try std.fmt.allocPrint(a, "{s}.wrp", .{try x.nameNow(a)});
        try path.set(x.shared.a, try std.fs.path.join(a, &.{ folder, file }));
    }
    x.count();
}

/// Adds what its files use to its needs.
fn use(x: *Exporting, a: Allocator, plugin: *W.Plugin) !void {
    const uses = try copied(a, x.shared.api.project().uses());
    x.added.clear();
    if (uses.len == 0) return;
    plugin.depends = .from(try std.mem.concat(a, W.Dependency, &.{ plugin.depends.slice(), uses }));
    const ids = try a.alloc([]const u8, uses.len);
    for (uses, ids) |u, *id| id.* = u.id.slice();
    try x.added.set(x.shared.a, try std.fmt.allocPrint(a, "Added what its files use: {s}.", .{try std.mem.join(a, ", ", ids)}));
}

fn count(x: *Exporting) void {
    const api = x.shared.api;
    const paths = api.project().list("", "");
    x.files = paths.len;
    x.has_readme = for (paths) |path| {
        if (std.ascii.eqlIgnoreCase(path.slice(), readme)) break true;
    } else false;
    x.tweaks = 0;
    for (api.tweaks().list()) |*t| x.tweaks += @intFromBool(t.plugin.len == 0 and t.kind == .tweak);
}

/// Copies these, which can be in what was here before.
fn keep(x: *Exporting, plugin: W.Plugin, games: []const W.PluginGame) !void {
    var next: std.heap.ArenaAllocator = .init(x.shared.a);
    errdefer next.deinit();
    const new = try copied(next.allocator(), plugin);
    const new_games = try copied(next.allocator(), games);
    x.arena.deinit();
    x.arena = next;
    x.plugin = new;
    x.games = new_games;
}

/// Call each frame.
pub fn follow(x: *Exporting) void {
    if (x.dependencies) |d| d.follow();
    x.followIds();
    const found = (lib_view.answered(&x.asking) orelse return) catch |err| return std.log.warn("can't list your games: {t}", .{err});
    x.known = &.{};
    _ = x.known_arena.reset(.retain_capacity);
    x.known = copied(x.known_arena.allocator(), @as([]const W.PluginGame, found)) catch &.{};
}

/// What to export it as, in `a`.
pub fn identity(x: *const Exporting, a: Allocator) !Edits.Identity {
    var plugin = x.plugin;
    plugin.id = .from(try x.idNow(a));
    return .{ .name = try x.nameNow(a), .plugin = plugin, .games = x.games };
}

/// Its library's name, in `a` or its text.
pub fn nameNow(x: *const Exporting, a: Allocator) error{OutOfMemory}![]const u8 {
    const typed = std.mem.trim(u8, x.name.get(), " ");
    return if (typed.len > 0) typed else names.nameFor(a, x.plugin.author.slice(), x.plugin.title.slice());
}

/// It was exported to `path`, so the next starts from this.
pub fn done(x: *Exporting, path: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(x.shared.a);
    defer arena.deinit();
    const name = x.nameNow(arena.allocator()) catch return;
    const id = x.idNow(arena.allocator()) catch return;
    const owner = id[0 .. std.mem.findScalar(u8, id, '.') orelse 0];
    const settings = x.shared.api.settings();
    settings.of(Saved.Exporter).set(.{ .author = x.plugin.author, .owner = .from(if (std.mem.eql(u8, owner, names.local)) "" else owner) });
    settings.of(Saved.LastExport).set(.{ .path = .from(path), .name = .from(name), .version = x.plugin.version });
}

// Its games

/// The one it's running in, as far as Wraith knows here.
fn thisGame(x: *const Exporting, a: Allocator, called: []const u8) !W.PluginGame {
    const about = x.shared.api.about();
    const id = if (about.install.get()) |in| in.id.slice() else "";
    // A game added by hand has one only on this PC
    const has_id = id.len > 0 and !std.mem.startsWith(u8, id, "local.");
    const exes = [_]skry.String{.from(try a.dupe(u8, std.fs.path.basename(about.exe.slice())))};
    const ids = [_]skry.String{.from(try a.dupe(u8, id))};
    const platforms = [_]skry.String{.from(if (@import("builtin").cpu.arch == .x86) "windows-x86" else "windows-x64")};
    return .{
        .family = .empty,
        .name = .from(called),
        .platforms = .from(try a.dupe(skry.String, &platforms)),
        .exes = .from(try a.dupe(skry.String, &exes)),
        .ids = if (has_id) .from(try a.dupe(skry.String, &ids)) else .empty,
        .engine = .empty,
        .features = .empty,
        .without = .empty,
    };
}

/// They're the same game: they share an id or an exe.
fn isKnownBy(g: *const W.PluginGame, known: *const W.PluginGame) bool {
    for (g.ids.slice()) |id| if (has(known.ids.slice(), id.slice())) return true;
    for (g.exes.slice()) |exe| if (has(known.exes.slice(), exe.slice())) return true;
    return false;
}

fn has(all: []const skry.String, one: []const u8) bool {
    for (all) |x| if (std.ascii.eqlIgnoreCase(x.slice(), one)) return true;
    return false;
}

/// In the list to add one from, besides the index of a known one.
const every_on_engine = -1;
const another = -2;

/// The player's games that aren't in it, then others. In `a`.
fn offered(x: *const Exporting, a: Allocator) ![]const Ui.Choice {
    var out: std.ArrayList(Ui.Choice) = .empty;
    for (x.known, 0..) |*k, i| {
        const is_in = for (x.games) |*g| {
            if (isKnownBy(g, k)) break true;
        } else false;
        if (!is_in) try out.append(a, .{ .value = @intCast(i), .label = k.name });
    }
    if (x.engine()) |e| try out.append(a, .{ .value = every_on_engine, .label = .from(try std.fmt.allocPrint(a, "Every {s} game", .{e.label.slice()})) });
    try out.append(a, .{ .value = another, .label = .from("Another game") });
    return out.items;
}

fn engine(x: *const Exporting) ?W.EngineInfo {
    return (x.shared.api.about().install.get() orelse return null).engine.get();
}

fn addGame(x: *Exporting, which: i64) void {
    x.putGame(which) catch |err| std.log.warn("can't add a game: {t}", .{err});
}

fn putGame(x: *Exporting, which: i64) !void {
    var scratch: std.heap.ArenaAllocator = .init(x.shared.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    var g: W.PluginGame = .{ .family = .empty, .name = .from("Game"), .platforms = .empty, .exes = .empty, .ids = .empty, .engine = .empty, .features = .empty, .without = .empty };
    if (which == every_on_engine) {
        const e = x.engine() orelse return;
        g.name = e.label;
        g.engine = e.id;
    } else if (which >= 0 and which < x.known.len) {
        g = x.known[@intCast(which)];
        // Wraith finds it by itself
        g.engine = .empty;
    }
    try x.keep(x.plugin, try std.mem.concat(a, W.PluginGame, &.{ x.games, &.{g} }));
}

fn removeGame(x: *Exporting, i: usize) void {
    x.takeGame(i) catch |err| std.log.warn("can't remove a game: {t}", .{err});
}

fn takeGame(x: *Exporting, i: usize) !void {
    if (i >= x.games.len) return;
    const rest = try std.mem.concat(x.shared.a, W.PluginGame, &.{ x.games[0..i], x.games[i + 1 ..] });
    defer x.shared.a.free(rest);
    try x.keep(x.plugin, rest);
}

fn updateIds(x: *Exporting) void {
    if (x.updating.table == null) x.updating = x.shared.api.plugins().updateGameIds(x.games);
}

fn followIds(x: *Exporting) void {
    const found = (lib_view.answered(&x.updating) orelse return) catch |err| return std.log.err("can't update the game ids: {s}", .{x.shared.why(err)});
    x.putIds(found) catch |err| std.log.err("can't update the game ids: {t}", .{err});
}

/// Gives its games the ids `found` has. Any put elsewhere or renamed since it was asked is left.
fn putIds(x: *Exporting, found: []const W.PluginGame) !void {
    const games = try x.shared.a.dupe(W.PluginGame, x.games);
    defer x.shared.a.free(games);
    for (games[0..@min(games.len, found.len)], found[0..@min(games.len, found.len)]) |*g, *f| {
        if (std.mem.eql(u8, g.name.slice(), f.name.slice())) g.ids = f.ids;
    }
    try x.keep(x.plugin, games);
}

fn setPlugin(x: *Exporting, to: W.Plugin) void {
    x.keep(to, x.games) catch |err| std.log.warn("can't change the plugin: {t}", .{err});
}

/// One of its games in the dialog, for its handler.
const At = struct {
    x: *Exporting,
    i: usize,

    fn set(at: *At, to: W.PluginGame) void {
        at.change(to) catch |err| std.log.warn("can't change a game: {t}", .{err});
    }

    fn setArch(at: *At, to: u32) void {
        if (at.i >= at.x.games.len) return;
        var g = at.x.games[at.i];
        const only = [_]skry.String{.from(if (to == 1) "windows-x64" else "windows-x86")};
        g.platforms = if (to == 0) .empty else .from(@constCast(&only));
        at.set(g);
    }

    fn change(at: *At, to: W.PluginGame) !void {
        const x = at.x;
        if (at.i >= x.games.len) return;
        const games = try x.shared.a.dupe(W.PluginGame, x.games);
        defer x.shared.a.free(games);
        games[at.i] = to;
        try x.keep(x.plugin, games);
    }
};

/// 0 for any, 1 for x64 and 2 for x86.
fn archOf(g: *const W.PluginGame) u32 {
    var x64 = false;
    var x86 = false;
    for (g.platforms.slice()) |p| {
        x64 = x64 or std.mem.endsWith(u8, p.slice(), "x64");
        x86 = x86 or std.mem.endsWith(u8, p.slice(), "x86");
    }
    return if (x64 == x86) 0 else if (x64) 1 else 2;
}

// The dialog

const Problem = struct {
    text: []const u8,

    /// It can't be exported till it's fixed.
    stops: bool,
};

/// What's wrong with it, in `a`.
fn problems(x: *const Exporting, a: Allocator) error{OutOfMemory}![]const Problem {
    var out: std.ArrayList(Problem) = .empty;
    const p = &x.plugin;
    const name = try x.nameNow(a);
    const version = p.version.slice();
    if (std.mem.trim(u8, p.title.slice(), " ").len == 0) try out.append(a, .{ .text = "It needs a title.", .stops = true });
    if (name.len == 0) try out.append(a, .{ .text = "It needs a name.", .stops = true }) else {
        if (!names.isPath(try std.ascii.allocLowerString(a, name))) try out.append(a, .{ .text = try std.fmt.allocPrint(a, "\"{s}\" isn't a valid name. Use one like ExampleTools.", .{name}), .stops = true });
    }
    const id = try x.idNow(a);
    if (id.len > 0 and !names.isId(id)) try out.append(a, .{ .text = try std.fmt.allocPrint(a, "\"{s}\" isn't a valid id. Use one like example.tools.", .{id}), .stops = true });
    if (names.isId(id) and !names.isPublic(id)) try out.append(a, .{ .text = "Its id starts with local, so it can't be published on wraith.io.", .stops = false });
    if (!names.isVersion(version)) try out.append(a, .{ .text = "The version has to be like 1.2.0.", .stops = true }) else if (std.mem.eql(u8, x.last_name.get(), name) and !names.older(x.last_version.get(), version)) try out.append(a, .{ .text = try std.fmt.allocPrint(a, "You already exported {s}. Use a newer version if you've shared it.", .{x.last_version.get()}), .stops = false });
    if (p.author.len == 0) try out.append(a, .{ .text = "It has no author.", .stops = false });
    if (p.wrs.len == 0 and p.lua.len == 0 and p.js.len == 0 and p.native.get() == null and p.dotnet.get() == null) try out.append(a, .{ .text = "None of its files run with the game.", .stops = false });
    const found = x.shared.api.project().problems();
    if (found.len > 0) try out.append(a, .{ .text = try std.fmt.allocPrint(a, "{s}: {s}{s}", .{ found[0].file.slice(), found[0].message.slice(), if (found.len > 1) try std.fmt.allocPrint(a, " ({d} more)", .{found.len - 1}) else "" }), .stops = false });
    return out.items;
}

/// In `a` or its text. Empty without a title.
fn idNow(x: *const Exporting, a: Allocator) error{OutOfMemory}![]const u8 {
    const typed = std.mem.trim(u8, x.id.get(), " ");
    return if (typed.len > 0) typed else x.idMade(a);
}

fn idMade(x: *const Exporting, a: Allocator) error{OutOfMemory}![]const u8 {
    return names.idFor(a, if (x.owner.get().len > 0) x.owner.get() else x.plugin.author.slice(), x.plugin.title.slice());
}

/// Nothing stops it. In `a`.
pub fn isReady(x: *const Exporting, a: Allocator) bool {
    for (x.problems(a) catch return false) |p| if (p.stops) return false;
    return true;
}

/// All but its path. `a` lasts until the next build.
pub fn build(x: *Exporting, a: Allocator, ui: Ui.View) !void {
    const api = x.shared.api;
    const in = ui.with(.{ .key = .from("what") }).scroll(440);
    const about = in.section("About");
    api.drawers(W.Plugin).show(about, x.plugin, .init(x, setPlugin));
    const made = try names.nameFor(a, x.plugin.author.slice(), x.plugin.title.slice());
    about.with(.{ .key = .from("name"), .tip = .from("What code calls it. Has to be unique") }).named("Name").with(.{ .grow = 1 }).field(if (made.len > 0) made else "ExampleTools", x.name.get(), try handlers.typed(a, setName, .{x}), .none, .none);
    const id = try x.idMade(a);
    about.with(.{ .key = .from("id"), .tip = .from("Starts with your name on wraith.io, or an organization of yours") }).named("Id").with(.{ .grow = 1 }).field(if (id.len > 0) id else "example.tools", x.id.get(), try handlers.typed(a, setId, .{x}), .none, .none);
    if (x.added.get().len > 0) about.with(.{ .key = .from("added"), .tone = .quiet }).text(x.added.get());

    const games = in.section("Games");
    const has_ids = for (x.games) |*g| {
        if (g.ids.len > 0) break true;
    } else false;
    if (has_ids) {
        const corner = games.corner();
        corner.with(.{ .key = .from("space"), .grow = 1 }).text("");
        corner.with(.{ .key = .from("ids"), .size = .small, .enabled = x.updating.table == null, .tip = .from("Add every id wraith.io has for these games") }).button("Update game ids", .init(x, updateIds));
    }
    if (x.games.len == 0) games.with(.{ .key = .from("any"), .tone = .soft }).text("Any game.");
    for (x.games, 0..) |*g, i| try x.describeGame(a, games, g, i);
    games.with(.{ .key = .from("add") }).find("", "Add a game", another - 1, try handlers.offered(a, offers, .{ x, a }), try handlers.found(a, addGame, .{x}));

    const contents = in.section("Contents");
    contents.with(.{ .tone = .soft }).text(try x.describes(a));
    if (!x.has_readme) {
        const row = contents.with(.{ .key = .from("readme") }).row();
        row.with(.{ .grow = 1, .tone = .soft }).text("It has no " ++ readme ++ ", which its page on wraith.io shows.");
        row.with(.{ .size = .small, .tip = .from("Adds one to the project") }).button("Start one", .init(x, startReadme));
    }
    for (try x.problems(a), 0..) |p, i| ui.with(.{ .key = .from(units.say(a, "problem {d}", .{i})), .tone = if (p.stops) .danger else .warning }).text(p.text);
}

fn describeGame(x: *Exporting, a: Allocator, ui: Ui.View, g: *const W.PluginGame, i: usize) !void {
    const in = ui.with(.{ .key = .from(units.say(a, "game {d}", .{i})), .size = .small }).section(g.name.slice());
    const corner = in.corner();
    // Pushes it to the right
    corner.with(.{ .key = .from("space"), .grow = 1 }).text("");
    corner.with(.{ .tone = .quiet, .icon = .from("x"), .tip = .from("Remove") }).button("", try handlers.press(a, removeGame, .{ x, i }));
    const at = try a.create(At);
    at.* = .{ .x = x, .i = i };
    x.shared.api.drawers(W.PluginGame).show(in, g.*, .init(at, At.set));
    const arches = [_]skry.String{ .from("Any"), .from("x64"), .from("x86") };
    in.with(.{ .key = .from("arch") }).named("Architecture").with(.{ .grow = 1 }).choice("", &arches, archOf(g), .init(at, At.setArch));
}

fn offers(x: *Exporting, a: Allocator) []const Ui.Choice {
    return x.offered(a) catch &.{};
}

fn setName(x: *Exporting, to: []const u8) void {
    x.name.set(x.shared.a, to) catch {};
}

fn setId(x: *Exporting, to: []const u8) void {
    x.id.set(x.shared.a, to) catch {};
}

fn describes(x: *const Exporting, a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{d} file{s}", .{ x.files, if (x.files == 1) "" else "s" });
    if (x.tweaks > 0) try out.print(a, ", {d} tweak{s}", .{ x.tweaks, if (x.tweaks == 1) "" else "s" });
    const wrs = x.plugin.wrs.slice();
    for (wrs, 0..) |s, i| try out.print(a, "{s}{s}", .{ if (i == 0) ". Runs " else if (i + 1 == wrs.len) " and " else ", ", s.slice() });
    try out.appendSlice(a, ".");
    return out.items;
}

fn startReadme(x: *Exporting) void {
    const text = std.fmt.allocPrint(x.shared.a, "# {s}\n\n{s}\n", .{ x.plugin.title.slice(), x.plugin.summary.slice() }) catch return;
    defer x.shared.a.free(text);
    x.shared.api.project().write(readme, text) catch |err| return std.log.err("can't add {s}: {s}", .{ readme, x.shared.why(err) });
    x.count();
}
