//! Something running and everything its code made, like tasks, hooks and windows. Ending it undoes them all.

const std = @import("std");
const os = @import("lib_os");
const crash = @import("shared_crash");
const usage = @import("lib_usage");
const jobs = @import("jobs.zig");
const wraith = @import("wraith");
const Audio = @import("audio/Audio.zig");
const PluginTime = @import("time/PluginTime.zig").PluginTime;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Answers = @import("game/Answers.zig");
const Calls = @import("game/Calls.zig");
const Game = @import("game/Game.zig");
const ScopedLog = @import("ScopedLog.zig");
const Bytes = @import("files/Bytes.zig");
const Clipboard = @import("files/Clipboard.zig");
const Compression = @import("files/Compression.zig");
const Files = @import("files/Files.zig");
const Http = @import("net/Http.zig");
const ScriptFile = @import("ScriptFile.zig");
const PluginGameFiles = @import("files/PluginGameFiles.zig");
const PluginAssets = @import("assets/PluginAssets.zig");
const Frames = @import("graphics/Frames.zig");
const Animation = @import("scene/Animation.zig");
const Images = @import("graphics/Images.zig");
const Shaders = @import("graphics/Shaders.zig");
const PluginPhases = @import("graphics/PluginPhases.zig");
const Input = @import("input/Input.zig");
const Windows = @import("ui/Windows.zig");
const Choosers = @import("ui/Choosers.zig");
const Editors = @import("ui/Editors.zig");
const Panels = @import("ui/Panels.zig");
const Tools = @import("ui/Tools.zig");
const Bar = @import("overlay/Bar.zig");
const Overlay = @import("overlay/Overlay.zig");
const Toasts = @import("overlay/Toasts.zig");
const Sessions = @import("Sessions.zig");
const Tasks = @import("Tasks.zig");
const Things = @import("Things.zig");
const PluginManaged = @import("game/PluginManaged.zig");
const Locating = @import("Locating.zig");
const Watches = @import("game/Watches.zig");
const Debugger = @import("game/Debugger.zig");
const Searches = @import("game/Searches.zig");
const PluginTypes = @import("types/PluginTypes.zig");
const Plugin = @import("Plugin.zig");
const PluginHistory = @import("history/PluginHistory.zig");
const PluginScene = @import("scene/PluginScene.zig");
const CameraControls = @import("scene/CameraControls.zig");
const Guest = @import("drawers/Guest.zig");
const PluginDrawers = @import("drawers/PluginDrawers.zig");
const PluginDetails = @import("scene/PluginDetails.zig");
const PluginAliases = @import("ui/PluginAliases.zig");
const PluginLists = @import("collections/PluginLists.zig");
const PluginSettings = @import("settings/PluginSettings.zig");
const PluginSkry = @import("PluginSkry.zig");
const Provided = @import("Provided.zig");
const PluginTweaks = @import("tweaks/PluginTweaks.zig");
const Scopes = @import("Scopes.zig");
const Usage = @import("Usage.zig");

const Lifetime = @This();

const links = std.log.scoped(.plugins);

plugin: *Plugin,
id: []const u8,
scoped: ScopedLog,

/// Its main one.
heap: *usage.heap.Record,

/// The unnamed scope, used if there's no memory for another.
scope: *Scopes.Record,

/// The code's owner. Closing it refuses calls into it and settles what it owes `gone`.
owner: rt.Owner = .{},

/// What its code gives is called through these.
guards: *skry_rt.Guards,

tasks: Tasks,

/// Its hold on the game.
game: Game,

/// The game's C#.
managed: PluginManaged,

/// The game's tweaks.
tweaks: PluginTweaks,

/// Its undo steps.
history: PluginHistory,

/// The scene.
scene: PluginScene,

/// How types are shown.
drawers: PluginDrawers,

/// What's said of what's picked.
details: PluginDetails,

/// Every plugin's aliases.
aliases: PluginAliases,

/// Its tools, and what it adds to others'.
tools: Tools,

/// How it changes lists.
lists: PluginLists,

/// Every plugin's types.
types: PluginTypes,

/// Its calls by signatures made at run time.
calls: Calls,

/// Its hold on frames, input and our windows.
things: Things,

/// Its plugin's settings.
settings: PluginSettings,

/// The plugins in its game.
provided: Provided,

/// Where what its Skry declares is.
locating: Locating,

/// The scripts in its game.
scripts: Sessions.Api,

files: Files,
http: Http,
game_files: PluginGameFiles,

/// Every plugin's assets.
assets: PluginAssets,

shaders: Shaders,
handed: Handed,

pub const Options = struct {
    /// It outlives this.
    id: []const u8,

    /// Whether its code can run on a fiber.
    on_fibers: bool,

    /// The plugin the code belongs to, whose tweaks it can use by short name.
    of: []const u8,

    /// Where its plugin is, if it's anywhere. It outlives this.
    folder: ?[]const u8,

    /// What its code sees, if it's more than Wraith's. It outlives this.
    checked: ?*const PluginSkry.Checked,
};

/// Its plugin has its host, id and runtime by now. `l` is where it stays.
pub fn init(l: *Lifetime, plugin: *Plugin, o: Options) error{OutOfMemory}!void {
    const h = &plugin.host;
    const id = o.id;
    const game = (try usage.heap.find(id, "game")).allocator();
    l.* = .{
        .plugin = plugin,
        .id = id,
        .scoped = .{ .log = h.log, .scope = if (id.len > 0) id else "wraith" },
        .heap = try usage.heap.find(id, ""),
        .scope = try Scopes.find(id, ""),
        .guards = undefined,
        .tasks = .{
            .things = &l.things,
            .a = (try usage.heap.find(id, "tasks")).allocator(),
            .fibers = h.fibers,
            .runtime = plugin.runtime,
            .on_fibers = o.on_fibers,
            .time = try usage.timing.find(id, .task, ""),
        },
        .game = .{ .a = game, .owner = .{ .id = id }, .plugin = o.of, .log = h.log, .runtime = plugin.runtime, .tasks = &l.tasks, .names = h.names, .player = h.player, .api = h.api, .calls = &l.calls },
        .things = .{ .display = h.display, .id = id, .plugin = o.of, .title = plugin.title, .tasks = &l.tasks, .depends = plugin.needs, .about = h.about, .api = .from(&l.handed), .settings = &l.settings },
        .settings = .{ .store = h.settings, .things = &l.things },
        .managed = .{ .game = &l.game, .things = &l.things },
        .tweaks = .{ .game = &l.game, .things = &l.things, .plugin = o.of, .arena = .init(game) },
        .history = .{ .history = h.history, .things = &l.things, .pending = .{ .a = h.history.a } },
        .scene = .{ .history = &l.history, .scene = h.scene, .views = .init(h.scene.a), .selected = .{ .scene = h.scene, .things = &l.things }, .locating = &l.locating, .game = &l.game, .things = &l.things, .arena = .init(game), .types = h.types },
        .drawers = .{ .things = &l.things },
        .details = .{ .things = &l.things, .scene = &l.scene },
        .aliases = .{ .things = &l.things },
        .tools = .{ .things = &l.things, .scene = &l.scene },
        .lists = .{ .things = &l.things, .a = game },
        .types = .{ .types = h.types, .things = &l.things, .runtime = plugin.runtime },
        .calls = .{ .things = &l.things, .api = h.api },
        .provided = .{ .plugin = plugin, .things = &l.things },
        .scripts = .{ .things = &l.things, .plugins = h.scripts },
        .assets = .{ .things = &l.things, .assets = h.assets, .game_files = &l.game_files },
        .files = .{ .tasks = &l.tasks, .things = &l.things, .id = plugin.id, .folder = o.folder, .project = if (std.mem.eql(u8, o.of, ScriptFile.Place.project)) &h.player.project else null, .about = h.about },
        .http = .{ .tasks = &l.tasks, .files = &l.files },
        .game_files = .{ .files = &l.files, .seen = h.game_files },
        .shaders = .{ .things = &l.things, .files = &l.files, .plugin = o.of, .api = h.api, .daemon = h.daemon },
        .handed = .{ .lifetime = l },
        .locating = .{ .lifetime = l },
    };
    if (o.checked) |x| {
        l.managed.checked = x.seen();
        l.tweaks.checked = l.managed.checked;
        l.drawers.checked = l.managed.checked;
        l.lists.checked = l.managed.checked;
        l.history.checked = l.managed.checked;
        l.calls.checked = l.managed.checked;
    }
    l.guards = try .create(h.a, &h.api.unit, h.api.variant, &l.owner);
    errdefer l.guards.drop();
    errdefer l.scene.deinit();
    try l.scene.see(l.managed.checked);
    try l.things.phases.see(&l.things, l.managed.checked);
    if (!l.tasks.usesFibers()) l.guards.around = .{ .context = &l.tasks, .run = offFiber };
    l.game.enter();
}

/// A call into code that can't run on a fiber, from anywhere.
fn offFiber(context: *anyopaque, call: skry_rt.Guards.Call) void {
    const t: *Tasks = @ptrCast(@alignCast(context));
    t.runOffFiber(call, skry_rt.Guards.Call.run);
}

/// Its library's going, with what it keeps addresses in.
pub fn forgetLibrary(l: *Lifetime) void {
    l.locating.forget();
    l.game.names.removeOwner(&l.game.owner);
}

/// Cancels its tasks, removes its hooks and patches, and refuses new calls. May block.
pub fn close(l: *Lifetime) void {
    l.tasks.cancel();
    l.tweaks.close();
    l.game.close();
    l.things.close();
    skry_rt.close(&l.owner);
}

/// After `close`, parks until its tasks are done. False if a call is stuck in a hook, so this has to stay.
pub fn wait(l: *Lifetime) bool {
    // That call may be a task, which never ends
    if (l.game.stuck) return false;
    l.tasks.wait();
    return true;
}

/// Ends it: closed, waited for, and freed. False if it has to stay, as `wait` says.
pub fn end(l: *Lifetime) bool {
    l.plugin.host.fibers.runBlocking(l, close);
    if (!l.wait()) return false;
    l.deinit();
    return true;
}

/// Frees the rest, once nothing of it runs.
pub fn deinit(l: *Lifetime) void {
    if (l.plugin.host.environment) |e| if (e.added.forget(l)) e.touch();
    l.locating.deinit();
    // Before its Skry, which the guards read
    l.provided.deinit();
    l.managed.deinit();
    l.http.deinit();
    l.tweaks.deinit();
    l.scene.deinit();
    l.history.deinit();
    l.drawers.deinit();
    l.lists.deinit();
    l.game.deinit();
    l.things.deinit();
    l.calls.deinit();
    l.settings.deinit();
    l.guards.drop();
}

/// The `Wraith` object given to code, for this lifetime.
const Handed = struct {
    lifetime: *Lifetime,

    pub fn id(h: *Handed) skry.String {
        return .from(h.lifetime.id);
    }

    pub fn about(h: *Handed) W.About {
        if (h.lifetime.plugin.host.about) |b| return b.get();
        return .{ .version = .empty, .uptime = 0, .runtime = .empty, .base = 0, .exe = .empty, .addressSpace = 0, .install = .from(null), .roaming = .empty, .local = .empty, .devPlugins = .empty };
    }

    pub fn environment(h: *Handed) skry.ConstSlice(W.EnvironmentFact) {
        const e = h.lifetime.plugin.host.environment orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(e.facts(a, .all) catch return .empty);
    }

    pub fn setFact(h: *Handed, fact: W.EnvironmentFact) void {
        const e = h.lifetime.plugin.host.environment orelse return;
        e.added.set(h.lifetime, fact) catch return h.lifetime.scoped.log.print(.err, h.lifetime.plugin.id, "out of memory to say its {s}", .{fact.name.slice()});
        e.touch();
    }

    pub fn theme(h: *Handed) W.Theme {
        return if (h.lifetime.plugin.host.about) |b| b.theme.load(.monotonic) else .neon;
    }

    pub fn log(h: *Handed) W.Log {
        return .from(&h.lifetime.scoped);
    }

    pub fn plugins(h: *Handed) W.Plugins {
        return .from(&h.lifetime.provided);
    }

    pub fn runScripts(h: *Handed, language: []const u8, runner: W.ScriptRunner) void {
        const p = h.lifetime.plugin;
        p.setRunner(h.lifetime, language, runner) catch |err| h.lifetime.scoped.log.write(.err, p.id, @errorName(err));
    }

    pub fn scripts(h: *Handed) W.Scripts {
        return .from(&h.lifetime.scripts);
    }

    pub fn loadDotnet(h: *Handed, loader: W.DotnetLoader) void {
        const p = h.lifetime.plugin;
        const guarded = h.lifetime.guards.wrap(W.DotnetLoader, "Wraith.DotnetLoader", loader) catch |err| return h.lifetime.scoped.log.write(.err, p.id, @errorName(err));
        p.runners_lock.lock();
        defer p.runners_lock.unlock();
        p.dotnet_loader = guarded;
    }

    pub fn tasks(h: *Handed) W.Tasks {
        return .from(&h.lifetime.tasks);
    }

    pub fn heap(h: *Handed) W.Heap {
        const s = Scopes.currentOf(h.lifetime.id) orelse return Usage.heapOf(h.lifetime.heap);
        return s.heap();
    }

    pub fn lists(h: *Handed) W.Collections.Lists {
        return .from(&h.lifetime.lists);
    }

    pub fn scope(h: *Handed, name: []const u8) W.Scope {
        return (Scopes.find(h.lifetime.id, name) catch h.lifetime.scope).api();
    }

    pub fn usage(h: *Handed) W.Usage {
        return h.lifetime.plugin.host.usage;
    }

    pub fn memory(h: *Handed) W.Memory {
        return h.lifetime.game.memory();
    }

    pub fn code(h: *Handed) W.Code {
        return h.lifetime.game.code();
    }

    pub fn hooks(h: *Handed) W.Hooks {
        return h.lifetime.game.hooks();
    }

    pub fn addresses(h: *Handed) W.Addresses {
        return h.lifetime.game.addresses();
    }

    pub fn claims(h: *Handed) W.Claims {
        return h.lifetime.game.claims();
    }

    pub fn watches(h: *Handed) W.Watches {
        return .from(@as(*Watches.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn debugger(h: *Handed) W.Debugger {
        return .from(@as(*Debugger.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn searches(h: *Handed) W.Searches {
        return .from(@as(*Searches.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn project(h: *Handed) W.Project {
        return h.lifetime.game.project();
    }

    pub fn tweaks(h: *Handed) W.Tweaks {
        return .from(&h.lifetime.tweaks);
    }

    pub fn scene(h: *Handed) W.Scene {
        return .from(&h.lifetime.scene);
    }

    pub fn cameras(h: *Handed) W.Cameras {
        return .from(@as(*CameraControls.Api, @ptrCast(&h.lifetime.scene)));
    }

    pub fn history(h: *Handed) W.History {
        return .from(&h.lifetime.history);
    }

    pub fn time(h: *Handed) W.Time {
        return .from(@as(*PluginTime, @ptrCast(&h.lifetime.scene)));
    }

    pub fn targets(h: *Handed) W.Targets {
        return h.lifetime.game.targets();
    }

    pub fn addressList(h: *Handed) W.AddressList {
        return h.lifetime.game.addressList();
    }

    pub fn managed(h: *Handed) W.ManagedRuntimes {
        return .from(&h.lifetime.managed);
    }

    pub fn types(h: *Handed) W.Types {
        return .from(&h.lifetime.types);
    }

    pub fn syntax(h: *Handed) W.Syntax {
        return h.lifetime.game.syntax();
    }

    pub fn phases(h: *Handed) W.Phases {
        return .from(@as(*PluginPhases.PluginPhases, @ptrCast(&h.lifetime.things)));
    }

    pub fn graphics(h: *Handed) W.Graphics {
        return .from(@as(*Frames.Drawing, @ptrCast(&h.lifetime.things)));
    }

    pub fn images(h: *Handed) W.Images {
        return .from(@as(*Images.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn shaders(h: *Handed) W.Shaders {
        return .from(&h.lifetime.shaders);
    }

    pub fn audio(h: *Handed) W.Audio {
        return .from(@as(*Audio.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn http(h: *Handed) W.Http {
        return .from(&h.lifetime.http);
    }

    pub fn files(h: *Handed) W.Files {
        return .from(&h.lifetime.files);
    }

    pub fn gameFiles(h: *Handed) W.GameFiles {
        return .from(&h.lifetime.game_files);
    }

    pub fn assets(h: *Handed) W.Assets {
        return .from(&h.lifetime.assets);
    }

    pub fn animations(h: *Handed) W.Animations {
        return .from(@as(*Animation.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn bytes(h: *Handed) W.Bytes {
        return .from(@as(*Bytes.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn compression(h: *Handed) W.Compression {
        return .from(@as(*Compression.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn clipboard(h: *Handed) W.Clipboard {
        return .from(@as(*Clipboard.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn openLink(h: *Handed, link: []const u8) void {
        const url = link;
        if (!std.ascii.startsWithIgnoreCase(url, "https://")) return links.err("{s} can't open {s}, only https links are allowed", .{ h.lifetime.id, url });
        // Nobody waits for it
        jobs.start(&h.lifetime.tasks, W.FilesError, null, .{link}, opened).drop();
    }

    fn opened(link: []const u8, held: std.mem.Allocator) W.FilesError {
        os.process.open(held, link) catch |err| links.err("can't open {s}: {t}", .{ link, err });
        return @fromBackingInt(0);
    }

    pub fn input(h: *Handed) W.Input {
        return .from(@as(*Input.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn settings(h: *Handed) W.Settings {
        return .from(&h.lifetime.settings);
    }

    pub fn windows(h: *Handed) W.Windows {
        return .from(@as(*Windows.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn tools(h: *Handed) W.Tools {
        return .from(&h.lifetime.tools);
    }

    pub fn bar(h: *Handed) W.Bar {
        return .from(@as(*Bar.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn toasts(h: *Handed) W.Toasts {
        return .from(@as(*Toasts.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn panels(h: *Handed) W.Panels {
        return .from(@as(*Panels.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn drawers(h: *Handed, T: Skry.TypeId) W.Drawers(Skry.AnyValue) {
        return h.lifetime.drawers.drawersOf(T);
    }

    pub fn details(h: *Handed) W.Details {
        return .from(&h.lifetime.details);
    }

    pub fn aliases(h: *Handed) W.Aliases {
        return .from(&h.lifetime.aliases);
    }

    pub fn guest(h: *Handed) W.Guest {
        return .from(Guest.make(&h.lifetime.things) catch return .none);
    }

    pub fn editors(h: *Handed) W.Editors {
        return .from(@as(*Editors.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn choosers(h: *Handed) W.Choosers {
        return .from(@as(*Choosers.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn overlay(h: *Handed) W.Overlay {
        return .from(@as(*Overlay.Api, @ptrCast(&h.lifetime.things)));
    }

    pub fn runtime(h: *Handed) rt.Runtime {
        return h.lifetime.plugin.runtime;
    }

    pub fn panic(_: *Handed, message: []const u8) void {
        crash.panic.call(message, null);
    }

    pub fn setEngine(h: *Handed, engine: W.EngineInfo) void {
        const said = h.lifetime.plugin.host.about orelse return;
        said.setEngine(engine) catch |err| h.lifetime.scoped.log.write(.err, h.lifetime.plugin.id, @errorName(err));
        if (h.lifetime.plugin.host.environment) |e| e.touch();
    }
};
